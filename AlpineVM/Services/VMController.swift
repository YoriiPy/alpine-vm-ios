import Foundation
import SwiftUI
import Darwin

@MainActor
final class VMController: ObservableObject {
    /// Shared instance so App Intents / Shortcuts drive the same VM.
    static let shared = VMController()
    @Published var state: VMState = .stopped
    /// Console text lives in its own store so serial output does
    /// not redraw the whole screen (display, status bar) — only
    /// the terminal view observes it.
    let consoleStore = ConsoleStore()
    @Published var downloadProgress: Double = 0
    @Published var config = VMConfig() { didSet { saveConfig() } }
    @Published var snapshots: [Snapshot] = []
    /// COMBO governor output, shown in UI so the FPS cap is never
    /// a mystery: "20 FPS · устройство горячее".
    @Published var governorText: String = ""
    /// Ghost session: rollback offer pending after shutdown.
    @Published var ghostRollbackPending = false
    private var ghostBackupReady = false
    private var autoPaused = false
    private var lastInputAt = Date()
    private var idleTimer: Timer?

    let vnc = VNCClient()
    let usage = UsageStats()
    private let store = ImageStore()
    private let engine = Engine()
    private let configKey = "vmConfig"
    private let snapshotsKey = "snapshots"

    init() {
        if let data = UserDefaults.standard.data(forKey: configKey),
           let saved = try? JSONDecoder().decode(VMConfig.self, from: data) {
            config = saved
        }
        if let data = UserDefaults.standard.data(forKey: snapshotsKey),
           let saved = try? JSONDecoder().decode([Snapshot].self, from: data) {
            snapshots = saved
        }
        engine.onOutput = { [weak self] text in
            Task { @MainActor in self?.append(text) }
        }
        engine.onExit = { [weak self] in
            Task { @MainActor in
                self?.append("\n[Alpine выключилась. Чтобы запустить снова, перезапусти приложение — QEMU запускается один раз на процесс.]\n")
                self?.vnc.disconnect()
                self?.usage.sessionStopped()
                self?.state = .stopped
                if self?.ghostBackupReady == true {
                    self?.ghostRollbackPending = true
                }
            }
        }
        engine.onError = { [weak self] message in
            Task { @MainActor in
                self?.append("\n[Ошибка: \(message)]\n")
                self?.state = .error
            }
        }
    }

    func start() async {
        guard state == .stopped || state == .error else { return }
        if await !store.isImageReady {
            state = .downloading
            append("Скачиваю Alpine Linux \(ImageStore.alpineVersion) (aarch64)…\n")
            do {
                try await store.downloadImages { [weak self] p in
                    Task { @MainActor in
                        guard let self else { return }
                        // URLSession progress fires very often; only
                        // republish on a visible (>=1%) change.
                        if abs(p - self.downloadProgress) >= 0.01 || p >= 1 {
                            self.downloadProgress = p
                        }
                    }
                }
            } catch {
                append("Ошибка загрузки: \(error.localizedDescription)\n")
                state = .error
                return
            }
        }
        if config.ghostMode {
            await makeGhostBackup()
        }
        state = .booting
        append("Загрузка Alpine Linux…\n")
        let paths = Engine.Paths(
            kernel: await store.kernelPath,
            initrd: await store.initrdPath,
            modloop: await store.modloopPath,
            disk: await store.diskPath,
            sharedFolder: await store.sharedFolder,
            serialSocket: await store.serialSocket,
            qmpSocket: await store.qmpSocket)
        // Thermal launch plan: shrink this launch (never the saved
        // profile) when hot/low-power/no-JIT. Reason is shown.
        let plan = DeviceGovernor.launchPlan(config)
        append("[JIT/тепло: \(plan.reason)]\n")
        do {
            try engine.start(config: plan.config, paths: paths)
            state = .running
            usage.sessionStarted()
            if config.enableGraphics {
                applyGovernor()
                vnc.connect(port: config.vncPort)
            }
            startIdleSaver()
            append("SSH: ssh root@localhost -p \(config.sshPort) (после установки openssh в Alpine)\n")
            if config.enableSharedFolder {
                append("Файлы в гость: scp -P \(config.sshPort) файл root@localhost:/root/\n")
            }
        } catch {
            append("Ошибка запуска: \(error.localizedDescription)\n")
            state = .error
        }
    }

    /// Graceful shutdown: QMP system_powerdown, guest powers itself
    /// off, onExit flips the state. Do not mark stopped here — the
    /// guest is still running until it actually exits.
    func stop() {
        append("\n[Выключение Alpine…]\n")
        engine.stop()
    }

    func forceStop() {
        append("\n[Принудительная остановка]\n")
        engine.forceStop()
    }

    func pause() {
        engine.pause()
        append("\n[Пауза]\n")
    }

    func resume() {
        engine.resume()
        append("\n[Продолжаем]\n")
    }

    /// One-tap first setup: persistent XFCE desktop (see SetupScript).
    func runFirstSetup() {
        guard state == .running else { return }
        append("\n[Первая установка: XFCE + сохранение на диск. Это займёт несколько минут.]\n")
        for line in SetupScript.lines {
            send(line)
        }
        if JITManager.isAvailable {
            send(SetupScript.warmupLine)
        }
    }

    func send(_ line: String) {
        usage.recordCommand()
        noteInput()
        append(line + "\n")
        engine.send(line + "\n")
    }

    // MARK: - COMBO: adaptive governor + idle saver + auto-pause

    /// Recompute the FPS cap from JIT/thermal/battery and apply it
    /// live; called on start and on thermal/power notifications.
    func applyGovernor() {
        let decision = DeviceGovernor.decide(userLimit: config.fpsLimit)
        vnc.fpsLimit = decision.fpsCap
        governorText = "\(decision.fpsCap) FPS · \(decision.reason)"
    }

    func noteInput() {
        lastInputAt = Date()
        if vnc.idleThrottled {
            vnc.idleThrottled = false
            applyGovernor()
        }
    }

    /// COMBO "idle saver": a guest nobody touches for 3 minutes
    /// drops presentation to 5 fps (desktop clock, blinking cursor
    /// still visible); any input restores the governor cap at once.
    /// Saves battery without pausing the guest or losing state.
    private func startIdleSaver() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .running else { return }
                if Date().timeIntervalSince(self.lastInputAt) > 180,
                   !self.vnc.idleThrottled {
                    self.vnc.idleThrottled = true
                    self.vnc.fpsLimit = 5
                    self.governorText = "5 FPS · простой гостя, экономия батареи"
                }
                // Thermal/battery may have changed meanwhile.
                if !self.vnc.idleThrottled { self.applyGovernor() }
            }
        }
    }

    /// COMBO "auto-pause": backgrounding the app pauses the guest
    /// via QMP instead of letting iOS freeze/kill it mid-write;
    /// returning resumes only if we were the ones who paused.
    func handleScenePhase(active: Bool) {
        guard state == .running else { return }
        if !active, !autoPaused {
            autoPaused = true
            engine.pause()
            append("\n[Авто-пауза: приложение свёрнуто]\n")
        } else if active, autoPaused {
            autoPaused = false
            engine.resume()
            applyGovernor()
            append("\n[Продолжаем после сворачивания]\n")
        }
    }

    /// COMBO "preset with checkpoint": before installing a preset,
    /// commit the current system state (lbu) and stamp a marker, so
    /// a bad preset can be rolled back to the pre-preset overlay
    /// instead of reinstalling from scratch. One tap, two jobs.
    func installPreset(_ preset: Preset) {
        guard state == .running else { return }
        usage.recordAction()
        append("\n[Контрольная точка перед пресетом «\(preset.rawValue)»…]\n")
        send("lbu commit -d 2>/dev/null; echo \"preset-checkpoint $(date +%s) \(preset.rawValue)\" >> /root/.preset-history")
        send(preset.command)
        if JITManager.isAvailable {
            send(preset.warmupCommand)
        }
        send("lbu commit -d 2>/dev/null; echo [пресет установлен и сохранён]")
    }

    func sendControlC() { engine.send("\u{03}") }

    /// INVENTION "rescue button": one tap does the right safety
    /// action for the current state — running guest gets an lbu
    /// checkpoint, stopped VM gets an APFS disk snapshot. Classic
    /// apps make the user know which mechanism applies; we don't.
    func rescue() async {
        if state == .running {
            append("\n[Спасение: контрольная точка системы…]\n")
            send("lbu commit -d 2>/dev/null; echo [контрольная точка сохранена]")
        } else {
            await makeSnapshot()
        }
        usage.recordAction()
    }

    /// INVENTION "session capsule": the whole setup — profile,
    /// resources, snapshots list, lesson progress — as one small
    /// JSON file to share/backup/restore on another device.
    /// Classic VM export copies gigabytes; the capsule is kilobytes
    /// because Alpine itself re-downloads and packages reinstall
    /// from cache/presets.
    func sessionCapsule() -> URL? {
        struct Capsule: Codable {
            var config: VMConfig
            var snapshots: [Snapshot]
            var lessonsDone: String
            var exportedAt: Date
        }
        let capsule = Capsule(
            config: config, snapshots: snapshots,
            lessonsDone: UserDefaults.standard.string(forKey: "lessonsDone") ?? "",
            exportedAt: Date())
        guard let data = try? JSONEncoder().encode(capsule) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpine-session-capsule.json")
        try? data.write(to: url)
        return url
    }

    /// Send many lines (inbox transfer) without echoing base64
    /// into the terminal log.
    func sendLines(_ lines: [String]) {
        usage.recordAction()
        noteInput()
        append("[передача файла в гость: \(lines.count) строк]\n")
        for line in lines {
            engine.send(line + "\n")
        }
    }

    // MARK: - STEAL ghost session

    private var ghostBackupURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ghost-backup.img")
    }

    private func makeGhostBackup() async {
        let fm = FileManager.default
        let disk = await store.diskPath
        guard fm.fileExists(atPath: disk.path) else {
            append("[Ghost: диска ещё нет, откатывать нечего]\n")
            return
        }
        try? fm.removeItem(at: ghostBackupURL)
        do {
            try cloneFile(from: disk, to: ghostBackupURL)
            ghostBackupReady = true
            append("[Ghost-сессия: диск сохранён, после выключения предложу откат]\n")
        } catch {
            append("[Ghost: не удалось сохранить диск: \(error.localizedDescription)]\n")
        }
    }

    func ghostRollback() async {
        guard state == .stopped, ghostBackupReady else { return }
        let fm = FileManager.default
        let disk = await store.diskPath
        do {
            if fm.fileExists(atPath: disk.path) { try fm.removeItem(at: disk) }
            try cloneFile(from: ghostBackupURL, to: disk)
            append("[Ghost: изменения сессии откачены]\n")
        } catch {
            append("[Ghost: ошибка отката: \(error.localizedDescription)]\n")
        }
        ghostDiscard()
    }

    func ghostDiscard() {
        try? FileManager.default.removeItem(at: ghostBackupURL)
        ghostBackupReady = false
        ghostRollbackPending = false
    }

    // MARK: - Snapshots (disk copies; VM must be stopped)

    func makeSnapshot() async {
        guard state == .stopped else {
            append("Снапшот делается только при остановленной VM.\n")
            return
        }
        let fm = FileManager.default
        let folder = await store.snapshotsFolder
        let disk = await store.diskPath
        guard fm.fileExists(atPath: disk.path) else {
            append("Диска ещё нет — сначала запусти Alpine.\n")
            return
        }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = "snapshot-\(Int(Date().timeIntervalSince1970)).img"
            try cloneFile(from: disk, to: folder.appendingPathComponent(name))
            usage.recordAction()
            snapshots.append(Snapshot(name: "Снапшот \(snapshots.count + 1)",
                                      date: Date(), fileName: name))
            saveSnapshots()
            append("Снапшот сохранён.\n")
        } catch {
            append("Ошибка снапшота: \(error.localizedDescription)\n")
        }
    }

    func restoreSnapshot(_ snap: Snapshot) async {
        guard state == .stopped else {
            append("Откат — только при остановленной VM.\n")
            return
        }
        let fm = FileManager.default
        let src = await store.snapshotsFolder.appendingPathComponent(snap.fileName)
        let disk = await store.diskPath
        do {
            if fm.fileExists(atPath: disk.path) { try fm.removeItem(at: disk) }
            try cloneFile(from: src, to: disk)
            append("Откачено к «\(snap.name)».\n")
        } catch {
            append("Ошибка отката: \(error.localizedDescription)\n")
        }
    }

    func deleteSnapshot(_ snap: Snapshot) async {
        let url = await store.snapshotsFolder.appendingPathComponent(snap.fileName)
        try? FileManager.default.removeItem(at: url)
        snapshots.removeAll { $0.id == snap.id }
        saveSnapshots()
    }

    func resetImage() async {
        guard state == .stopped || state == .error else {
            append("Сначала выключи Alpine, потом удаляй образ.\n")
            return
        }
        try? await store.deleteAll()
        consoleStore.clear()
        append("Образ и диск удалены. Следующий запуск скачает Alpine заново.\n")
    }

    private func append(_ text: String) {
        consoleStore.append(text)
    }

    /// APFS clone: snapshot/restore is copy-on-write, near-instant
    /// and takes no extra space until the disk diverges. Falls back
    /// to a plain copy on non-APFS volumes.
    private func cloneFile(from src: URL, to dst: URL) throws {
        let rc = copyfile(src.path, dst.path, nil,
                          copyfile_flags_t(COPYFILE_CLONE | COPYFILE_ALL))
        if rc != 0 {
            try FileManager.default.copyItem(at: src, to: dst)
        }
    }

    private func saveConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: configKey)
        }
    }

    private func saveSnapshots() {
        if let data = try? JSONEncoder().encode(snapshots) {
            UserDefaults.standard.set(data, forKey: snapshotsKey)
        }
    }
}


/// Coalescing console buffer: serial chunks arrive many times per
/// second during boot; publishing each one redraws the terminal
/// Text (and scrolls) every time. Buffer and flush at most every
/// 100 ms; cap history at 60k chars (was 200k) — the terminal is
/// a log view, not an archive, and Text layout cost grows with it.
@MainActor
final class ConsoleStore: ObservableObject {
    @Published private(set) var text: String = ""
    private var pending: String = ""
    private var flushScheduled = false

    func append(_ chunk: String) {
        if pending.isEmpty { pending.reserveCapacity(8192) }
        pending += chunk
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 100_000_000)
            self?.flush()
        }
    }

    func clear() {
        pending = ""
        text = ""
    }

    private func flush() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        text += pending
        pending = ""
        if text.count > 80_000 {
            text = String(text.suffix(60_000))
        }
    }
}
