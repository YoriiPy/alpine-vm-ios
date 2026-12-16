import Foundation
import SwiftUI
import UIKit
import Darwin

@MainActor
final class VMController: ObservableObject {
    /// Shared instance so App Intents / Shortcuts drive the same VM.
    static let shared = VMController()
    @Published var state: VMState = .stopped {
        didSet { syncInputGate() }
    }
    /// Console text lives in its own store so serial output does
    /// not redraw the whole screen (display, status bar) — only
    /// the terminal view observes it.
    let consoleStore = ConsoleStore()
    @Published var downloadProgress: Double = 0
    /// Human boot phase shown on the loading screen (download %,
    /// engine start, waiting for first VNC frame, timeout hint).
    /// Before this the loading screen was a static spinner: a
    /// download, a qemu_init failure and a hung VNC all looked
    /// identical for minutes.
    @Published var bootStatus: String = ""
    /// Honest launch progress: completed boot milestones /
    /// total milestones for this launch (image, engine, kernel,
    /// DHCP if network on, OpenRC, first VNC frame if graphics
    /// on, login ready). Not a time estimate — the percent only
    /// moves when a real marker is observed, and the stage text
    /// says which milestone just completed.
    @Published var bootProgress: Double = 0
    @Published var bootStageText: String = ""
    private var bootMilestones: Set<String> = []
    private var pendingFirstSetup = false
    /// 1.5.91: data disk was seeded from the embedded
    /// offline XFCE image (or seeded on an earlier launch):
    /// the desktop autostarts from apkovl, so the serial
    /// first-setup must not fight LightDM for the console.
    private var embeddedDesktopSeeded = false
    /// First setup actually sent to the guest and not yet
    /// finished: SETUP_DONE was echoed by the guest since
    /// forever but nobody listened (noteGuestBootOutput
    /// returns early once login is marked), so the app
    /// never knew XFCE install finished, failed at apk,
    /// or LightDM never came up — all looked like a hang.
    /// Markers are typed as SETUP""_DONE so the tty echo of
    /// the input line itself cannot trigger them early.
    @Published var firstSetupRunning = false
    private var firstSetupStartedAt: Date?
    private var firstSetupTail = ""
    /// Serial listener for the one-tap XFCE install. Login
    /// scanning stops at the login milestone, which used to
    /// drop SETUP_DONE on the floor.
    private var xfceSetupListening = false
    private var xfceSetupTail = ""
    private var awaitingXFCEFrame = false
    /// 1.5.89 GUI-first: the first visible screen is the
    /// graphical loading screen, never tty1. It lifts only
    /// when a real XFCE session frame is presented after
    /// the guest DESKTOP_READY marker (xfwm4 alive) or
    /// SETUP_DONE — a console frame never counts.
    @Published private(set) var desktopFrameProvenThisLaunch = false
    /// Manual escape from the loading cover. Does not count
    /// as a proven desktop frame: the next real XFCE frame
    /// still confirms, and the next start covers tty again.
    @Published private(set) var userRevealedConsole = false
    private var desktopReadyTail = ""
    var graphicalLoadingVisible: Bool {
        config.enableGraphics
            && (state == .booting || state == .running
                || state == .downloading)
            && !desktopFrameProvenThisLaunch
            && !userRevealedConsole
    }

    func revealConsoleDuringBoot() {
        userRevealedConsole = true
        append("[Консоль открыта вручную. Рабочий стол всё ещё ждём.]\n")
    }

    /// Single owner of first-setup lifecycle teardown. Clean
    /// exit used to skip it (only onError/reset cleared):
    /// firstSetupRunning stayed true for the process life
    /// (second tap forever "already running"), and the armed
    /// XFCE-frame one-shot survived into shutdown repaints.
    private func clearFirstSetupLifecycle() {
        if installIsSetup { endInstall() }
        firstSetupRunning = false
        pendingFirstSetup = false
        xfceSetupListening = false
        xfceSetupTail = ""
        awaitingXFCEFrame = false
        vnc.cancelNextPresentedFrame()
    }

    // MARK: - Honest install progress (setup + presets)
    //
    // A long apk in TCI used to look exactly like a hang:
    // first setup showed one static «несколько минут» line
    // until XFCE_INSTALLED, a preset showed nothing at all
    // in the host (verdict only as a console line), and a
    // second preset tap queued behind the first in the
    // shell. No fake percents here: the guest prints stage
    // markers (split echo, so the tty echo of the command
    // cannot fake them), the host shows the real stage,
    // elapsed time, the last meaningful guest line, and —
    // past 30 s without any output — how long the guest
    // has been silent, so work and a hang stop looking
    // identical. Pause freezes both clocks: a paused guest
    // is not «silent», it is stopped on purpose.
    @Published private(set) var installTitle = ""
    @Published private(set) var installStage = ""
    @Published private(set) var installLastLine = ""
    @Published private(set) var installElapsed = 0
    @Published private(set) var installSilence = 0
    private var installIsSetup = false
    private var installStartedAt: Date?
    private var installLastOutputAt: Date?
    private var installTimer: Timer?
    private var installTail = ""
    private var installLineBuffer = ""
    private var installEchoLines: Set<String> = []
    /// Highest setup chunk the guest confirmed executed
    /// (LINOVA_CHUNK_DONE_<n>). The setup script is ~200
    /// lines / >20 KB: blasting it into the serial tty in
    /// one go overflows the guest canonical input queue
    /// (~4 KB) while apk keeps the shell busy, lines are
    /// silently dropped and install hangs on «подготовка»
    /// with the guest silent 243 s (device, 1.5.87).
    /// Chunks target <=1.6 KB (heredoc chunks stay <2.6 KB), next only after guest ack.
    private var setupChunkAcked = -1
    var installActive: Bool { !installTitle.isEmpty }
    static let installStageNames: [String: String] = [
        "network": "сеть и DNS гостя",
        "update": "обновление списка пакетов (apk update)",
        "disktools": "инструменты диска (apk)",
        "disk": "раздел и файловая система диска",
        "desktop": "рабочий стол XFCE (apk, самая долгая часть)",
        "extras": "дополнительно: звук, SSH, zram (apk)",
        "save": "сохранение на диск (lbu commit)",
        "session": "запуск рабочего стола",
        "checkpoint": "контрольная точка (lbu commit)",
        "ubuntu": "Ubuntu-привычки и классический набор (apk)",
        "preset": "пакеты пресета (apk)",
        "presetsave": "сохранение пресета на диск (lbu commit)",
    ]
    var installProgressText: String {
        guard installActive else { return "" }
        var parts = ["\(installTitle): \(installStage)",
                     "идёт \(Self.clockText(installElapsed))"]
        if guestPaused {
            parts.append("Linux на паузе")
        } else if installSilence >= 30 {
            parts.append("гость молчит \(installSilence) с")
            if installSilence >= 180 {
                // Named stall, not endless waiting: guest
                // heartbeat (20 s) is dead too, so this is
                // a wedged console/guest, not a slow apk.
                parts.append("зависание: нет heartbeat гостя, этап «\(installStage)»")
            } else if installSilence >= 120 {
                parts.append("долгое молчание: сеть/apk в TCI или консоль гостя")
            }
        }
        var text = parts.joined(separator: " · ")
        if !installLastLine.isEmpty {
            text += "\nГость: \(installLastLine)"
        }
        return text
    }
    static func clockText(_ secs: Int) -> String {
        let s = max(0, secs)
        if s >= 3600 {
            return String(format: "%d:%02d:%02d",
                          s / 3600, s / 60 % 60, s % 60)
        }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    private func beginInstall(title: String, stage: String,
                              isSetup: Bool,
                              echoLines: [String]) {
        installTitle = title
        installStage = stage
        installLastLine = ""
        installElapsed = 0
        installSilence = 0
        installIsSetup = isSetup
        installStartedAt = Date()
        installLastOutputAt = Date()
        installTail = ""
        installLineBuffer = ""
        installEchoLines = Set(echoLines)
        installTimer?.invalidate()
        installTimer = Timer.scheduledTimer(
            withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickInstall() }
        }
    }
    private func tickInstall() {
        guard installActive,
              let started = installStartedAt,
              let lastOut = installLastOutputAt else { return }
        if guestPaused {
            // Freeze both clocks while the guest is held:
            // elapsed must not grow over a pause the user
            // (or the tunnel) imposed, and silence during a
            // pause proves nothing about a hang.
            installStartedAt = started.addingTimeInterval(1)
            installLastOutputAt = lastOut.addingTimeInterval(1)
            return
        }
        let now = Date()
        installElapsed = Int(now.timeIntervalSince(started))
        installSilence = Int(now.timeIntervalSince(lastOut))
    }
    private func endInstall() {
        installTimer?.invalidate()
        installTimer = nil
        installTitle = ""
        installStage = ""
        installLastLine = ""
        installElapsed = 0
        installSilence = 0
        installStartedAt = nil
        installLastOutputAt = nil
        installTail = ""
        installLineBuffer = ""
        installEchoLines = []
    }
    /// Stage markers + last guest line + preset verdict,
    /// watched only while an install we sent is in flight.
    private func noteInstallOutput(_ text: String) {
        guard installActive else { return }
        installLastOutputAt = Date()
        installSilence = 0
        installTail = String((installTail + text).suffix(1024))
        if let r = installTail.range(
            of: "LINOVA_CHUNK_DONE_", options: .backwards) {
            let digits = installTail[r.upperBound...]
                .prefix(while: { $0.isNumber })
            if let n = Int(digits), n > setupChunkAcked {
                setupChunkAcked = n
            }
        }
        // Latest stage marker in the tail wins; markers are
        // typed LINOVA_STAGE_""desktop in the guest command
        // so the echoed input line never contains them.
        var latest: (pos: Int, name: String)?
        for (id, name) in Self.installStageNames {
            if let r = installTail.range(
                of: "LINOVA_STAGE_" + id,
                options: .backwards) {
                let pos = installTail.distance(
                    from: installTail.startIndex,
                    to: r.lowerBound)
                if latest == nil || pos > latest!.pos {
                    latest = (pos, name)
                }
            }
        }
        if let latest, latest.name != installStage {
            installStage = latest.name
            Stability.journal(
                "install stage: \(installTitle) -> \(latest.name)")
        }
        // Last meaningful complete guest line. Echoed input
        // lines we sent, marker lines and very long lines
        // (the echoed preset compound) are not guest news.
        installLineBuffer += text
        let normalized = installLineBuffer
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(
            separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        installLineBuffer = lines.popLast() ?? ""
        if installLineBuffer.count > 4096 {
            installLineBuffer = String(
                installLineBuffer.suffix(1024))
        }
        for raw in lines {
            let line = raw.trimmingCharacters(
                in: .whitespaces)
            if line.isEmpty || line.count > 140
                || line.contains("LINOVA_STAGE_")
                || line.contains("LINOVA_CHUNK_DONE_")
                || line.contains("LINOVA_HEARTBEAT_")
                || installEchoLines.contains(line) {
                continue
            }
            installLastLine = line.count > 90
                ? String(line.prefix(89)) + "…"
                : line
        }
        if !installIsSetup {
            // Preset verdicts (split echo in the compound
            // line) end the install; the warmup that may
            // follow is background nice work, not install.
            let verdicts = [
                "[пресет установлен и сохранён]",
                "[пресет установлен, но НЕ сохранён на диск: lbu не прошёл]",
            ]
            if verdicts.contains(where: installTail.contains) {
                bootStatus = verdicts.first(
                    where: installTail.contains) ?? ""
                endInstall()
            } else if installTail.contains(
                "[пресет НЕ установлен: команда завершилась с кодом") {
                bootStatus = "Пресет не установился — смотри консоль"
                endInstall()
            }
        }
    }
    private var bootMilestoneTotal = 7
    private var bootConsoleTail = ""
    @Published var lastError: String = ""
    private var jitWaitTimer: Timer?
    /// Forced pause after a download: only the Continue button
    /// proceeds. Auto-continue on P_TRACED would defeat it —
    /// P_TRACED stays set after switching LocalDevVPN to a
    /// download VPN, while the StikDebug tunnel is dead.
    @Published var jitWaitManualOnly = false
    /// 1.4: 15 s pause after an image download before the
    /// engine may start. Gives the user time to drop the
    /// download VPN and restore LocalDevVPN/StikDebug; the
    /// Continue button skips it, and auto-continue after the
    /// countdown still requires a live debugger + tunnel, so
    /// the pause can never wave a dead tunnel into qemu_init.
    @Published var jitWaitCountdown = 0
    @Published var jitAttachedNow = false
    /// Live JIT truth, refreshed every 2 s in every state:
    /// debugger attached NOW + LocalDevVPN tunnel up + source
    /// engine. Toggling LocalDevVPN flips this (and every JIT
    /// pill/lightning in the UI) without an app restart, a
    /// re-download or a crash — JIT simply turns off/on.
    @Published var jitLive = false
    /// Engine chosen for the current/last launch: JIT when
    /// the debugger+tunnel were live at start, TCI otherwise.
    /// The tunnel monitor only pauses a JIT guest; a TCI
    /// guest does not care about LocalDevVPN at all.
    @Published var engineMode: EngineMode = .jit
    /// QEMU already ran in this process (one-shot engine):
    /// the assistant must promise an app restart, not a
    /// relaunch it cannot deliver.
    var engineHasRun: Bool { engine.hasRun }
    /// Port SSH hints must name: the probed/selected port
    /// of the launched guest, not the saved preference —
    /// when 2222 was busy the guest listens elsewhere and
    /// a hint with config.sshPort sends the user nowhere.
    var sshHintPort: Int { engine.selectedSSHPort ?? config.sshPort }
    /// Same rule for the code-server forward: name the
    /// probed port the launched guest actually got
    /// (8080 busy on the iPhone shifts it), not 8080.
    var codeHintPort: Int { engine.selectedCodePort ?? 8080 }
    /// The guest is dead enough to touch its disk: snapshot,
    /// restore, ghost rollback, reset. .error counts — after
    /// a crash/failed start the disk is exactly what the user
    /// wants to roll back, and makeSnapshot already allowed
    /// it while restore/UI demanded .stopped only, so the
    /// recovery door was shut in the state it exists for.
    /// !engine.running closes the other side: onError fires
    /// before the QEMU thread finishes (rc != 0 path), and
    /// cloning/deleting the disk under a still-dying thread
    /// is the same race in reverse.
    var guestStoppedForDisk: Bool {
        (state == .stopped || state == .error) && !engine.running
    }
    /// Effective config Engine actually launched (after its
    /// downgrade/normalization): dynRes ceiling and
    /// fullscreen pixel budget read this, not the saved
    /// profile, so thermal/TCI/safe shrink cannot be undone.
    @Published private(set) var launchedConfig: VMConfig?
    /// Saved config exactly as the launch plan captured it
    /// (before planner shrink). Applying a profile while
    /// the guest runs used to relabel the UI and log
    /// «применён» while CPU/RAM/disk/JIT-cache of the live
    /// guest never moved — only the live half (FPS,
    /// governor, thermal) did. Pending = launch-bound
    /// fields of the saved config differ from this snapshot
    /// while booting/running. Comparing against
    /// launchedConfig instead would claim pending forever
    /// whenever the planner shrank the launch. Cleared on
    /// exit/error: after that the saved config is simply
    /// what the next launch (app restart) will use.
    @Published private(set) var configAtLaunch: VMConfig?
    var profilePendingNextLaunch: Bool {
        guard state == .running || state == .booting,
              let atLaunch = configAtLaunch else { return false }
        return config.launchBoundDiffers(from: atLaunch)
    }
    /// Status-bar truth while the guest is up: the profile
    /// and resources actually running, plus the saved one
    /// waiting for the next launch when they differ.
    var runningProfileText: String {
        guard state == .running || state == .booting,
              let atLaunch = configAtLaunch else {
            return "\(config.profileDisplayName) · \(config.cpuCores) CPU · \(config.memoryMB) МБ"
        }
        let actual = launchedConfig ?? atLaunch
        let base = "\(atLaunch.profileDisplayName) · \(actual.cpuCores) CPU · \(actual.memoryMB) МБ"
        return profilePendingNextLaunch
            ? base + " · «\(config.profileDisplayName)» при запуске"
            : base
    }
    /// One-shot "Без JIT" button: force TCI for the next
    /// launch only, without flipping the persisted toggle.
    private var forceTCINextLaunch = false
    /// Explicit user override of the AI JIT circuit breaker.
    private var forceJITNextLaunch = false
    private var jitLostAutoRetried = false
    /// Breaker tripped: pause for an explicit user choice
    /// (Продолжить = retry JIT, Без JIT = TCI) instead of
    /// auto-switching to TCI in the same launch flow — in
    /// 1.5.27 that TCI died in qemu_init too (Grok report).
    private var breakerPaused = false

    func startWithoutJIT() async {
        jitLostAutoRetried = false
        forceTCINextLaunch = true
        await start()
    }

    func startWithJIT() async {
        jitLostAutoRetried = false
        forceJITNextLaunch = true
        await start()
    }
    @Published var tunnelLive = "none"
    /// Guest was QMP-paused by us because the tunnel died
    /// mid-run: new TCG translations would brk into a dead
    /// debugger and kill the process, so the guest waits
    /// paused instead. Resumed automatically when the tunnel
    /// and debugger are back.
    @Published var jitPausedForTunnel = false {
        didSet { syncInputGate() }
    }
    private var jitMonitorTimer: Timer?
    private var jitMonitorTick = 0
    @Published private(set) var manualPaused = false {
        didSet { syncInputGate() }
    }
    @Published var bootStartedAt: Date?
    @Published var config = VMConfig() {
        didSet {
            // FPS/governor/profile changes apply live, not only
            // at the next 30 s idle-timer tick.
            if state == .running, !vnc.idleThrottled,
               (oldValue.fpsLimit != config.fpsLimit
                || oldValue.fpsPriority != config.fpsPriority
                || oldValue.fpsTarget != config.fpsTarget
                || oldValue.governorAggressiveness
                    != config.governorAggressiveness
                || oldValue.thermalLimit != config.thermalLimit
                || oldValue.profile != config.profile
                || oldValue.autoModeEnabled
                    != config.autoModeEnabled) {
                if !config.autoModeEnabled {
                    autoFPSCap = nil
                    autoTier = nil
                    autoTierCandidate = nil
                    autoTierStreak = 0
                    autoText = ""
                }
                applyGovernor()
            }
            // Thermal limit/profile change must move the
            // guest ladder now, not at the next thermalState
            // notification (fair can hold forever: cool never
            // capped, performance never released, the 60 s
            // cooler-hold never even started). Outside the
            // idleThrottled gate: idle FPS must not block
            // heat protection.
            if state == .running,
               oldValue.thermalLimit != config.thermalLimit
                || oldValue.profile != config.profile {
                applyThermalLadder()
            }
            // Wide settings honesty: touching a detailed setting
            // after applying a profile relabels the setup «Своя»,
            // so the profile name never claims values it no longer
            // has. Guarded against the relabel re-entering didSet.
            if !normalizingConfig, config.profile != .custom,
               !config.matchesCurrentPreset {
                normalizingConfig = true
                config.profile = .custom
                normalizingConfig = false
            }
            vnc.clipboardEnabled = config.clipboardSync
        observeMemoryPressure()
            // No ShopiAutoReport.flush() here: didSet fires on
            // every stepper tick and flush decoded the queue
            // each time (POST storm on a slow endpoint). Flush
            // happens on launch and on enqueue.
            if (!config.idleSaverEnabled || config.fpsPriority),
               vnc.idleThrottled {
                vnc.idleThrottled = false
                applyGovernor()
            }
            scheduleSaveConfig()
        }
    }
    private var normalizingConfig = false
    private var saveConfigTask: Task<Void, Never>?
    /// User's own saved profile («Своя настройка»), persisted
    /// separately so applying a preset never destroys it.
    @Published var customProfile: VMConfig?
    @Published var snapshots: [Snapshot] = []
    /// COMBO #12: user guest-app shortcuts (builtins are static).
    @Published var guestShortcuts: [GuestShortcut] = []
    /// COMBO governor output, shown in UI so the FPS cap is never
    /// a mystery: "20 FPS · устройство горячее".
    @Published var governorText: String = ""
    /// Honest measured presentation FPS (decays when frames
    /// stop); shown next to the FPS-priority target.
    @Published var measuredFPS: Double = 0
    /// Live fullscreen request from the local AI chat;
    /// ContentView owns the actual @State and follows this.
    @Published var fullscreenRequested: Bool? = nil
    /// 🤖 Auto mode (AutoPilot) live verdict for settings/UI:
    /// tier + load score + reason. Empty while auto mode off.
    @Published var autoText: String = ""
    private var autoTier: AutoPilot.Tier?
    private var autoTierCandidate: AutoPilot.Tier?
    private var autoTierStreak = 0
    private var autoFPSCap: Int?
    /// COMBO #14 guest thermal ladder state for Quick Menu;
    /// empty while the device is cool enough (step 0–1).
    @Published var thermalText: String = ""
    private var thermalStep = 0
    /// Guest-side ladder confirmation. thermalStep is the
    /// DESIRED step; it used to commit (and UI/journal claim
    /// "ограничен") before anything was sent, the receipt
    /// marker was never parsed, engine.send's Bool was
    /// dropped, and guard step != thermalStep then blocked
    /// every re-apply while severity held — a hot start sent
    /// the line into getty and the cap simply never existed
    /// all session. Now pending until the guest echoes the
    /// marker with the cpu.max readback; bounded retries.
    private var thermalPendingStep: Int?
    private var thermalConfirmedStep: Int?
    private var thermalSendAttempts = 0
    private var thermalTail = ""
    private var thermalRetryTask: Task<Void, Never>?
    private var thermalCoolerSince: Date?
    private var thermalRecheckTask: Task<Void, Never>?
    /// Ghost session: rollback offer pending after shutdown.
    @Published var ghostRollbackPending = false
    /// Image store (магазин образов): active pack + installed sizes.
    @Published var activeImagePackID = ImageStore.catalog[0].id
    @Published var installedImageBytes: [String: Int64] = [:]
    @Published var imageBusy = false
    @Published var imageStatus = ""
    private var ghostBackupReady = false
    /// Recorded at backup time for the rollback integrity
    /// gate (same size + sampled-CRC check snapshots get;
    /// ghost rollback used to clone whatever file sat
    /// there, unverified).
    private var ghostBackupBytes: Int64 = 0
    private var ghostBackupFingerprint: UInt32?
    private var startInProgress = false
    private var engineFailed = false
    @Published private(set) var autoPaused = false {
        didSet { syncInputGate() }
    }
    /// Memory-pressure pause is its own reason: sharing
    /// autoPaused with background deadlocked resume
    /// (foreground critical pause had no path to clear,
    /// and poisoned the next background pause).
    @Published private(set) var memoryPaused = false {
        didSet { syncInputGate() }
    }
    /// Pause owners stack: manual / background-auto /
    /// memory-pressure / JIT-tunnel each hold the guest
    /// independently, and the engine resumes only when no
    /// owner remains. Guest exit/error clears every owner —
    /// a stale auto/memory flag from the dead guest used to
    /// block the next guest's tunnel-resume forever (only
    /// jit/manual were reset in onExit/onError).
    private func clearPauseOwners() {
        manualPaused = false
        autoPaused = false
        memoryPaused = false
        jitPausedForTunnel = false
    }
    private var otherPauseOwnersHold: Bool {
        manualPaused || memoryPaused || jitPausedForTunnel
    }
    /// Command door: serial bytes sent into a QMP-paused
    /// guest are not lost — the chardev buffers them and
    /// they execute on resume, minutes later and out of
    /// context (preset install after the tunnel returns,
    /// Ctrl+C interrupting whatever runs then, an inbox
    /// file transfer the UI already called done). During
    /// shutdown they race the poweroff. Refuse honestly
    /// instead of queueing a delayed surprise. Internal
    /// idempotent thermal ladder bypasses this on purpose:
    /// applying it on wake is exactly right. Guest
    /// resolution (xrandr) is desired state instead: held
    /// while this door is shut, delivered when it opens,
    /// judged only while the guest can answer.
    /// Any pause owner holds the guest right now.
    var guestPaused: Bool {
        manualPaused || autoPaused || memoryPaused
            || jitPausedForTunnel
    }
    var isShuttingDown: Bool { shuttingDown }
    /// One UI truth for pause/resume/stop availability.
    /// Palette, quick menu and main screen each used to
    /// guess from `state == .running` alone: Resume was
    /// enabled with no pause, Pause/Stop stayed enabled
    /// through shutdown, guest commands/presets/clipboard
    /// looked available while the command door was shut,
    /// and DisplayView kept its own @State paused that
    /// desynced on tunnel/background/memory auto-pause
    /// (label said «Пауза» over a frozen guest, the pad
    /// overlay stayed up, a tap stacked a manual owner
    /// instead of resuming). Pause stays available while
    /// only auto owners hold the guest — it adds the
    /// manual owner so the guest cannot auto-resume
    /// against an explicit request (pause() semantics).
    var canPauseGuest: Bool {
        state == .running && !shuttingDown && !manualPaused
    }
    var canResumeGuest: Bool {
        state == .running && !shuttingDown && guestPaused
    }
    var canStopGuest: Bool {
        state == .running && !shuttingDown
    }
    var guestAcceptsCommands: Bool {
        state == .running && !shuttingDown
            && !manualPaused && !autoPaused
            && !memoryPaused && !jitPausedForTunnel
    }
    /// VNC input follows the same door as serial commands:
    /// every pause-owner/state/shutdown change re-syncs the
    /// gate via didSet, so no door can forget. Closing it
    /// releases held keys/buttons inside VNCClient.
    private func syncInputGate() {
        vnc.setInputGate(open: guestAcceptsCommands)
    }
    var commandDoorRefusal: String {
        if shuttingDown {
            return "Linux выключается — команда не отправлена."
        }
        if jitPausedForTunnel {
            return "Linux на паузе: JIT-туннель мёртв. Команда не отправлена — выполнится сама пауза, когда туннель вернётся, а команду повтори после."
        }
        return "Linux на паузе — команда не отправлена. Сначала продолжи VM."
    }
    /// Shutdown in progress: every pause-adding door
    /// (manual/background/memory/tunnel) must stay shut
    /// until exit/error, or the guest is paused mid-
    /// poweroff and graceful stop degrades to the 15 s
    /// unclean force-quit. Reset on exit/error/start.
    @Published private(set) var shuttingDown = false {
        didSet { syncInputGate() }
    }
    /// Reboot asked through any door: -no-reboot makes
    /// QEMU exit and one qemu_init per process means the
    /// app itself must restart to boot again. The flag
    /// makes onExit say exactly that (not a plain stop)
    /// and suppresses the ghost-rollback offer, which
    /// makes no sense after a reboot the user asked for.
    /// Cleared on exit/error and by forceStop escalation.
    private var rebootPending = false
    private var lastInputAt = Date()
    private var idleTimer: Timer?
    // BOOST dynamic resolution state (Games profile only).
    private var dynResTimer: Timer?
    private var dynResIndex = 0
    private var dynResMaxIndex = 0
    private var dynResDownStreak = 0
    private var dynResUpStreak = 0
    private var dynResCooldownUntil = Date.distantPast
    private var dynResDisabled = false
    /// Desired guest resolution, one owner for the dynamic
    /// ladder, fullscreen and the exit-fullscreen restore.
    /// It used to be three fire-and-forget xrandr lines:
    /// dynResIndex/fullscreenTarget committed before the
    /// guest resized, the send Bool was dropped, and one
    /// 10 s check disabled dynamic resolution for the
    /// whole session when the mismatch was transient
    /// (guest paused, X not up yet, line eaten by getty,
    /// VNC down so guestWidth was stale, fullscreen had
    /// superseded the pending ladder step). Now the target
    /// stays desired until VNC proves the guest resized:
    /// delivery held until login + command door, judging
    /// only while the guest can answer, bounded retries,
    /// honest journal instead of a silent latch.
    private var desiredResolution: (w: Int, h: Int)?
    private var desiredResolutionSource = ""
    private var desiredResolutionAttempts = 0
    private var desiredResolutionSentAt = Date.distantPast
    private var vncWatchdog: Timer?
    private var vncReconnects = 0
    /// First-frame wait (1.5.40 video: qemu_init passed, 42%
    /// for 13 reconnect attempts, then the process died and
    /// recovery shrank the ladder to 1 core/256 MB, making
    /// the next TCI boot slower still). The wait is adaptive
    /// and never kills the guest: past the budget the screen
    /// says the frame has not come and offers «Подождать
    /// ещё» instead of a silent death spiral.
    @Published var waitingFirstFrame = false
    @Published var firstFrameTimedOut = false
    private var firstFrameBudgetSeconds = 180
    private var firstFrameDeadline: Date?
    private var lastSerialAt: Date?
    private var lastVNCConnectAt = Date.distantPast
    private var lastVNCWaitLogAt = Date.distantPast
    /// Connected-but-frozen first frame (QEMU VNC
    /// surface-switch race): stage 0 = next action is a
    /// non-incremental refresh, 1 = reconnect. The old
    /// watchdog only acted when disconnected, so a live
    /// link with no frame ever was waited on forever.
    private var frameStallStage = 0
    private var lastFrameStallActionAt = Date.distantPast

    /// Seconds to wait for the first VNC frame before
    /// surfacing «кадр не пришёл» (never before killing
    /// anything — nothing is killed at all). TCI interprets
    /// every guest instruction: kernel+initramfs+XFCE first
    /// paint legitimately takes minutes, and a ladder-shrunk
    /// plan (1 core, small RAM) takes longer, not shorter.
    static func firstFrameBudget(mode: EngineMode,
                                 ladder: Int,
                                 ramMB: Int) -> Int {
        if ladder >= 3 { return 1200 }
        if ladder >= 2 || ramMB <= 384 { return 900 }
        return mode == .tci ? 600 : 180
    }
    // True fullscreen: guest resolution matched to the device
    // aspect; dynamic resolution pauses so the 16:9 ladder does
    // not fight the fullscreen mode.
    private var fullscreenActive = false
    private var preFullscreenResolution: (w: Int, h: Int)?
    private var fullscreenTarget: (w: Int, h: Int)?

    let vnc = VNCClient()
    let usage = UsageStats()
    private let store = ImageStore()
    private let engine = Engine()
    /// Serial queue for every disk-file operation (snapshot
    /// clone/fingerprint/preview, restore swap, ghost backup,
    /// slot deletion). VMController is @MainActor, so these
    /// used to run synchronously on main: an APFS clone is
    /// fast, but the non-APFS fallback is a full multi-GB
    /// copyItem, the preview is a framebuffer copy + render +
    /// JPEG encode, and deleting a multi-GB slot is not free
    /// either — each froze the UI for its whole duration.
    /// Serial, so a queued delete can never race the clone
    /// that follows it. diskBusy is the main-side interlock
    /// the synchronous version got for free: start() and a
    /// second snapshot/restore must not interleave with an
    /// in-flight clone of the live disk.
    private let diskQueue = DispatchQueue(
        label: "linovavm.disk", qos: .utility)
    private var diskBusy = false

    private func diskWork<T>(
        _ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { cont in
            diskQueue.async { cont.resume(returning: work()) }
        }
    }

    /// Download-progress gate, checked on the caller's thread
    /// BEFORE hopping to main: URLSession progress can fire
    /// hundreds of times/s, and the old code created a
    /// MainActor task for every callback just to discover
    /// the change was under 1% and drop it.
    private final class ProgressGate {
        private let lock = NSLock()
        private var lastSent = -1.0
        func worthSending(_ p: Double) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if p >= 1 || lastSent < 0
                || abs(p - lastSent) >= 0.01 {
                lastSent = p >= 1 ? -1 : p
                return true
            }
            return false
        }
    }
    private nonisolated let progressGate = ProgressGate()
    private let configKey = "vmConfig"
    private let snapshotsKey = "snapshots"
    private let customProfileKey = "customProfile"
    private let guestShortcutsKey = "guestShortcuts"
    /// Ghost state is persisted, not just in memory: the
    /// ready flag used to die with the process, so a kill
    /// mid-session (jetsam, crash, swipe) or at the
    /// rollback alert orphaned the multi-GB backup in
    /// Documents forever — no offer on next launch, the
    /// next ghost start silently overwrote it.
    private let ghostArmedKey = "ghostBackupArmed"
    private let ghostBytesKey = "ghostBackupBytes"
    private let ghostFingerprintKey = "ghostBackupFingerprint"

    init() {
        if let data = UserDefaults.standard.data(forKey: configKey),
           let saved = try? JSONDecoder().decode(VMConfig.self, from: data) {
            config = saved
        }
        if let data = UserDefaults.standard.data(forKey: customProfileKey),
           let saved = try? JSONDecoder().decode(VMConfig.self, from: data) {
            customProfile = saved
        }
        vnc.clipboardEnabled = config.clipboardSync
        observeMemoryPressure()
        ShopiAutoReport.flush()
        if let data = UserDefaults.standard.data(forKey: snapshotsKey),
           let saved = try? JSONDecoder().decode([Snapshot].self, from: data) {
            snapshots = saved
        }
        if let data = UserDefaults.standard.data(forKey: guestShortcutsKey),
           let saved = try? JSONDecoder().decode([GuestShortcut].self, from: data) {
            guestShortcuts = saved.filter { $0.isValid }
        }
        engine.onGuestStateKnown = { [weak self] paused in
            Task { @MainActor in
                guard let self, self.state == .running,
                      !self.shuttingDown else { return }
                self.append(paused
                    ? "[Гость подтвердил паузу (QMP STOP)]\n"
                    : "[Гость подтвердил продолжение (QMP RESUME)]\n")
            }
        }
        engine.onJITLost = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.jitLostAutoRetried {
                    // Second JIT-lost in one process: honest
                    // error, never a silent .running hang.
                    self.engineFailed = true
                    self.lastError = "JIT отвалился повторно. Перезапусти приложение или запусти без JIT."
                    self.bootStatus = self.lastError
                    self.append("[\(self.lastError)]\n")
                    self.state = .error
                    return
                }
                self.jitLostAutoRetried = true
                // The first start() has already set .running
                // by the time this MainActor task can run.
                // Without resetting state, start() guard
                // silently discarded auto-TCI and UI hung in
                // .running forever (audit P0).
                for _ in 0..<100 where self.startInProgress {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                self.engineFailed = false
                self.state = .stopped
                self.forceTCINextLaunch = true
                self.append("[JIT отвалился перед стартом — сам запускаю без JIT (TCI).]\n")
                await self.start()
            }
        }
        engine.onAudioStatus = { [weak self] text in
            Task { @MainActor in self?.append("[\(text)]\n") }
        }
        engine.onDiskStatus = { [weak self] text in
            Task { @MainActor in self?.append("[\(text)]\n") }
        }
        engine.onOutput = { [weak self] text in
            Task { @MainActor in
                self?.lastSerialAt = Date()
                self?.noteGuestBootOutput(text)
                self?.noteFirstSetupOutput(text)
                self?.noteDesktopReadyOutput(text)
                self?.noteInstallOutput(text)
                self?.noteThermalOutput(text)
                self?.append(text)
            }
        }
        vnc.onFirstFrame = { [weak self] in
            // A frame can be QEMU's empty framebuffer before
            // kernel boot. It does NOT prove the launch and
            // must not disarm ladder/breaker; login does.
            Task { @MainActor in
                // Proven link resets the reconnect budget:
                // 60 lifetime drops (LC background returns)
                // must not kill reconnect forever.
                self?.vncReconnects = 0
                self?.frameStallStage = 0
                self?.lastFrameStallActionAt = .distantPast
                if self?.waitingFirstFrame == true {
                    let waited = Int(Date().timeIntervalSince(
                        self?.bootStartedAt ?? Date()))
                    Stability.journal(
                        "first vnc frame after \(waited)s")
                }
                // «Display output is not active» placeholder:
                // a frame presented while the guest is paused
                // (JIT tunnel/background/memory owner) is
                // QEMU's inactive-display card, not a working
                // screen. Counting it as stage 4/7 disarmed
                // the first-frame watchdog and the boot hung
                // forever on a paused guest (device screenshot
                // 1.5.83, JIT, 57%). Keep waiting, reconcile
                // the pause, let the real frame count later.
                if self?.guestPaused == true
                    || self?.engine.knownGuestPaused == true {
                    Stability.journal(
                        "vnc frame while guest paused: not counted as first frame, reconciling pause")
                    self?.reconcileGuestRunState()
                    return
                }
                let wasReboot = self?.rebootPending == true
                self?.waitingFirstFrame = false
                // Setup lifecycle is owned by its serial
                // markers / exit / error: a (re)connect frame
                // during apk must not kill the marker watcher
                // or a queued first setup.
                self?.firstFrameTimedOut = false
                self?.firstFrameDeadline = nil
                UserDefaults.standard.set(
                    true, forKey: "everProvenFirstFrame")
                self?.markBootMilestone("screen",
                    "Первый кадр экрана (VNC) получен")
            }
        }
        // Crash recovery: marker set on start, cleared on clean
        // exit. Still set at launch = app died while VM ran.
        if UserDefaults.standard.bool(forKey: "vmWasRunning") {
            let stage = UserDefaults.standard.string(forKey: "vmLaunchStage") ?? "неизвестная стадия"
            // Consume recovery exactly once, before any report
            // work: reopening without a launch must not replay
            // the same crash forever.
            UserDefaults.standard.set(false, forKey: "vmWasRunning")
            UserDefaults.standard.synchronize()
            Stability.journal("recovered after crash/kill, stage=\(stage)")
            // Show the reason on screen, not only in console:
            // crash at qemu_init almost always = JIT/TXM gate
            // (no debugger or wrong script) on source engine.
            let proven = UserDefaults.standard.bool(
                forKey: "lastLaunchProven")
            let unprovenRunning = stage.hasPrefix("running")
                && !proven
            // Death AFTER the kernel milestone is not a
            // qemu_init crash: the engine and kernel proved
            // themselves, the process died later (jetsam /
            // host kill while waiting for the first frame).
            // Arming the ladder here shrank the next launch
            // to 1 core/256 MB and made the TCI first frame
            // later still — the 1.5.40 death spiral.
            let kernelProvenDeath = stage == "running-kernel"
                && !proven
            if kernelProvenDeath {
                Stability.journal(
                    "death after kernel milestone: "
                    + "ladder not armed")
            }
            if stage.hasPrefix("qemu_init")
                || stage.hasPrefix("pre_qemu_init")
                || (unprovenRunning && !kernelProvenDeath) {
                // Next start auto-shrinks the engine (tb 16 MB,
                // 1 core, no sound) instead of repeating the
                // exact crash; reset on first qemu_init success.
                UserDefaults.standard.set(
                    JITManager.qemuInitCrashCount + 1,
                    forKey: "qemuInitCrashCount")
                UserDefaults.standard.synchronize()
            }
            var reason = stage.hasPrefix("qemu_init")
                ? JITManager.crashExplanation(stage: stage)
                : stage.hasPrefix("running")
                ? "Приложение завершилось после запуска движка."
                : "Приложение завершилось (\(stage))."
            // Exact QEMU fatal line on the error screen:
            // the marker alone (attempt 3, tb8, RAM512)
            // cannot distinguish argv error_fatal from a
            // dead legacy.js, and the report button is one
            // tap the user may not make. One short line,
            // capped; full tail stays in the report.
            if stage.hasPrefix("qemu_init"),
               let tail = CrashDoctor.qemuStderrTail(),
               let fatal = tail.split(separator: "\n")
                   .map({ $0.trimmingCharacters(
                       in: .whitespaces) })
                   .last(where: { !$0.isEmpty }) {
                reason += " QEMU: " + String(fatal.prefix(180))
                Stability.journal(
                    "qemu stderr fatal: \(fatal)")
            }
            lastError = reason
            bootStatus = reason
            state = .error
            // 🩺 CrashDoctor: user sees the one minimal line
            // above; the detailed low-level analysis (ranked
            // hypotheses + fault-injection simulation) goes
            // to the journal and settings export.
            if stage.hasPrefix("running"), unprovenRunning,
               let full = UserDefaults.standard.string(
                   forKey: "lastLaunchStage") {
                CrashDoctor.recordCrash(stage: full)
            } else {
                CrashDoctor.recordCrash(stage: stage)
            }
            let doctor = CrashDoctor.report(
                stage: stage,
                journalTail: Stability.journalText())
            UserDefaults.standard.set(
                doctor, forKey: "lastCrashDoctorReport")
            Stability.journal("crashdoctor:\n\(doctor)")
            // 📨 Local AI prepares the report by itself and,
            // if the user opted in with his own endpoint,
            // sends it automatically (ShopiAutoReport).
            ShopiErrorReport.prepare()
            UserDefaults.standard.removeObject(forKey: "vmLaunchStage")
            // No console copy: the same text in the green
            // terminal below duplicated the overlay (screenshot).
        }
        engine.onExit = { [weak self] in
            UserDefaults.standard.set(false, forKey: "vmWasRunning")
            UserDefaults.standard.removeObject(forKey: "vmLaunchStage")
            Stability.journal("guest exited cleanly")
            Task { @MainActor in
                let wasReboot = self?.rebootPending == true
                // qemu_init failure reports onError *and* then
                // exits: do not overwrite .error with .stopped or
                // run auto-snapshot/ghost offers for a VM that
                // never booted.
                self?.configAtLaunch = nil
                self?.waitingFirstFrame = false
                self?.firstFrameTimedOut = false
                self?.firstFrameDeadline = nil
                if self?.engineFailed == true {
                    self?.rebootPending = false
                    self?.shuttingDown = false
                    self?.clearFirstSetupLifecycle()
                    self?.state = .error
                    return
                }
                self?.clearFirstSetupLifecycle()
                self?.vncWatchdog?.invalidate()
                self?.resetThermalLadder()
                self?.shuttingDown = false
                self?.clearPauseOwners()
                if wasReboot {
                    self?.rebootPending = false
                    self?.append("\n[Гость перезагрузился и вышел. Движок один на процесс — перезапусти приложение, Linux поднимется заново.]\n")
                } else {
                    self?.append("\n[Alpine выключилась.]\n")
                }
                self?.vnc.disconnect()
                self?.usage.sessionStopped()
                self?.state = .stopped
                if let self, self.config.autoSnapshotMode == .onStop
                    || self.config.autoSnapshotMode == .onStartAndStop {
                    Task {
                        let ok = await self.makeSnapshot(
                            named: "Авто после выключения",
                            autoBackup: true)
                        if !ok {
                            self.bootStatus = "Авто-бэкап не сделан."
                        }
                    }
                }
                if self?.ghostBackupReady == true {
                    if wasReboot {
                        // Reboot = keep the changes. Discard
                        // now: merely suppressing the offer
                        // would let the persisted armed state
                        // resurrect it on next launch.
                        self?.ghostDiscardLocked()
                    } else {
                        self?.ghostRollbackPending = true
                    }
                }
            }
        }
        engine.onError = { [weak self] message in
            Stability.journal("engine error: \(message)")
            Task { @MainActor in
                guard let self else { return }
                self.configAtLaunch = nil
                self.engineFailed = true
                // Before vnc.disconnect(): Instant Replay
                // auto-clip must start its export while the
                // rolling buffer still holds the crash.
                NotificationCenter.default.post(
                    name: InstantReplay.guestCrashNotification,
                    object: nil)
                self.vncWatchdog?.invalidate()
                self.resetThermalLadder()
                self.shuttingDown = false
                self.clearFirstSetupLifecycle()
                self.clearPauseOwners()
                self.vnc.disconnect()
                self.usage.sessionStopped()
                self.append("\n[Ошибка: \(message)]\n")
                self.lastError = message
                self.bootStatus = message
                self.state = .error
            }
        }
        // COMBO #14: react to heat the moment iOS reports it,
        // not only when something else recomputes the governor.
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.applyGovernor()
                self?.applyThermalLadder()
            }
        }
        recoverGhostBackup()
        startJITMonitor()
    }

    /// LocalDevVPN on/off must never crash the app: it only
    /// flips JIT off/on. Poll debugger + tunnel every 2 s in
    /// every state (cheap: one sysctl + getifaddrs). While the
    /// guest runs, losing the tunnel pauses it via QMP before
    /// a fresh TCG translation can brk into the dead debugger;
    /// restoring LocalDevVPN + StikDebug resumes it in place.
    /// While stopped/waiting, only the published status flips,
    /// so JIT can be enabled at any moment with no restart and
    /// no re-download (the waiting poll then auto-continues).
    private func startJITMonitor() {
        refreshJITLive()
        jitMonitorTimer?.invalidate()
        jitMonitorTimer = Timer.scheduledTimer(
            withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.jitMonitorTick += 1
                // 0.5 s only while a JIT guest can die on brk;
                // otherwise the old 2 s cadence.
                if (self.state == .running
                    && self.engineMode == .jit)
                    || self.jitMonitorTick % 4 == 0 {
                    self.refreshJITLive()
                    self.reconcileGuestRunState()
                }
            }
        }
        // Tolerance lets the system coalesce wakeups with
        // other timers instead of waking the CPU exactly on
        // every deadline; 2 s JIT detection tolerates +0.5 s.
        jitMonitorTimer?.tolerance = 0.1
    }

    /// Resume gate for a paused JIT guest: same freshness
    /// rule as launch (LaunchDecider wait-tunnel-fresh).
    /// isReadyNow alone is live-at-an-instant: a tunnel
    /// swapped in background and risen <2.5 s ago passes
    /// it, and resuming sends the first TCG translation's
    /// brk into a debugserver that may not answer yet —
    /// the launch crash class, through the resume door.
    /// TCI and pre-TXM entitlement JIT need no tunnel.
    private var jitResumeGateOpen: Bool {
        guard engineMode == .jit else { return true }
        if #available(iOS 26.0, *),
           JITManager.engineKind != "extract" {
            let snap = TunnelMonitor.snapshot()
            return snap.attached && snap.stable
        }
        return JITManager.isReadyNow
    }

    /// Desired-vs-actual run state, reconciled on every
    /// watchdog/monitor tick: a guest paused with no owner
    /// left (lost cont, stale QMP stop, auto-pause whose
    /// foreground return was missed) must not hang the boot
    /// forever at stage 4/7. Manual pause is the user's and
    /// stays; tunnel pause stays only while the JIT gate is
    /// really shut, with an honest status line; every other
    /// owner is cleared and cont re-asserted until QMP
    /// confirms running (Engine reconcile retries cont).
    func reconcileGuestRunState() {
        guard state == .running, !shuttingDown else { return }
        if manualPaused {
            bootStatus = "Linux на паузе — нажми «Продолжить»."
            return
        }
        if jitPausedForTunnel, !jitResumeGateOpen {
            bootStatus = "JIT-туннель не стабилен — гость на паузе, продолжу сам. Проверь legacy.js и LocalDevVPN."
            return
        }
        if memoryPaused {
            // Jetsam guard is real: never auto-resume into
            // critical pressure. Honest status + manual
            // «Продолжить» (resume() clears the owner) is
            // the bounded outcome, not a silent hang.
            bootStatus = "Мало памяти — гость на паузе. Закрой приложения и нажми «Продолжить»."
            return
        }
        let hadOwner = autoPaused || jitPausedForTunnel
        let actuallyPaused = engine.knownGuestPaused == true
        guard hadOwner || actuallyPaused else { return }
        autoPaused = false
        jitPausedForTunnel = false
        Stability.journal(
            "reconcile guest run state: clearing stale pause owners, cont re-asserted")
        engine.resume()
        inflateBalloon()
        bootStatus = "Гость был на паузе — продолжаю запуск."
        retryPendingFirstSetup()
        reassertDesiredResolution()
    }

    private func refreshJITLive() {
        // One TunnelMonitor snapshot: attached and tunnel
        // from the same instant, one interface walk.
        let snap = TunnelMonitor.snapshot()
        let attached = snap.attached
        let tunnel = snap.tunnel
        // Only 10.7.* counts: a foreign VPN (other-utun)
        // must flip JIT off / pause a JIT guest, not pass.
        let live = JITManager.hasJITEngine
            && attached && snap.live
        if jitAttachedNow != attached { jitAttachedNow = attached }
        if tunnelLive != tunnel { tunnelLive = tunnel }
        // Re-check while paused for tunnel: live may return
        // before the tunnel is stable enough to resume.
        guard jitLive != live || (live && jitPausedForTunnel)
        else { return }
        let wasLive = jitLive
        jitLive = live
        Stability.journal("jit live \(wasLive) -> \(live) tunnel=\(tunnel)")
        guard state == .running, engineMode == .jit else { return }
        if wasLive, !live, !jitPausedForTunnel {
            if shuttingDown {
                // Tunnel died mid-poweroff: pausing would
                // strand the shutdown until the 15 s timer,
                // resuming/poweroff would brk into the dead
                // debugger. Quit now — the same unclean exit
                // the timer would force, without the hang.
                append("\n[JIT-туннель умер при выключении — принудительная остановка.]\n")
                engine.forceStop()
                return
            }
            // Tunnel/debugger died mid-run: pause the guest
            // instead of letting QEMU die on the next legacy
            // brk. The app stays open, JIT shows as off.
            jitPausedForTunnel = true
            engine.pause()
            bootStatus = "JIT выключен, гость на паузе."
            append("\n[JIT выключен, пауза.]\n")
        } else if live, jitPausedForTunnel, snap.stable {
            // Resume only on a stable tunnel (>=2.5 s): a
            // fresh half-alive tunnel + first TCG translation
            // is the same brk crash class as at launch.
            jitPausedForTunnel = false
            if !autoPaused, !manualPaused, !memoryPaused {
                engine.resume()
                inflateBalloon()
                bootStatus = "JIT снова включён — гость продолжил работу."
                append("\n[JIT включён.]\n")
            }
            retryPendingFirstSetup()
            reassertDesiredResolution()
        }
    }

    func refreshImageState() async {
        activeImagePackID = await store.activePackID
        installedImageBytes = await store.installedPacks()
    }

    /// Store: download a pack (resumable, mirror fallback, SHA-256
    /// manifest) and make it active. Disk/snapshots are untouched —
    /// the guest overlay survives a kernel pack switch.
    func installImagePack(_ pack: ImagePack) async {
        guard state == .stopped || state == .error, !imageBusy,
              !startInProgress else {
            imageStatus = "Сначала выключи Alpine"
            return
        }
        imageBusy = true
        downloadProgress = 0
        imageStatus = "Скачиваю \(pack.title)…"
        do {
            let fromNetwork = try await store.downloadPack(pack) { [weak self] p in
                guard let self,
                      self.progressGate.worthSending(p) else { return }
                Task { @MainActor in self.downloadProgress = p }
            }
            await store.setActivePack(pack.id)
            // Embedded seed = no VPN was toggled, so no 15 s
            // post-download pause on the next start.
            if fromNetwork {
                UserDefaults.standard.set(true, forKey: "imageJustDownloaded")
            }
            imageStatus = "\(pack.title) установлен и выбран, SHA-256 записан"
            append("[Образ: \(pack.title) готов]\n")
        } catch {
            imageStatus = "Ошибка: \(error.localizedDescription)"
        }
        imageBusy = false
        await refreshImageState()
    }

    @discardableResult
    func activateImagePack(_ pack: ImagePack) async -> Bool {
        guard !imageBusy, !startInProgress else {
            imageStatus = "Дождись окончания загрузки образа"
            return false
        }
        guard state == .stopped || state == .error else {
            imageStatus = "Сначала выключи Alpine"
            return false
        }
        await store.setActivePack(pack.id)
        imageStatus = "Выбран образ \(pack.title)"
        await refreshImageState()
        return activeImagePackID == pack.id
    }

    @discardableResult
    func deleteImagePack(_ pack: ImagePack) async -> Bool {
        guard !imageBusy, !startInProgress else {
            imageStatus = "Дождись окончания загрузки образа"
            return false
        }
        if pack.id == activeImagePackID {
            imageStatus = "Активный образ не удалить."
            return false
        }
        do {
            try await store.deletePack(pack.id)
        } catch {
            imageStatus = "Не удалось удалить образ."
            return false
        }
        await refreshImageState()
        return installedImageBytes[pack.id] == nil
    }

    func verifyActiveImage() async {
        guard !imageBusy, !startInProgress else { return }
        imageBusy = true
        defer { imageBusy = false }
        do {
            let ok = try await store.verifyActivePack()
            imageStatus = ok
                ? "SHA-256 активного образа совпал с манифестом"
                : "Манифеста не было — записал SHA-256 текущих файлов"
        } catch {
            imageStatus = "Проверка не прошла: \(error.localizedDescription)"
        }
    }

    func start() async {
        // Re-entrancy: state stays .stopped across the awaits
        // below (image check, auto-snapshot, ghost backup), so
        // a second tap / App Intent could interleave a second
        // start. imageBusy: never download the same pack twice
        // into the same files from install + start.
        guard state == .stopped || state == .error
              || state == .waitingJIT,
              !startInProgress, !imageBusy,
              // A snapshot/restore clone of the disk is still
              // running on diskQueue: booting QEMU on the same
              // file mid-copy corrupts the copy (or the disk).
              !diskBusy else {
            forceTCINextLaunch = false
            forceJITNextLaunch = false
            return
        }
        if engine.hasRun {
            // One qemu_init per process: honest refusal now,
            // not after image/snapshot/preflight work.
            lastError = "Движок уже отработал в этом процессе. Перезапусти приложение — Linux и данные на месте."
            bootStatus = lastError
            append("[\(lastError)]\n")
            state = .error
            return
        }
        // An unresolved ghost offer owns the backup file:
        // starting anyway would let makeGhostBackup clone
        // over it (previous session becomes un-rollbackable
        // with no word) or, ghost off, run a session whose
        // disk a later rollback would revert two sessions
        // deep. The alert is already up; App Intent starts
        // get the same refusal.
        guard !ghostRollbackPending else {
            bootStatus = "Сначала реши по ghost-откату."
            append("[\(bootStatus)]\n")
            forceTCINextLaunch = false
            forceJITNextLaunch = false
            return
        }
        desktopFrameProvenThisLaunch = false
        userRevealedConsole = false
        desktopReadyTail = ""
        let continuingAfterJITWait = state == .waitingJIT
        if continuingAfterJITWait, breakerPaused {
            // Continue tap after a breaker pause is the
            // explicit JIT retry; Без JIT sets forceTCI.
            if !forceTCINextLaunch { forceJITNextLaunch = true }
            breakerPaused = false
        }
        jitWaitTimer?.invalidate()
        jitWaitTimer = nil
        startInProgress = true
        defer { startInProgress = false }
        engineFailed = false
        config.sanitize()
        if !continuingAfterJITWait {
            resetBootProgress()
            downloadProgress = 0
        }
        lastError = ""
        bootStartedAt = Date()
        // No JIT gate before download: LocalDevVPN (needed for
        // StikDebug) breaks image downloads for some users, so
        // the image must be downloadable with a normal VPN/no
        // VPN first. The gate sits right before qemu_init
        // below, rechecked at that moment (a debugger that
        // detached during a long download must not crash us).
        bootStatus = "Проверка образа Alpine…"
        // Verify the trio against its manifest on EVERY
        // start, not only after 3 qemu_init crashes: a
        // mixed/corrupt trio (kill mid-seed, bit rot, a
        // file replaced in the Files app) has plausible
        // sizes, passed the size-only isReady, and died
        // inside the guest as a fake QEMU crash — burning
        // the crash ladder and shrinking RAM for a file
        // problem. SHA-256 of ~35 MB is a fraction of a
        // second next to a minute of boot. Mismatch
        // invalidates the pack and the branch below
        // reseeds from the embedded trio (no network)
        // or re-downloads, before qemu_init is spent.
        await store.sweepSeedTemps()
        await sweepDiskTemps()
        if await store.isImageReady {
            do {
                _ = try await store.verifyActivePack()
            } catch {
                append("[Образ не прошёл SHA-256 — восстановлю заново.]\n")
                Stability.journalNow("image sha mismatch before boot; invalidating pack")
                await store.invalidateActivePackFiles()
            }
        }
        if await !store.isImageReady {
            state = .downloading
            bootStatus = "Подготовка образа Alpine (встроен в приложение)…"
            append("Готовлю \(await store.activePack.title) (aarch64): встроенный образ, сеть не нужна…\n")
            do {
                let fromNetwork = try await store.downloadImages { [weak self] p in
                    // Gate before the main hop (see ProgressGate).
                    guard let self,
                          self.progressGate.worthSending(p)
                    else { return }
                    Task { @MainActor in self.downloadProgress = p }
                }
                // Seeded from the embedded trio: no network, no
                // VPN toggle, no post-download pause.
                if fromNetwork {
                    UserDefaults.standard.set(true, forKey: "imageJustDownloaded")
                } else {
                    append("[Образ Alpine встроен в приложение — сеть и переключение VPN не нужны.]\n")
                }
            } catch {
                lastError = "Ошибка загрузки: \(error.localizedDescription)."
                bootStatus = lastError
                append("Ошибка загрузки: \(error.localizedDescription)\n")
                state = .error
                forceTCINextLaunch = false
                forceJITNextLaunch = false
                return
            }
        }
        markBootMilestone("image", "Образ Alpine готов")
        // JIT gate right before engine start: source QEMU on
        // iOS 26/27 fatals in tcg_region_init without a debugger
        // attached NOW (legacy.js brk protocol). Instruction,
        // not a crash; image stays downloaded for the retry.
        // After a download ALWAYS pause, even if P_TRACED is
        // set: downloading usually means LocalDevVPN was off /
        // another VPN (Germany) was on, which kills the
        // StikDebug tunnel while P_TRACED stays true — the
        // gate then waved a dead tunnel into a qemu_init
        // crash with no pause. Only the user's Continue tap,
        // after restoring LocalDevVPN, may proceed then.
        let justDownloaded = UserDefaults.standard
            .bool(forKey: "imageJustDownloaded")
        jitAttachedNow = JITManager.isDebuggerAttachedNow
        // 🧭 One decider, one tunnel snapshot (Grok
        // combination guide): VMController only executes
        // the verdict. Initial verdict handles the
        // post-download pause / JIT-only wait; the final
        // verdict after snapshot/ghost delays re-decides
        // from a FRESH snapshot, because JIT can die during
        // those awaits and a stale ready flag must never
        // send a dead tunnel into qemu_init.
        let initial = LaunchDecider.decide(
            LaunchDecider.liveInputs(
                // Until an XFCE desktop is proven, install
                // in TCI: with LocalDevVPN the JIT path
                // hung at 4/7, a foreign VPN only "fixed"
                // launch by killing JIT readiness into TCI
                // (Gasan 2026-12-14). Explicit JIT retry
                // still wins.
                forceTCI: config.allowNoJITLaunch
                    || forceTCINextLaunch
                    || (!forceJITNextLaunch
                        && !UserDefaults.standard.bool(
                            forKey: "xfceDesktopProven")),
                forceJIT: forceJITNextLaunch,
                breakerTripped: false,
                justDownloaded: justDownloaded,
                continuingAfterWait: continuingAfterJITWait,
                availableMB: Int(os_proc_available_memory()
                                 / 1024 / 1024)))
        Stability.journal(initial.journalLine)
        if case .wait(let reason, let manualOnly,
                      let countdown) = initial.decision {
            lastError = ""
            jitWaitManualOnly = manualOnly
            jitWaitCountdown = countdown
            bootStatus = reason
            if countdown > 0 {
                append("Пауза \(countdown) с: \(reason) (\(JITManager.diagnosticText)).\n")
                Stability.journalNow("post-download pause \(JITManager.diagnosticText)")
            } else {
                append("[Без JIT] \(JITManager.noJITExplanation)\n")
            }
            state = .waitingJIT
            startJITWaitPoll()
            return
        }
        if case .error(let message) = initial.decision {
            lastError = message
            bootStatus = message
            append("[\(message)]\n")
            state = .error
            forceTCINextLaunch = false
            forceJITNextLaunch = false
            return
        }
        UserDefaults.standard.removeObject(forKey: "imageJustDownloaded")
        jitWaitManualOnly = false
        jitWaitCountdown = 0
        // Pre-start protection the user explicitly enabled
        // must exist before the guest boots: a failed
        // auto-snapshot/ghost clone used to be journal-only
        // and start() booted unprotected while the settings
        // implied a backup. restoreSnapshot already aborts
        // the same way when its safety backup fails.
        if config.autoSnapshotMode == .onStart
            || config.autoSnapshotMode == .onStartAndStop,
           FileManager.default.fileExists(atPath: await store.diskPath.path) {
            let ok = await makeSnapshot(
                named: "Авто перед запуском", autoBackup: true)
            guard ok else {
                lastError = "Авто-бэкап не сделан. Запуск отменён."
                bootStatus = lastError
                append("[\(lastError)]\n")
                state = .stopped
                forceTCINextLaunch = false
                forceJITNextLaunch = false
                return
            }
        }
        if config.ghostMode {
            let outcome = await makeGhostBackup()
            if outcome == .failed {
                lastError = "Ghost-копия не сделана. Запуск отменён."
                bootStatus = lastError
                append("[\(lastError)]\n")
                state = .stopped
                forceTCINextLaunch = false
                forceJITNextLaunch = false
                return
            }
        }
        // Engine choice LAST, after every await above,
        // from a fresh TunnelMonitor snapshot via the same
        // decider (breaker included). readyStable is the
        // executor step for a .jit verdict: instability
        // re-decides with jitReady=false -> clean TCI.
        let breakerReason = CrashDoctor.jitCircuitBreakerReason()
        let verdict = LaunchDecider.decide(
            LaunchDecider.liveInputs(
                // Until an XFCE desktop is proven, install
                // in TCI: with LocalDevVPN the JIT path
                // hung at 4/7, a foreign VPN only "fixed"
                // launch by killing JIT readiness into TCI
                // (Gasan 2026-12-14). Explicit JIT retry
                // still wins.
                forceTCI: config.allowNoJITLaunch
                    || forceTCINextLaunch
                    || (!forceJITNextLaunch
                        && !UserDefaults.standard.bool(
                            forKey: "xfceDesktopProven")),
                forceJIT: forceJITNextLaunch,
                breakerTripped: breakerReason != nil,
                justDownloaded: false,
                continuingAfterWait: true,
                availableMB: Int(os_proc_available_memory()
                                 / 1024 / 1024)))
        Stability.journal(verdict.journalLine)
        if let warning = verdict.warning {
            append("[\(warning)]\n")
        }
        var mode: EngineMode
        switch verdict.decision {
        case .wait(let reason, let manualOnly, _):
            // Breaker pause: no auto-TCI in the same flow,
            // user picks Продолжить (JIT) or Без JIT (TCI).
            // A JIT-only wait (JIT died during snapshot, no
            // TCI in bundle) keeps auto-continue on return.
            breakerPaused = breakerReason != nil
            jitWaitManualOnly = manualOnly
            jitWaitCountdown = 0
            bootStatus = reason
            if let breakerReason {
                append("[\(breakerReason)]\n")
                append("[Пауза. Продолжить — ещё раз с JIT, Без JIT — медленный TCI.]\n")
                Stability.journalNow("jit circuit breaker -> pause (no auto TCI)")
            } else {
                append("[Без JIT] \(JITManager.noJITExplanation)\n")
            }
            state = .waitingJIT
            startJITWaitPoll()
            return
        case .error(let message):
            lastError = message
            bootStatus = message
            append("[\(message)]\n")
            state = .error
            forceTCINextLaunch = false
            forceJITNextLaunch = false
            return
        case .tci:
            mode = .tci
        case .jit:
            bootStatus = "Проверка стабильности JIT…"
            if await JITManager.readyStable() {
                mode = .jit
            } else if JITManager.canRunWithoutJIT {
                append("[JIT нестабилен (туннель/отладчик мигают) — запуск без JIT, чтобы не вылетало.]\n")
                Stability.journalNow("jit unstable -> TCI")
                mode = .tci
            } else {
                // JIT-only build: unstable JIT must wait,
                // not downgrade into a missing TCI twin.
                jitWaitManualOnly = false
                jitWaitCountdown = 0
                bootStatus = "JIT нестабилен. Нужен стабильный туннель."
                append("[JIT нестабилен, TCI в сборке нет — жду стабильный LocalDevVPN.]\n")
                Stability.journalNow("jit unstable, no TCI -> wait")
                state = .waitingJIT
                startJITWaitPoll()
                return
            }
        }
        forceTCINextLaunch = false
        forceJITNextLaunch = false
        engineMode = mode
        state = .booting
        bootStatus = mode == .jit
            ? "Запуск движка QEMU с JIT…"
            : "Запуск без JIT…"
        append(mode == .jit
            ? "Загрузка Alpine Linux с JIT…\n"
            : "Alpine без JIT.\n")
        // Embedded offline XFCE (1.5.91): seed a blank data
        // disk from the baked-in desktop image so first
        // launch boots straight to XFCE with zero downloads;
        // an existing disk is never overwritten and repairs
        // from the read-only /dev/vdc copy instead.
        embeddedDesktopSeeded =
            await store.seedEmbeddedXfceDiskIfBlank()
        let paths = Engine.Paths(
            kernel: await store.kernelPath,
            initrd: await store.initrdPath,
            modloop: await store.modloopPath,
            disk: await store.diskPath,
            sharedFolder: await store.sharedFolder,
            serialSocket: await store.serialSocket,
            qmpSocket: await store.qmpSocket,
            audioFIFO: await store.audioFIFO,
            alpineChannel: await store.activePack.channel,
            xfceDisk: await store.embeddedXfceDisk)
        // 🧩 One resource pipeline (ResourcePlanner):
        // governor -> AutoPilot -> safe -> TCI -> ladder
        // -> fitMemory, order is the safety contract.
        // From here the launch is frozen: later profile
        // edits are pending-next-launch, not live.
        configAtLaunch = config
        let planned = ResourcePlanner.launchPlan(
            config: config, mode: mode)
        for note in planned.notes { append(note + "\n") }
        let plan = (config: planned.config, reason: "")
        // Preflight the *planned* config: checking the full
        // profile would block exactly the shrunken safe/thermal
        // launch that fits in the available memory.
        if let problem = Stability.preflight(config: plan.config,
                                             disk: paths.disk) {
            append("[Проверка перед стартом: \(problem)]\n")
            Stability.journal("preflight blocked: \(problem)")
            lastError = problem
            bootStatus = problem
            state = .error
            return
        }
        // Marker BEFORE synchronous Engine.start work (dlopen,
        // disk, audio): a crash there must be recoverable too.
        UserDefaults.standard.set(
            "pre_qemu_init engine=\(JITManager.engineKind) mode=\(mode.rawValue) attempt=\(JITManager.qemuInitCrashCount + 1)",
            forKey: "vmLaunchStage")
        UserDefaults.standard.set(mode.rawValue,
                                  forKey: "lastLaunchMode")
        UserDefaults.standard.set(false, forKey: "lastLaunchProven")
        UserDefaults.standard.set(true, forKey: "vmWasRunning")
        UserDefaults.standard.synchronize()
        do {
            let launched = try engine.start(
                config: plan.config, paths: paths, mode: mode)
            launchedConfig = launched.config
            if launched.mode != mode {
                engineMode = launched.mode
                append("[Движок сам ушёл в \(launched.mode.label): JIT не живой на входе.]\n")
            }
            shuttingDown = false
            // Wide attempt granted by the planner (2x kernel
            // without login) is now really running: reset
            // the counter so the next launches return to
            // minimal-first instead of wide forever.
            if !UserDefaults.standard.bool(
                    forKey: "everProvenBoot"),
               planned.ladderLevel < 3,
               UserDefaults.standard.integer(
                    forKey: "kernelNoLoginCount") >= 2 {
                UserDefaults.standard.set(
                    0, forKey: "kernelNoLoginCount")
                Stability.journal(
                    "wide attempt started: kernelNoLogin reset")
            }
            markBootMilestone("engine", "Движок QEMU запущен")
            Stability.journal("guest started mode=\(engineMode.rawValue) profile=\(config.profile.rawValue) gpu=\(plan.config.graphicsMode.rawValue) safe=\(config.safeMode)")
            state = .running
            bootStatus = "Движок запущен, жду первый кадр экрана (VNC)…"
            if launched.config.enableGraphics {
                let ladder = Stability.crashLadderLevel(
                    crashCount: JITManager.qemuInitCrashCount)
                firstFrameBudgetSeconds = Self.firstFrameBudget(
                    mode: engineMode, ladder: ladder,
                    ramMB: launched.config.memoryMB)
                firstFrameDeadline = Date().addingTimeInterval(
                    TimeInterval(firstFrameBudgetSeconds))
                waitingFirstFrame = true
                firstFrameTimedOut = false
                lastSerialAt = nil
                Stability.journal(
                    "first-frame wait budget="
                    + "\(firstFrameBudgetSeconds)s "
                    + "mode=\(engineMode.rawValue) "
                    + "ladder=\(ladder) "
                    + "ramMB=\(launched.config.memoryMB) "
                    + "cores=\(launched.config.effectiveCores)")
            }
            startVNCWatchdog()
            usage.sessionStarted()
            if plan.config.enableGraphics {
                applyGovernor()
                lastVNCConnectAt = Date()
                vnc.connect(port: engine.selectedVNCPort
                            ?? config.vncPort)
            }
            // Starting already hot: ladder applies from boot,
            // not from the first thermal notification.
            applyThermalLadder()
            startIdleSaver()
            startDynamicResolution(plan: launched.config)
            if plan.config.enableNetwork, plan.config.sshForwarding {
                let ssh = engine.selectedSSHPort ?? config.sshPort
                append("SSH: ssh gasan@localhost -p \(ssh) (после первой установки)\n")
                if config.enableSharedFolder {
                    append("Файлы в гость: scp -P \(ssh) файл gasan@localhost:~/Inbox/\n")
                }
            }
        } catch {
            UserDefaults.standard.set(false, forKey: "vmWasRunning")
            UserDefaults.standard.removeObject(forKey: "vmLaunchStage")
            UserDefaults.standard.synchronize()
            lastError = "Ошибка запуска: \(error.localizedDescription)"
            bootStatus = lastError
            Stability.journalNow("launch clean error mode=\(mode.rawValue): \(error.localizedDescription)")
            append("Ошибка запуска: \(error.localizedDescription)\n")
            state = .error
        }
    }

    /// While waiting for JIT, poll the debugger gate every
    /// 1 s (15 s post-download countdown) and continue the
    /// same launch automatically once
    /// StikDebug attaches — JIT can be enabled at any moment
    /// after the download, no restart, no re-download. The
    /// Continue button does the same check immediately.
    private func startJITWaitPoll() {
        jitWaitTimer?.invalidate()
        jitWaitTimer = Timer.scheduledTimer(
            withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .waitingJIT else {
                    self?.jitWaitTimer?.invalidate()
                    self?.jitWaitTimer = nil
                    return
                }
                let attached = JITManager.isDebuggerAttachedNow
                if self.jitAttachedNow != attached {
                    self.jitAttachedNow = attached
                }
                if self.jitWaitCountdown > 0 {
                    self.jitWaitCountdown -= 1
                    if self.jitWaitCountdown > 0 { return }
                    // Pause over: start() itself picks JIT if
                    // debugger+tunnel are live now, TCI if not.
                    // No dead-tunnel qemu_init, no infinite wait.
                    self.append(JITManager.isReadyNow
                        ? "Пауза окончена, JIT живой — запускаю с JIT.\n"
                        : "Запуск без JIT.\n")
                    await self.start()
                    return
                }
                if self.breakerPaused {
                    return // explicit user choice only
                }
                if JITManager.isReadyNow {
                    self.append("JIT подключён — продолжаю запуск с JIT.\n")
                    await self.start()
                }
            }
        }
    }

    /// «Подождать ещё» past the first-frame budget: extend
    /// the wait by the same adaptive budget and reconnect
    /// VNC now if the link is down. The guest is never
    /// stopped by the wait itself.
    func waitMoreForFirstFrame() {
        guard state == .running, waitingFirstFrame else { return }
        firstFrameTimedOut = false
        firstFrameDeadline = Date().addingTimeInterval(
            TimeInterval(firstFrameBudgetSeconds))
        bootStatus = "Жду первый кадр экрана ещё…"
        Stability.journal(
            "first-frame wait extended by user +"
            + "\(firstFrameBudgetSeconds)s")
        if !vnc.connected, !vnc.isAttemptInFlight {
            lastVNCConnectAt = Date()
            vnc.connect(port: engine.selectedVNCPort
                        ?? config.vncPort)
        }
    }

    /// VNC watchdog + first-frame wait. Reconnects are
    /// spaced (15 s JIT / 30 s TCI-ladder): the old 5 s
    /// churn disconnected the previous attempt while
    /// VNCClient was still retrying the TCP connect itself
    /// (100 x 0.2 s), so a slow TCI guest could be starved
    /// of a completed handshake by its own watchdog.
    /// While the first frame is pending there is no attempt
    /// cap and no kill: past the adaptive budget the screen
    /// offers «Подождать ещё» (waitMoreForFirstFrame).
    private func startVNCWatchdog() {
        vncWatchdog?.invalidate()
        vncReconnects = 0
        frameStallStage = 0
        lastFrameStallActionAt = .distantPast
        vncWatchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.state == .running,
                      self.launchedConfig?.enableGraphics
                        ?? self.config.enableGraphics
                else { return }
                // Paused guest = boot cannot progress: heal
                // stale pause owners before any frame logic.
                self.reconcileGuestRunState()
                let now = Date()
                let elapsed = Int(now.timeIntervalSince(
                    self.bootStartedAt ?? now))
                let serialAge = self.lastSerialAt.map {
                    Int(now.timeIntervalSince($0)) } ?? -1
                if self.waitingFirstFrame {
                    if let deadline = self.firstFrameDeadline,
                       now >= deadline,
                       !self.firstFrameTimedOut {
                        self.firstFrameTimedOut = true
                        self.bootStatus = "Кадр так и не пришёл. "
                            + "Linux не остановлен — можно "
                            + "подождать ещё."
                        Stability.journalNow(
                            "first frame timeout after "
                            + "\(elapsed)s budget="
                            + "\(self.firstFrameBudgetSeconds)s "
                            + "vncConnected=\(self.vnc.connected) "
                            + "serialAge=\(serialAge) "
                            + "stage=\(self.bootStageText) "
                            + "guest NOT stopped")
                    } else if !self.firstFrameTimedOut {
                        let serialNote = serialAge < 0
                            ? "консоль пока молчит"
                            : serialAge <= 30
                            ? "Linux грузится"
                            : "консоль молчит \(serialAge) с"
                        let phase = self.vnc.attemptSummary
                        // Persist for the Shopi report: a
                        // stuck-at-42% hang is a VNC step,
                        // not a crash marker.
                        if !phase.isEmpty {
                            UserDefaults.standard.set(
                                phase, forKey: "lastVNCPhase")
                        }
                        self.bootStatus = "Жду первый кадр "
                            + "экрана… \(elapsed) с · "
                            + serialNote
                            + (phase.isEmpty
                               ? "" : " · \(phase)")
                    }
                    if now.timeIntervalSince(
                        self.lastVNCWaitLogAt) >= 30 {
                        self.lastVNCWaitLogAt = now
                        Stability.journal(
                            "vnc wait elapsed=\(elapsed)s "
                            + "connected=\(self.vnc.connected) "
                            + "serialAge=\(serialAge) "
                            + "attempts=\(self.vncReconnects) "
                            + "stage=\(self.bootStageText)")
                    }
                }
                let spacing: TimeInterval =
                    self.firstFrameBudgetSeconds > 180 ? 30 : 15
                // Connected but frozen: handshake done, no
                // FramebufferUpdate for a full spacing
                // interval while the first frame is still
                // pending. Ladder, one rung per interval:
                // non-incremental refresh (lost dirty bits),
                // then a forced reconnect (stuck job_update
                // refuses even forced updates; a fresh link
                // requests the whole screen). Only while
                // waiting for the first frame — a static
                // desktop legitimately sends nothing.
                // awaitingXFCEFrame too: login arrives over
                // serial BEFORE X/XFCE and the virtio-gpu
                // SET_SCANOUT surface switch, so disarming
                // on login left exactly the desktop frame
                // unguarded — console frame + login proven,
                // XFCE scanout freezes QEMU VNC, watchdog
                // sees connected=true and stays silent
                // forever. The ladder lives until the XFCE
                // frame itself is confirmed.
                if (self.waitingFirstFrame
                    || self.awaitingXFCEFrame
                    || !self.bootMilestones.contains("login")),
                   self.vnc.connected,
                   let stall = self.vnc.frameStallSeconds,
                   stall >= spacing,
                   now.timeIntervalSince(
                       self.lastFrameStallActionAt) >= spacing {
                    self.lastFrameStallActionAt = now
                    if self.frameStallStage == 0 {
                        self.frameStallStage = 1
                        Stability.journal(
                            "vnc connected but no frame "
                            + "\(Int(stall))s: full refresh")
                        self.vnc.requestFullRefresh()
                    } else {
                        self.frameStallStage = 0
                        self.lastVNCConnectAt = now
                        self.vncReconnects += 1
                        Stability.journal(
                            "vnc connected but no frame "
                            + "\(Int(stall))s after refresh: "
                            + "forced reconnect "
                            + "\(self.vncReconnects)")
                        self.vnc.connect(
                            port: self.engine.selectedVNCPort
                                ?? self.config.vncPort)
                    }
                    return
                }
                guard !self.vnc.connected,
                      self.waitingFirstFrame
                        || self.awaitingXFCEFrame
                        || self.vncReconnects < 60 else { return }
                // Never tear down a live attempt: spaced
                // reconnects alone still restart a handshake
                // that needs >15/30 s on a busy TCI guest.
                if self.vnc.isAttemptInFlight { return }
                guard now.timeIntervalSince(
                    self.lastVNCConnectAt) >= spacing
                else { return }
                self.lastVNCConnectAt = now
                self.vncReconnects += 1
                Stability.journal(
                    "vnc reconnect attempt "
                    + "\(self.vncReconnects) "
                    + "elapsed=\(elapsed)s "
                    + "serialAge=\(serialAge) "
                    + "phase=\(self.vnc.attemptSummary)")
                self.vnc.connect(
                    port: self.engine.selectedVNCPort
                        ?? self.config.vncPort)
            }
        }
        // Reconnect timing tolerates coalesced wakeups.
        vncWatchdog?.tolerance = 1
    }

    /// Graceful shutdown: QMP system_powerdown, guest powers itself
    /// off, onExit flips the state. Do not mark stopped here — the
    /// guest is still running until it actually exits.
    /// Simulation (SIMULATION.md) proved the Alpine virt kernel has
    /// ACPI disabled, so the guest may never answer powerdown:
    /// fall back to QMP quit after 15 s instead of hanging forever.
    /// Honest stop outcome: the assistant used to claim
    /// «Выключаю Linux» even when this guard refused
    /// (confirmation tapped after the guest already
    /// exited, or a second stop during shutdown).
    enum StopOutcome {
        case started, alreadyShuttingDown, notRunning
    }

    @discardableResult
    func stop() -> StopOutcome {
        guard state == .running else { return .notRunning }
        guard !shuttingDown else {
            return .alreadyShuttingDown
        }
        shuttingDown = true
        if jitPausedForTunnel {
            // Cannot resume to power off: the first TCG
            // translation would brk into the dead debugger
            // and crash the app. Serial poweroff into a
            // paused guest is a dead letter too, so the old
            // path just waited 15 s for the same unclean
            // quit. Quit now, honestly labelled.
            append("\n[JIT-туннель мёртв, гость на паузе — принудительная остановка без poweroff.]\n")
            engine.forceStop()
            return .started
        }
        if manualPaused || autoPaused || memoryPaused {
            // poweroff/ACPI into a paused guest never runs:
            // stop from pause used to hang 15 s and end in
            // the unclean force-quit (snapshotAfterStop
            // then cloned an unclean disk). Wake first.
            clearPauseOwners()
            engine.resume()
        }
        append("\n[Выключение Alpine…]\n")
        if firstSetupRunning {
            // poweroff queues in the shell behind the
            // setup script (apk mid-transaction): the 15 s
            // fallback below will force-quit through it.
            // Say so instead of pretending graceful.
            append("[Идёт первая установка: выключение встанет в очередь за ней, через 15 с — принудительная остановка.]\n")
            Stability.journal(
                "stop during first setup: poweroff queued "
                + "behind setup script")
        }
        gracefulExit(reboot: false)
        return .started
    }

    /// Reboot through the same single door as stop():
    /// wake-from-pause, shell-ready serial line, grace
    /// window with retry, force fallback. Raw serial
    /// "reboot" (assistant/quick commands) used to bypass
    /// all of it: no shuttingDown (pause doors stayed
    /// open mid-reboot), no fallback if getty ate the
    /// line, UI stuck on running over a dead guest.
    func reboot() {
        guard state == .running, !shuttingDown else { return }
        shuttingDown = true
        rebootPending = true
        if jitPausedForTunnel {
            append("\n[JIT-туннель мёртв, гость на паузе — принудительная остановка вместо перезагрузки.]\n")
            rebootPending = false
            engine.forceStop()
            return
        }
        if manualPaused || autoPaused || memoryPaused {
            clearPauseOwners()
            engine.resume()
        }
        append("\n[Перезагрузка Alpine… после выхода гостя перезапусти приложение.]\n")
        gracefulExit(reboot: true)
    }

    /// Shared graceful-exit tail for stop()/reboot().
    /// Serial poweroff/reboot only once the login
    /// milestone proves a shell is listening: before
    /// that getty eats the word as a username and the
    /// old blind send degraded every early stop (slow
    /// TCI boot, user taps stop) to the unclean 15 s
    /// quit. Inside the grace window, retry every 2 s
    /// the moment login lands; a dead serial link is
    /// journaled by Engine and retried the same way.
    private func gracefulExit(reboot: Bool) {
        var delivered = reboot
            ? engine.rebootGuest(
                shellReady: bootMilestones.contains("login"))
            : engine.stop(
                shellReady: bootMilestones.contains("login"))
        if !delivered {
            append("[Гость ещё не дошёл до входа — жду оболочку, чтобы выключить чисто.]\n")
        }
        Task { @MainActor [weak self] in
            for _ in 0..<7 {
                try? await Task.sleep(
                    nanoseconds: 2_000_000_000)
                guard let self, self.state == .running
                else { return }
                if !delivered,
                   self.bootMilestones.contains("login") {
                    delivered = reboot
                        ? self.engine.rebootGuest(
                            shellReady: true)
                        : self.engine.stop(shellReady: true)
                    if delivered {
                        self.append("[Оболочка готова — команда выключения отправлена.]\n")
                    }
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, self.state == .running else { return }
            self.append("\n[Гость не ответил, принудительная остановка]\n")
            self.engine.forceStop()
        }
    }

    func forceStop() {
        guard state == .running else { return }
        // Escalation after a graceful stop stays allowed;
        // it also cancels a pending reboot's messaging.
        rebootPending = false
        shuttingDown = true
        append("\n[Принудительная остановка]\n")
        engine.forceStop()
    }

    /// .paused only when QMP already confirmed the guest
    /// stopped (STOP/status); a freshly queued stop is
    /// .pauseRequested — desired owners close the input
    /// gate at once for safety, but nobody may claim the
    /// guest IS paused until it confirms.
    enum PauseOutcome {
        case paused, pauseRequested, alreadyPaused
        case notRunning, shuttingDown
    }

    @discardableResult
    func pause() -> PauseOutcome {
        guard state == .running else { return .notRunning }
        guard !shuttingDown else { return .shuttingDown }
        // Already held manually: idempotent, but say so
        // instead of stacking a second «[Пауза]» journal
        // line and claiming a fresh pause. Held only by
        // tunnel/background/memory still adds the manual
        // owner, so the guest does not auto-resume
        // against an explicit pause request.
        if manualPaused {
            return engine.knownGuestPaused == true
                ? .alreadyPaused : .pauseRequested
        }
        manualPaused = true
        engine.pause()
        if engine.knownGuestPaused == true {
            append("\n[Пауза]\n")
            return .paused
        }
        append("\n[Пауза запрошена — жду подтверждение гостя (QMP STOP)]\n")
        return .pauseRequested
    }

    /// Inflate balloon back to the launched size. Pressure
    /// shrink used to latch: warning (no pause) had NO
    /// inflate path at all, and only manual resume inflated
    /// — tunnel/foreground resumes left the guest at 75%
    /// RAM for the session. Every resume door calls this;
    /// .normal pressure (below) covers the never-paused case.
    private func inflateBalloon() {
        if let mb = engine.launchedMemoryMB {
            engine.balloon(targetMB: mb)
        }
    }

    enum ResumeOutcome {
        case resumed, resumeRequested, wasNotPaused
        case heldByTunnel, notRunning, shuttingDown
    }

    @discardableResult
    func resume() -> ResumeOutcome {
        guard state == .running else { return .notRunning }
        guard !shuttingDown else { return .shuttingDown }
        let wasPaused = guestPaused
        manualPaused = false
        memoryPaused = false
        autoPaused = false
        // Fuzz-found (tests/user_harness.py): manual resume
        // after the tunnel died must not wake a JIT guest
        // into a dead debugger — QEMU dies on the next brk.
        // Keep the tunnel pause until JIT is live again;
        // refreshJITLive resumes it then.
        refreshJITLive()
        if !jitResumeGateOpen {
            // Dead OR fresh (<2.5 s) tunnel: keep the pause;
            // the JIT monitor resumes by itself once the
            // tunnel is stable, no second tap needed.
            jitPausedForTunnel = true
            append("\n[JIT-туннель не стабилен, пауза — продолжу сам.]\n")
            return .heldByTunnel
        }
        jitPausedForTunnel = false
        engine.resume()
        inflateBalloon()
        applyThermalLadder()
        retryPendingFirstSetup()
        reassertDesiredResolution()
        // Same honesty as pause: a queued cont is a
        // request until QMP says the guest runs again.
        if engine.knownGuestPaused == false {
            append("\n[Продолжаем]\n")
            return wasPaused ? .resumed : .wasNotPaused
        }
        append("\n[Продолжение запрошено — жду подтверждение гостя (QMP RESUME)]\n")
        return .resumeRequested
    }

    /// Honest restart outcome: QEMU runs once per process,
    /// so a running guest can only be stopped here — the
    /// relaunch needs an app restart. The old Bool version
    /// gated on engine.hasRun first, which is true for the
    /// whole runtime, so restart/snapshot-while-running
    /// always refused and the assistant promise was dead.
    enum RestartOutcome {
        case started
        case stoppedNeedsAppRestart
        case failed
    }

    @discardableResult
    func restartVM() async -> RestartOutcome {
        if state == .running {
            guard await stopAndWait() else { return .failed }
            append("[Linux остановлен. QEMU один раз на процесс: перезапусти приложение и запусти снова — данные на месте.]\n")
            return .stoppedNeedsAppRestart
        }
        guard state == .stopped || state == .error
                || state == .waitingJIT else { return .failed }
        if engine.hasRun {
            lastError = "Движок уже отработал в этом процессе. Перезапусти приложение — Linux и данные на месте."
            append("[\(lastError)]\n")
            return .failed
        }
        await start()
        return state == .running || state == .booting
            || state == .downloading || state == .waitingJIT
            ? .started : .failed
    }

    /// Snapshot while running, without lying about the disk
    /// or the relaunch: stop the guest, clone the stopped
    /// disk, and say plainly that starting again needs an
    /// app restart (one-shot QEMU). The caller confirms
    /// first because unsaved guest work can be lost.
    @discardableResult
    func snapshotAfterStop() async -> Bool {
        guard state == .running, await stopAndWait() else {
            return false
        }
        let before = snapshots.count
        await makeSnapshot()
        guard snapshots.count > before else { return false }
        append("[Снапшот готов. QEMU один раз на процесс: перезапусти приложение, чтобы запустить Linux снова.]\n")
        return true
    }

    private func stopAndWait() async -> Bool {
        stop()
        // stop() force-stops after 15 s if ACPI is ignored;
        // wait a little longer for onExit to flip the state.
        for _ in 0..<100 {
            if state == .stopped || state == .error { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return state == .stopped || state == .error
    }

    /// One-tap first setup: persistent XFCE desktop (see SetupScript).
    @discardableResult
    func runFirstSetup() -> Bool {
        // Second tap while queued/running used to blast all
        // 47 lines again into the same shell queue: duplicate
        // apk installs interleaved with the first run.
        if pendingFirstSetup || firstSetupRunning {
            append("\n[Первая установка XFCE уже идёт — жду её конца.]\n")
            return true
        }
        guard guestAcceptsCommands else {
            if state == .running {
                append("[\(commandDoorRefusal)]\n")
            }
            return false
        }
        // Setup lines sent before the login prompt are eaten
        // by getty as usernames. Queue until login milestone,
        // then log in as root and send.
        if !bootMilestones.contains("login") {
            pendingFirstSetup = true
            append("\n[Первая установка XFCE: жду вход в Linux, запущу сама.]\n")
            return true
        }
        append("\n[Первая установка XFCE.]\n")
        bootStatus = "Первая установка XFCE идёт в госте (apk, несколько минут)…"
        firstSetupRunning = true
        setupChunkAcked = -1
        firstSetupStartedAt = Date()
        firstSetupTail = ""
        beginInstall(title: "Первая установка XFCE",
                     stage: "подготовка", isSetup: true,
                     echoLines: SetupScript.lines)
        Stability.journal("first setup started")
        send("root")
        let jit = engineMode == .jit
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, self.guestAcceptsCommands else {
                // Pause landed in the 2 s window after
                // send("root"): dropping the lines here left
                // bootStatus claiming setup was running while
                // nothing was sent. Requeue instead — retry
                // on resume re-sends root (harmless in a
                // logged-in shell) and the script. Shutdown/
                // exit does not requeue: lifecycle teardown
                // owns that path.
                if let self, self.state == .running,
                   !self.shuttingDown {
                    self.endInstall()
                    self.firstSetupRunning = false
                    self.pendingFirstSetup = true
                    self.bootStatus =
                        "Первая установка XFCE ждёт продолжения Linux…"
                    self.append("\n[Первая установка XFCE: пауза, запущу сама после продолжения.]\n")
                }
                return
            }
            self.xfceSetupListening = true
            self.xfceSetupTail = ""
            await self.sendSetupChunks(jit: jit)
        }
        return true
    }

    /// Send SetupScript in <=1.6 KB chunks, each confirmed
    /// by the guest (echo marker) before the next chunk.
    /// Chunk boundaries never fall inside a heredoc: the
    /// compat script heredoc is pre-split into appends.
    private func sendSetupChunks(jit: Bool) async {
        var chunks: [[String]] = []
        var cur: [String] = []
        var bytes = 0
        var inHeredoc = false
        for line in SetupScript.lines {
            let n = line.utf8.count + 1
            if !cur.isEmpty, !inHeredoc, bytes + n > 1600 {
                chunks.append(cur); cur = []; bytes = 0
            }
            cur.append(line); bytes += n
            if line.contains("<<'LINOVA_EOF'") { inHeredoc = true }
            if line == "LINOVA_EOF" { inHeredoc = false }
        }
        if !cur.isEmpty { chunks.append(cur) }
        Stability.journal(
            "first setup: \(chunks.count) chunks, ack-gated")
        for (idx, chunk) in chunks.enumerated() {
            // Never blast a chunk at a closed command door
            // (pause): dropped lines would wedge the ack.
            while !guestAcceptsCommands {
                guard firstSetupRunning, state == .running,
                      !shuttingDown else { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            for line in chunk { _ = send(line) }
            _ = send("echo LINOVA_CHUNK_\"\"DONE_\(idx)")
            // Wait for the guest to actually execute this
            // chunk (apk stages take minutes in TCI). Pause
            // just waits; death/shutdown abandons the rest.
            while setupChunkAcked < idx {
                guard firstSetupRunning, state == .running,
                      !shuttingDown else { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            Stability.journal(
                "first setup chunk \(idx + 1)/\(chunks.count) acked")
        }
        if jit { _ = send(SetupScript.warmupLine) }
    }

    /// Queued first setup must survive a pause that lands
    /// exactly on the login milestone: the boot scanner
    /// cleared pendingFirstSetup before calling
    /// runFirstSetup(), the command door refused on pause,
    /// and nothing ever retried — the promised automatic
    /// install silently never happened. Every resume door
    /// (manual, stable tunnel, foreground) calls this; it
    /// no-ops until login is proven and the guest accepts
    /// commands, and requeues if the door still refuses.
    private func retryPendingFirstSetup() {
        guard pendingFirstSetup,
              bootMilestones.contains("login"),
              guestAcceptsCommands else { return }
        pendingFirstSetup = false
        if !runFirstSetup(), state == .running,
           !shuttingDown {
            pendingFirstSetup = true
        }
    }

    /// Serial markers from SetupScript, watched only while
    /// a first setup we sent is in flight (a user typing the
    /// marker in the terminal must not fake completion).
    /// Tail buffer catches markers split across chunks.
    private func noteFirstSetupOutput(_ text: String) {
        guard firstSetupRunning else { return }
        firstSetupTail = String(
            (firstSetupTail + text).suffix(512))
        let tail = firstSetupTail
        func finish(_ ok: Bool, _ status: String) {
            endInstall()
            firstSetupRunning = false
            if !ok { xfceSetupListening = false }
            let secs = Int(Date().timeIntervalSince(
                firstSetupStartedAt ?? Date()))
            Stability.journal(
                "first setup \(ok ? "done" : "failed") after \(secs)s: \(status)")
            bootStatus = status
            append("\n[\(status)]\n")
        }
        if tail.contains("SETUP_DONE") {
            finish(true,
                "Первая установка готова: XFCE и LightDM запущены, вход gasan / alpine")
            UserDefaults.standard.set(true,
                forKey: "xfceDesktopProven")
            markBootMilestone("setup",
                "Первая установка XFCE завершена")
        } else if tail.contains("SETUP_FAILED_SESSION") {
            finish(false,
                "LightDM запущен, но сессия XFCE не поднялась за минуту — смотри консоль и повтори первую установку")
        } else if tail.contains("SETUP_FAILED_LIGHTDM") {
            finish(false,
                "Первая установка дошла до конца, но LightDM не поднялся — смотри консоль и повтори первую установку")
        } else if tail.contains("XFCE_MISSING") {
            firstSetupTail = ""
            Stability.journal("first setup: xfce missing after apk")
            bootStatus = "XFCE не установился (apk) — установка продолжается, смотри консоль"
            append("\n[XFCE не установился: проверь сеть гостя, затем повтори первую установку.]\n")
        } else if tail.contains("APK_UPDATE_FAILED") {
            firstSetupTail = ""
            Stability.journal("first setup: apk update failed")
            bootStatus = "Нет интернета в госте: установка повторяет сама, проверь сеть"
        } else if tail.contains("LBU_FAILED") {
            firstSetupTail = ""
            Stability.journal("first setup: lbu commit failed")
            append("\n[Сохранение на диск не прошло: после перезапуска установка не сохранится.]\n")
        } else if tail.contains("XFCE_INSTALLED") {
            firstSetupTail = ""
            Stability.journal("first setup: xfce installed")
            bootStatus = "XFCE установлен, настраиваю рабочий стол и сохраняю на диск…"
        }
    }

    /// 📱 Phone-native XFCE profile on an existing install:
    /// big fonts/DPI/icons, finger panel, one workspace.
    func applyPhoneProfile() {
        guard guestAcceptsCommands else {
            if state == .running {
                append("[\(commandDoorRefusal)]\n")
            }
            return
        }
        var allSent = true
        for line in SetupScript.phoneProfileLines {
            if !send(line) { allSent = false }
        }
        // The guest's last line judges by postcondition
        // (config files exist), not by hope; here we only
        // claim the lines reached the guest.
        append(allSent
               ? "\n[Телефонный режим XFCE: настройки поставлены в очередь консоли (запись ещё не доставка), вердикт — строкой ниже, провал записи — в журнале.]\n"
               : "\n[Телефонный режим XFCE: консоль гостя недоступна, настройки не отправлены.]\n")
    }

    @discardableResult
    func send(_ line: String) -> Bool {
        // Every poweroff/reboot door funnels here — quick
        // commands, command palette, assistant guest
        // commands, typed terminal line. Raw serial used
        // to bypass stop() entirely: no shuttingDown (a
        // background pause could strand the poweroff), no
        // wake-from-pause, no 15 s fallback, no shell-
        // ready check. Route to the single graceful door
        // BEFORE the command-door guard so poweroff from
        // pause wakes and stops like the main button.
        let verb = line.trimmingCharacters(
            in: .whitespaces).lowercased()
        if verb == "poweroff" || verb == "reboot" {
            guard state == .running else {
                append("[Linux не работает.]\n")
                return false
            }
            guard !shuttingDown else {
                append("[\(commandDoorRefusal)]\n")
                return false
            }
            if verb == "poweroff" { stop() } else { reboot() }
            return true
        }
        // Terminal input while stopped used to be echoed and
        // counted as a command although nothing reached a guest.
        // While paused it queued in the chardev and ran on
        // resume (see guestAcceptsCommands).
        guard guestAcceptsCommands else {
            if state == .running {
                append("[\(commandDoorRefusal)]\n")
            }
            return false
        }
        let sent = engine.send(line + "\n")
        guard sent else {
            append("[Консоль гостя недоступна, команда не отправлена]\n")
            return false
        }
        usage.recordCommand()
        noteInput()
        append(line + "\n")
        return true
    }

    // MARK: - COMBO: adaptive governor + idle saver + auto-pause

    /// Recompute the FPS cap from JIT/thermal/battery and apply it
    /// live; called on start and on thermal/power notifications.
    func applyGovernor() {
        let decision = DeviceGovernor.decide(userLimit: config.fpsLimit, config: config, engineMode: engineMode)
        // 🤖 Auto mode may only lower the governor/manual
        // ceiling, never raise it: heat and an explicit user
        // limit always win over the local model.
        var fps = decision.fpsCap
        // ⚡ FPS priority outranks AutoPilot and idle saver;
        // only critical heat (in DeviceGovernor) cuts it.
        if !config.fpsPriority {
            if config.autoModeEnabled, let autoCap = autoFPSCap {
                fps = min(fps, autoCap)
            }
            if vnc.idleThrottled { fps = min(fps, 5) }
        }
        vnc.fpsLimit = fps
        measuredFPS = vnc.currentMeasuredFPS()
        var text = "\(fps) FPS · \(decision.reason)"
        if config.autoModeEnabled, !autoText.isEmpty {
            text += " · " + autoText
        }
        if governorText != text { governorText = text }
    }

    /// 🤖 Auto mode tick (5 s, shared with dynamic resolution):
    /// local scoring model reads measured FPS, heat, battery,
    /// JIT/TCI and input recency, then picks tier + FPS cap +
    /// resolution target. Tier changes need two consecutive
    /// ticks (critical heat is instant); resolution keeps the
    /// existing streak/cooldown machinery. Idle saver (5 FPS)
    /// still wins while it is active.
    private func autoTick() {
        guard config.autoModeEnabled, !vnc.idleThrottled else { return }
        let ceiling = DeviceGovernor.decide(
            userLimit: config.fpsLimit, config: config,
            engineMode: engineMode).fpsCap
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let severity = DeviceGovernor.thermalSeverity(
            ProcessInfo.processInfo.thermalState,
            limit: config.thermalLimit)
        let signals = AutoPilot.Signals(
            measuredFPS: vnc.currentMeasuredFPS(),
            fpsCeiling: ceiling,
            thermalSeverity: severity,
            battery: Double(UIDevice.current.batteryLevel),
            charging: UIDevice.current.batteryState == .charging
                || UIDevice.current.batteryState == .full,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
            engineMode: engineMode,
            idleSeconds: Date().timeIntervalSince(lastInputAt))
        let decision = AutoPilot.decide(signals)
        // Tier hysteresis: two ticks to change, eco on critical
        // heat immediately.
        if autoTier == nil || severity >= 3 {
            autoTier = decision.tier
            autoTierCandidate = nil
            autoTierStreak = 0
        } else if decision.tier == autoTier {
            autoTierCandidate = nil
            autoTierStreak = 0
        } else if decision.tier == autoTierCandidate {
            autoTierStreak += 1
            if autoTierStreak >= 2 {
                autoTier = decision.tier
                autoTierCandidate = nil
                autoTierStreak = 0
                append("\n[🤖 Авто-режим: \(decision.tier.icon) \(decision.tier.rawValue), нагрузка \(decision.loadScore)% — \(decision.reason)]\n")
            }
        } else {
            autoTierCandidate = decision.tier
            autoTierStreak = 1
        }
        let tier = autoTier ?? decision.tier
        // Published text excludes the volatile loadScore: it
        // changed nearly every 5 s tick and rebuilt every view
        // observing vm (settings form, chat, display chrome)
        // for a number nobody watches that closely. Tier and
        // reason change rarely; score stays in the journal
        // line on tier change.
        let text = "🤖 \(tier.icon) \(tier.rawValue) · \(decision.reason)"
        if autoText != text { autoText = text }
        if autoFPSCap != decision.fpsCap {
            autoFPSCap = decision.fpsCap
            applyGovernor()
        }
        AutoPilot.noteApplied(tier: tier,
                              fpsCap: decision.fpsCap,
                              resolutionDrop: decision.resolutionDrop,
                              signals: signals)
        // Resolution target from the model, applied through the
        // same streak/cooldown path as dynamic resolution. The
        // dynamic-resolution toggle stays an explicit user veto.
        guard config.dynamicResolution, !fullscreenActive,
              !dynResDisabled, guestAcceptsCommands,
              desiredResolutionSource != "dyn",
              Date() >= dynResCooldownUntil
        else { return }
        let target = min(dynResMaxIndex + decision.resolutionDrop,
                         DeviceGovernor.resolutionLadder.count - 1)
        if target > dynResIndex {
            dynResUpStreak = 0
            dynResDownStreak += 1
            if dynResDownStreak >= 2 {
                dynResIndex += 1
                applyDynamicResolution(
                    reason: "🤖 авто: \(decision.reason)")
            }
        } else if target < dynResIndex {
            dynResDownStreak = 0
            dynResUpStreak += 1
            if dynResUpStreak >= 4 {
                dynResIndex -= 1
                applyDynamicResolution(
                    reason: "🤖 авто: запас есть, возвращаю пиксели")
            }
        } else {
            dynResDownStreak = 0
            dynResUpStreak = 0
        }
    }

    /// COMBO #14: cut the guest's background work when hot, not
    /// just presentation FPS. Step up instantly on heat, step
    /// down only after 60 s cooler (hysteresis in DeviceGovernor).
    /// Two halves, confirmed separately: QMP cpu-throttle is
    /// desired-state in Engine (re-asserted after link loss);
    /// the guest cgroup line is pending until the guest echoes
    /// "linova-thermal-N <cpu.max readback>" — no receipt, no
    /// claim. Retries are bounded; every door (thermal
    /// notification, limit/profile change, login, resume)
    /// re-asks, so a line eaten by getty on a hot start or
    /// lost on a dead serial link heals instead of latching.
    func applyThermalLadder() {
        guard state == .running else { return }
        let severity = DeviceGovernor.thermalSeverity(
            ProcessInfo.processInfo.thermalState,
            limit: config.thermalLimit)
        let now = Date()
        if severity < thermalStep {
            if thermalCoolerSince == nil {
                thermalCoolerSince = now
                // Re-ask once the 60 s hold expires; without this
                // the step would only drop on the next thermal
                // notification, which may never come.
                thermalRecheckTask?.cancel()
                thermalRecheckTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 61_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.applyThermalLadder()
                }
            }
        } else {
            thermalCoolerSince = nil
            thermalRecheckTask?.cancel()
            thermalRecheckTask = nil
        }
        let step = DeviceGovernor.ladderStep(
            severity: severity, heldStep: thermalStep,
            coolerSince: thermalCoolerSince, now: now)
        if step == thermalStep {
            // Same desired step: still heal an unconfirmed
            // guest half (the old guard made this a no-op
            // forever while severity held).
            if thermalPendingStep != nil {
                thermalSendAttempts = 0
                deliverThermalGuestCommand()
            }
            return
        }
        let wasLimited = thermalStep >= 2
        thermalStep = step
        // A step was applied, so held == severity now: the
        // cooler-hold clock starts over from the next drop.
        thermalCoolerSince = nil
        let plan = DeviceGovernor.ladderPlan(step: step)
        engine.cpuThrottle(percent: plan.cpuThrottlePercent)
        thermalPendingStep = step
        thermalSendAttempts = 0
        thermalTail = ""
        thermalText = step >= 2
            ? plan.label + " (гость подтверждает…)" : ""
        Stability.journal("thermal ladder desired step \(step) throttle \(plan.cpuThrottlePercent)%")
        if step >= 2 {
            append("\n[🌡️ Тепло: ограничиваю фон гостя (ступень \(step)), интерактив не тронут]\n")
        } else if wasLimited {
            append("\n[🌡️ Остыло: снимаю ограничения фона гостя]\n")
        }
        deliverThermalGuestCommand()
    }

    /// Send the pending guest line, or hold it for a shell.
    /// Before the login milestone getty eats serial lines as
    /// usernames; the login door re-delivers. A delivered
    /// line with no receipt in 20 s retries (shell busy /
    /// eaten as a password), 3 attempts, then journals and
    /// says so in thermalText instead of pretending.
    private func deliverThermalGuestCommand() {
        guard let step = thermalPendingStep,
              state == .running, !shuttingDown else { return }
        guard bootMilestones.contains("login") else {
            Stability.journal(
                "thermal step \(step) held: no login yet")
            return
        }
        guard thermalSendAttempts < 3 else { return }
        thermalSendAttempts += 1
        let delivered = engine.send(
            DeviceGovernor.ladderGuestCommand(step: step))
        if !delivered {
            Stability.journal(
                "thermal step \(step) NOT delivered: serial link down")
        }
        thermalRetryTask?.cancel()
        thermalRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, let self,
                  self.thermalPendingStep == step else { return }
            if self.thermalSendAttempts >= 3 {
                Stability.journal(
                    "thermal step \(step) unconfirmed by guest after 3 attempts")
                if step >= 2 {
                    self.thermalText = DeviceGovernor
                        .ladderPlan(step: step).label
                        + " (гость не подтвердил)"
                }
                return
            }
            self.deliverThermalGuestCommand()
        }
    }

    /// Receipt: marker + cpu.max readback, watched only
    /// while a step is pending (typed marker in the terminal
    /// cannot fake it — the command's own echo is split).
    /// Step <2 with empty readback confirms: no cgroup means
    /// no cap exists to release. Step >=2 needs exact quota.
    private func noteThermalOutput(_ text: String) {
        guard let step = thermalPendingStep else { return }
        thermalTail = String((thermalTail + text).suffix(512))
        let marker = "linova-thermal-\(step)"
        guard let range = thermalTail.range(of: marker)
        else { return }
        let after = thermalTail[range.upperBound...]
        let quota = DeviceGovernor.ladderQuotaText(step: step)
        let landed = after.hasPrefix(" \(quota)")
            || (step < 2 && (after.hasPrefix(" \n")
                || after.hasPrefix(" \r")))
        guard landed else { return }
        thermalPendingStep = nil
        thermalConfirmedStep = step
        thermalTail = ""
        thermalRetryTask?.cancel()
        thermalRetryTask = nil
        thermalText = DeviceGovernor.ladderPlan(step: step).label
        Stability.journal(
            "thermal ladder step \(step) confirmed by guest")
    }

    /// Ladder state dies with the guest process (throttle and
    /// cgroup go with it); just forget it host-side.
    private func resetThermalLadder() {
        thermalStep = 0
        thermalPendingStep = nil
        thermalConfirmedStep = nil
        thermalSendAttempts = 0
        thermalTail = ""
        thermalRetryTask?.cancel()
        thermalRetryTask = nil
        thermalCoolerSince = nil
        thermalRecheckTask?.cancel()
        thermalRecheckTask = nil
        thermalText = ""
    }

    /// BOOST dynamic resolution: every 5 s compare measured FPS
    /// with the governor cap. Two consecutive struggling samples
    /// step the guest resolution down the ladder (xrandr in the
    /// guest, DesktopSize resizes our framebuffer); four samples
    /// at the cap on a cool device step back up, never above the
    /// launch plan. 20 s cooldown between changes. If the guest
    /// does not actually resize (mode missing / no X session),
    /// the feature disables itself for the session instead of
    /// spamming the serial console.
    private func startDynamicResolution(plan: VMConfig) {
        dynResTimer?.invalidate()
        dynResDisabled = false
        clearDesiredResolution()
        dynResDownStreak = 0
        dynResUpStreak = 0
        dynResMaxIndex = DeviceGovernor.ladderIndex(maxWidth: plan.displayWidth)
        dynResIndex = dynResMaxIndex
        guard config.enableGraphics,
              config.dynamicResolution || config.autoModeEnabled
        else { return }
        dynResTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.dynamicResolutionTick() }
        }
        dynResTimer?.tolerance = 1
    }

    private func dynamicResolutionTick() {
        guard state == .running else { return }
        // Desired-resolution proof first, in every mode:
        // fullscreen/restore targets verify here too when
        // the timer exists (the delivery task covers the
        // no-timer case), and a pending ladder step is
        // never judged against a fullscreen guest — the
        // old auto branch judged it there and disabled
        // dynamic resolution for the session.
        verifyDesiredResolution()
        if config.autoModeEnabled {
            autoTick()
            return
        }
        guard !dynResDisabled, !fullscreenActive,
              config.dynamicResolution, !vnc.idleThrottled,
              guestAcceptsCommands,
              desiredResolutionSource != "dyn",
              Date() >= dynResCooldownUntil else { return }
        let step = DeviceGovernor.resolutionStep(
            measuredFPS: vnc.currentMeasuredFPS(), fpsCap: vnc.fpsLimit,
            thermal: ProcessInfo.processInfo.thermalState)
        switch step {
        case -1:
            dynResUpStreak = 0
            dynResDownStreak += 1
            guard dynResDownStreak >= 2,
                  dynResIndex < DeviceGovernor.resolutionLadder.count - 1
            else { return }
            dynResIndex += 1
            applyDynamicResolution(reason: "FPS \(Int(vnc.currentMeasuredFPS())) ниже цели")
        case 1:
            dynResDownStreak = 0
            dynResUpStreak += 1
            guard dynResUpStreak >= 4, dynResIndex > dynResMaxIndex
            else { return }
            dynResIndex -= 1
            applyDynamicResolution(reason: "есть запас FPS и устройство холодное")
        default:
            dynResDownStreak = 0
            dynResUpStreak = 0
        }
    }

    private func applyDynamicResolution(reason: String) {
        let mode = DeviceGovernor.resolutionLadder[dynResIndex]
        dynResDownStreak = 0
        dynResUpStreak = 0
        dynResCooldownUntil = Date().addingTimeInterval(20)
        append("\n[Динамическое разрешение: \(mode.w)×\(mode.h) — \(reason)]\n")
        setDesiredResolution(mode, source: "dyn")
    }

    /// Record a desired guest resolution and try to deliver
    /// it now; held (not dropped, not queued into a paused
    /// chardev or getty) until a door re-asserts it.
    private func setDesiredResolution(_ mode: (w: Int, h: Int),
                                      source: String) {
        desiredResolution = mode
        desiredResolutionSource = source
        desiredResolutionAttempts = 0
        if !deliverDesiredResolution() {
            Stability.journal(
                "resolution desired \(mode.w)x\(mode.h) "
                + "(\(source)) held: guest not ready")
        }
    }

    /// One delivery attempt. The xrandr line needs a serial
    /// shell (before the login milestone getty eats it as a
    /// username) and a guest that can run it now (a paused
    /// guest would execute it on resume, after the judge
    /// already called it a failure). Returns false when
    /// held; the desired target survives for the doors.
    @discardableResult
    private func deliverDesiredResolution() -> Bool {
        guard let mode = desiredResolution,
              state == .running, guestAcceptsCommands,
              bootMilestones.contains("login") else {
            return false
        }
        desiredResolutionAttempts += 1
        desiredResolutionSentAt = Date()
        let source = desiredResolutionSource
        if source == "dyn" {
            // First connected output wins; a missing mode
            // fails silently in the guest and is caught by
            // verifyDesiredResolution via guestWidth.
            engine.send("for o in $(DISPLAY=:0 xrandr 2>/dev/null | awk '/ connected/{print $1}'); do DISPLAY=:0 xrandr --output $o --mode \(mode.w)x\(mode.h) 2>/dev/null && break; done\n")
        } else {
            sendGuestResolution(mode)
        }
        // Judge after the guest had time to resize; the
        // tick verifies too, this covers fullscreen with
        // no dynamic-resolution timer. Stale tasks are
        // harmless: verify re-checks target and timing.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 11_000_000_000)
            guard let self,
                  self.desiredResolution?.w == mode.w,
                  self.desiredResolution?.h == mode.h,
                  self.desiredResolutionSource == source
            else { return }
            self.verifyDesiredResolution()
        }
        return true
    }

    /// Re-assert the desired resolution from a door where
    /// delivery may newly be possible (login, resume,
    /// foreground, tunnel-stable). Never-delivered targets
    /// go out now; delivered ones are judged, not spammed.
    private func reassertDesiredResolution() {
        guard desiredResolution != nil else { return }
        if desiredResolutionAttempts == 0 {
            _ = deliverDesiredResolution()
        } else {
            verifyDesiredResolution()
        }
    }

    /// Desired vs actual, judged only while the guest can
    /// answer: not paused/shutting down, login proven, VNC
    /// live (guestWidth is stale on a dead link). A
    /// mismatch re-sends up to 3 attempts total (the X
    /// session may start late, getty may eat the first
    /// line), then journals honestly; a failed ladder
    /// step disables dynamic resolution and rolls the
    /// index back to the resolution the guest actually
    /// has, so the ladder never claims pixels it does
    /// not hold.
    private func verifyDesiredResolution() {
        guard let mode = desiredResolution else { return }
        let source = desiredResolutionSource
        if source == "fullscreen", !fullscreenActive {
            // Superseded by exitFullscreen's restore target
            // (or a stop): this desire no longer exists.
            clearDesiredResolution()
            return
        }
        if vnc.connected, vnc.guestWidth == mode.w,
           vnc.guestHeight == mode.h {
            clearDesiredResolution()
            return
        }
        guard guestAcceptsCommands,
              bootMilestones.contains("login"),
              vnc.connected else { return }
        if desiredResolutionAttempts == 0 {
            _ = deliverDesiredResolution()
            return
        }
        guard Date().timeIntervalSince(
            desiredResolutionSentAt) > 10 else { return }
        if desiredResolutionAttempts < 3 {
            Stability.journal(
                "resolution \(mode.w)x\(mode.h) (\(source)) "
                + "unconfirmed, re-assert "
                + "\(desiredResolutionAttempts + 1)/3")
            _ = deliverDesiredResolution()
            return
        }
        clearDesiredResolution()
        if source == "dyn" {
            dynResDisabled = true
            dynResIndex = max(
                dynResMaxIndex,
                DeviceGovernor.ladderIndex(
                    maxWidth: max(vnc.guestWidth, 1)))
            append("\n[Динамическое разрешение выключено: гость не сменил режим \(mode.w)×\(mode.h) после 3 попыток]\n")
        } else if source == "fullscreen" {
            append("[Гость не сменил режим на \(mode.w)×\(mode.h) — экран заполнен обрезкой краёв без чёрных полос]\n")
        } else {
            append("[Гость не вернул разрешение \(mode.w)×\(mode.h) после полноэкранного режима]\n")
        }
    }

    private func clearDesiredResolution() {
        desiredResolution = nil
        desiredResolutionSource = ""
        desiredResolutionAttempts = 0
    }

    /// Fullscreen without bars: ask the guest (xrandr) for a mode
    /// with the device aspect ratio at the same pixel budget as
    /// the configured resolution, so XFCE itself fills the whole
    /// display — no letterbox, no stretch. Arbitrary modes are
    /// created with --newmode when virtio-gpu does not offer them.
    /// If the guest refuses, the Metal layer aspect-fills (slight
    /// crop) so there are still no black bars; the failure is
    /// journalled in the console instead of spamming retries.
    /// Called on enter, on rotation and on VNC connect; a
    /// repeat call with the same target is a no-op only
    /// once the guest actually holds that size, otherwise
    /// it re-asserts the desired resolution.
    func enterFullscreen(viewSize: CGSize, force: Bool = false) {
        fullscreenActive = true
        guard viewSize.width > 0, viewSize.height > 0 else { return }
        let base = launchedConfig ?? config
        let budget = min(max(Double(base.displayWidth * base.displayHeight),
                             640 * 360), 1920 * 1080)
        let ratio = Double(viewSize.width / viewSize.height)
        func round8(_ v: Double, _ lo: Int, _ hi: Int) -> Int {
            min(max(Int((v / 8).rounded()) * 8, lo), hi)
        }
        let target = (w: round8((budget * ratio).squareRoot(), 320, 2560),
                      h: round8((budget / ratio).squareRoot(), 320, 2560))
        let sameTarget = fullscreenTarget?.w == target.w
            && fullscreenTarget?.h == target.h
        if sameTarget, !force, vnc.connected,
           vnc.guestWidth == target.w,
           vnc.guestHeight == target.h {
            return  // desired already actual: true no-op
        }
        fullscreenTarget = target
        guard state == .running else { return }
        if preFullscreenResolution == nil, vnc.guestWidth > 0,
           vnc.guestWidth != target.w || vnc.guestHeight != target.h {
            preFullscreenResolution = (vnc.guestWidth, vnc.guestHeight)
        }
        if sameTarget, !force,
           desiredResolutionSource == "fullscreen",
           desiredResolution?.w == target.w,
           desiredResolution?.h == target.h {
            // Same desire still unproven (X was not up, the
            // guest was paused): re-assert instead of the
            // old blind no-op that left the target
            // committed forever with nothing delivered.
            reassertDesiredResolution()
            return
        }
        append("\n[Полноэкранный режим: гость \(target.w)×\(target.h) под экран устройства]\n")
        setDesiredResolution(target, source: "fullscreen")
    }

    /// Leave fullscreen: restore the resolution the guest had
    /// before, dynamic resolution resumes on its own tick.
    func exitFullscreen() {
        fullscreenActive = false
        fullscreenTarget = nil
        guard state == .running,
              let back = preFullscreenResolution else {
            preFullscreenResolution = nil
            if desiredResolutionSource == "fullscreen" {
                clearDesiredResolution()
            }
            return
        }
        preFullscreenResolution = nil
        if vnc.connected, vnc.guestWidth == back.w,
           vnc.guestHeight == back.h {
            if desiredResolutionSource == "fullscreen" {
                clearDesiredResolution()
            }
            return
        }
        // Restore is desired state too: the old fire-and-
        // forget line cleared preFullscreenResolution
        // before the guest resized, so a line eaten by
        // getty or a pause left the guest at the
        // fullscreen size while the ladder index claimed
        // the old one.
        setDesiredResolution(back, source: "restore")
    }

    private func sendGuestResolution(_ mode: (w: Int, h: Int)) {
        // Existing mode first; otherwise create one. Modeline is a
        // generic 60 Hz approximation — virtio-gpu accepts it, the
        // exact timings do not drive a physical panel here.
        // POSIX locale: a Russian-locale "74,65" modeline clock
        // is rejected by xrandr.
        let clock = String(format: "%.2f",
                           locale: Locale(identifier: "en_US_POSIX"),
                           Double(mode.w * mode.h * 60) / 1_000_000)
        let name = "\(mode.w)x\(mode.h)_fs"
        engine.send("for o in $(DISPLAY=:0 xrandr 2>/dev/null | awk '/ connected/{print $1}'); do DISPLAY=:0 xrandr --output $o --mode \(mode.w)x\(mode.h) 2>/dev/null && break; DISPLAY=:0 xrandr --newmode \"\(name)\" \(clock) \(mode.w) \(mode.w + 48) \(mode.w + 80) \(mode.w + 160) \(mode.h) \(mode.h + 3) \(mode.h + 8) \(mode.h + 30) -hsync +vsync 2>/dev/null; DISPLAY=:0 xrandr --addmode $o \"\(name)\" 2>/dev/null; DISPLAY=:0 xrandr --output $o --mode \"\(name)\" 2>/dev/null && break; done\n")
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
                if self.config.idleSaverEnabled, !self.config.fpsPriority,
                   Date().timeIntervalSince(self.lastInputAt)
                       > TimeInterval(self.config.idleTimeoutSec),
                   !self.vnc.idleThrottled {
                    self.vnc.idleThrottled = true
                    self.vnc.fpsLimit = 5
                    self.governorText = "5 FPS · простой гостя, экономия батареи"
                }
                // Thermal/battery may have changed meanwhile.
                if !self.vnc.idleThrottled { self.applyGovernor() }
            }
        }
        idleTimer?.tolerance = 5
    }

    /// COMBO "auto-pause": backgrounding the app pauses the guest
    /// via QMP instead of letting iOS freeze/kill it mid-write;
    /// returning resumes only if we were the ones who paused.
    /// LiveContainer lifecycle: .inactive (shade, call,
    /// app-switcher) must NOT pause/resume churn the guest;
    /// only .background pauses. Every transition is
    /// journaled so a background kill is not later diagnosed
    /// as an engine crash. Resume re-checks JIT live NOW:
    /// the tunnel can die while frozen, and scenePhase
    /// .active fires before the JIT monitor's first tick —
    /// resuming on stale jitLive brk-crashes the guest.
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    /// Jetsam reaction (was: none at all). In LiveContainer
    /// the limit is the host's and guest pages fault in
    /// gradually, so the kill lands mid-work, not at start.
    /// Warning: journal + drop caches. Critical: pause the
    /// guest (stops new fault-ins) and tell the user.
    private func observeMemoryPressure() {
        // Once only: config.didSet calls this on every stepper
        // tick; recreating without cancel leaked resumed
        // dispatch sources (undefined behaviour) and fired
        // balloon/pause many times per event. Init calls it
        // too: didSet never fires during init.
        guard memoryPressureSource == nil else { return }
        // .normal included: without it warning-shrink
        // latched forever (pressure leaving fires no event
        // anyone heard, guest stayed at 75% RAM).
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            let avail = Int(os_proc_available_memory()
                            / 1024 / 1024)
            Stability.journalNow(
                "memory pressure \(event) availMB=\(avail) lc=\(JITManager.isLiveContainer)")
            URLCache.shared.removeAllCachedResponses()
            if event.contains(.normal) {
                if self.state == .running, !self.memoryPaused {
                    self.inflateBalloon()
                    Stability.journal(
                        "memory pressure normal: balloon inflate requested")
                }
            } else if self.state == .running {
                // Balloon first (QEMU-native): return guest
                // pages before pausing; floor in Engine.
                // Critical pauses right after in this same
                // handler, so the guest driver gets no time
                // to actually return pages — there the pause
                // is the protection and balloon only sets the
                // target it will shrink toward on resume
                // until inflate. Warning (no pause) is where
                // balloon does the real work.
                let frac = event.contains(.critical) ? 2 : 4
                self.engine.balloon(
                    targetMB: (self.engine.launchedMemoryMB ?? self.config.memoryMB) * (frac - 1) / frac)
            }
            // Stack, do not skip: critical pressure while
            // background-auto or manual pause holds must
            // still register — foreground return used to
            // resume straight into the jetsam the pause
            // was meant to avoid, because this branch
            // refused to set memoryPaused over autoPaused.
            if event.contains(.critical),
               self.state == .running, !self.memoryPaused,
               !self.shuttingDown {
                self.memoryPaused = true
                self.engine.pause()
                self.bootStatus =
                    "Мало памяти — гость на паузе, чтобы не вылететь."
                self.append(
                    "\n[Давление памяти: пауза против jetsam.]\n")
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    func handleScenePhase(_ phase: ScenePhase) {
        Stability.journalNow(
            "scenePhase=\(phase) state=\(state) lc=\(JITManager.isLiveContainer)")
        switch phase {
        case .background:
            // Brief background task so the QMP stop and the
            // journal actually land before iOS freezes us
            // (in LC the guest is first jetsam candidate).
            var bgID: UIBackgroundTaskIdentifier = .invalid
            bgID = UIApplication.shared.beginBackgroundTask(
                withName: "linova-background-pause") {
                UIApplication.shared.endBackgroundTask(bgID)
            }
            if state == .running, config.autoPauseEnabled,
               !autoPaused, !shuttingDown {
                autoPaused = true
                engine.pause()
                append("\n[Авто-пауза: приложение свёрнуто]\n")
            }
            if bgID != .invalid {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 2) {
                    UIApplication.shared.endBackgroundTask(bgID)
                }
            }
        case .active:
            refreshJITLive()
            if state == .running, autoPaused {
                if !jitResumeGateOpen {
                    // Tunnel died OR was swapped in background
                    // and is still fresh (<2.5 s): stay paused.
                    // Transfer pause ownership to the tunnel
                    // pause — keeping autoPaused set deadlocked
                    // the monitor's stable-resume branch (it
                    // cleared jitPausedForTunnel but refused to
                    // resume over autoPaused, which nothing
                    // cleared until the next bg/fg cycle).
                    autoPaused = false
                    jitPausedForTunnel = true
                    bootStatus = "Жду стабильный JIT-туннель, гость на паузе."
                    append("\n[JIT в фоне не стабилен, пауза — продолжу сам.]\n")
                } else {
                    autoPaused = false
                    // Other owners stack over the background
                    // pause: manual pause set before
                    // backgrounding (autoPaused stacked on
                    // top) or a memory-pressure pause taken
                    // in background must survive the return —
                    // this branch used to resume over both.
                    if !otherPauseOwnersHold {
                        engine.resume()
                        inflateBalloon()
                        append("\n[Продолжаем после сворачивания]\n")
                    } else {
                        append("\n[Снова на экране, гость остаётся на паузе]\n")
                    }
                    applyGovernor()
                }
            }
            retryPendingFirstSetup()
            reassertDesiredResolution()
            // VNC may have died frozen: nudge reconnect now,
            // not at the watchdog's next 5 s tick.
            if state == .running, config.enableGraphics,
               !vnc.connected, !vnc.isAttemptInFlight {
                vnc.connect(port: engine.selectedVNCPort
                            ?? config.vncPort)
            }
        default:
            break
        }
    }


    /// COMBO "preset with checkpoint": before installing a preset,
    /// commit the current system state (lbu) and stamp a marker, so
    /// a bad preset can be rolled back to the pre-preset overlay
    /// instead of reinstalling from scratch. One tap, two jobs.
    @discardableResult
    func installPreset(_ preset: Preset) -> Bool {
        if installActive {
            // A second preset used to queue silently in
            // the shell behind the first (or behind first
            // setup): two apk transactions back to back
            // with no sign which verdict belonged to what.
            append("\n[Установка уже идёт: \(installTitle) — дождись её конца.]\n")
            return false
        }
        guard guestAcceptsCommands else {
            if state == .running {
                append("[\(commandDoorRefusal)]\n")
            }
            return false
        }
        usage.recordAction()
        append("\n[Контрольная точка перед пресетом «\(preset.rawValue)»…]\n")
        if preset == .codeServer {
            // The preset's whole point is the browser on
            // this iPhone; say where, with the real
            // forwarded port — or honestly that with the
            // network off it installs but cannot open.
            append(config.enableNetwork
                ? "[VS Code в браузере: после «пресет установлен» открой в Safari http://127.0.0.1:\(codeHintPort) — порт проброшен только на этот iPhone, после перезагрузки Linux code-server стартует сам.]\n"
                : "[Сеть выключена: code-server встанет в госте, но с iPhone не откроется, пока не включишь сеть и не перезапустишь Linux.]\n")
        }
        // One compound line, guest verdicts only: the old
        // chain printed «[пресет установлен и сохранён]»
        // unconditionally — a dead network (apk failed) and
        // a failed lbu looked exactly like success, and the
        // checkpoint history was stamped even when the
        // checkpoint itself never saved. Verdict text is
        // split across echo arguments so the echoed command
        // line cannot be misread as the verdict.
        var line = "echo LINOVA_STAGE_\"\"checkpoint; "
            + "if LBU_BACKUPDIR=/media/vda1 lbu commit -d "
            + "2>/dev/null; then echo \"preset-checkpoint "
            + "$(date +%s) \(preset.rawValue)\" "
            + ">> /root/.preset-history; "
            + "echo '[контрольная точка' 'сохранена]'; "
            + "else echo '[контрольная точка НЕ' "
            + "'сохранена: lbu не прошёл]'; fi; "
            + "echo LINOVA_STAGE_\"\"preset; "
            + "{ \(preset.command); }; "
            + "__linova_preset_rc=$?; "
            + "if [ $__linova_preset_rc -ne 0 ]; then "
            + "echo \"[пресет НЕ установлен: команда "
            + "завершилась с кодом $__linova_preset_rc]\"; "
            + "elif echo LINOVA_STAGE_\"\"presetsave; "
            + "LBU_BACKUPDIR=/media/vda1 lbu commit -d "
            + "2>/dev/null; then "
            + "echo '[пресет установлен и' 'сохранён]'; "
            + "else echo '[пресет установлен, но НЕ' "
            + "'сохранён на диск: lbu не прошёл]'; fi"
        if engineMode == .jit {
            line += "; if [ $__linova_preset_rc -eq 0 ]; then "
                + "\(preset.warmupCommand); fi"
        }
        beginInstall(title: "Пресет «\(preset.rawValue)»",
                     stage: "подготовка", isSetup: false,
                     echoLines: [line])
        let sent = send(line)
        if !sent { endInstall() }
        return sent
    }

    // MARK: - COMBO #12: guest app shortcuts x profiles

    /// One tap: FPS cap applies live; the shortcut profile only
    /// applies while stopped (guest RAM/cores cannot change on a
    /// running VM), then the app launches in the guest desktop.
    /// True only when the launch command actually reached
    /// the guest shell (or the stopped-VM profile path ran).
    /// The guest itself checks the desktop session and the
    /// program before launching and prints the verdict:
    /// «[ярлык]» used to be appended unconditionally, so a
    /// missing program or a dead XFCE looked launched, and
    /// the assistant claimed «Запускаю» even on pause.
    @discardableResult
    func launchShortcut(_ shortcut: GuestShortcut) -> Bool {
        var sc = shortcut
        sc.sanitize()
        guard sc.isValid else { return false }
        if state != .running, let profile = sc.profile {
            let applied = applyProfile(profile)
            append("[Ярлык «\(sc.name)»: \(applied) Запусти Linux и нажми ярлык ещё раз.]\n")
            return true
        }
        guard state == .running else { return false }
        guard guestAcceptsCommands else {
            append("[\(commandDoorRefusal)]\n")
            return false
        }
        if sc.fpsLimit > 0 {
            config.fpsLimit = sc.fpsLimit
        }
        if let skinId = sc.skinId {
            // DisplayView reads this via @AppStorage("padSkinId").
            UserDefaults.standard.set(skinId, forKey: "padSkinId")
        }
        // First plain word is the program (skips VAR=val
        // prefixes); no plain word — only the desktop
        // check, never a false «программы нет».
        let program = sc.command.split(separator: " ")
            .map(String.init)
            .first { !$0.contains("=") }
        let quoted = program.map {
            "'" + $0.replacingOccurrences(of: "'", with: "'\\''")
                + "'"
        }
        var line = "if [ ! -S /tmp/.X11-unix/X0 ]; then "
            + "echo '[ярлык: рабочий стол ещё не' "
            + "'запущен, команда не выполнена]'; "
        if let quoted {
            line += "elif ! command -v \(quoted) "
                + ">/dev/null 2>&1; then "
                + "echo '[ярлык: программы в госте' 'нет]'; "
        }
        line += "else DISPLAY=:0 nohup " + sc.command
            + " >/dev/null 2>&1 & "
            + "echo '[ярлык: команда отправлена,' "
            + "'окно не подтверждено]'; fi"
        let sent = send(line)
        if sent {
            usage.recordAction()
            append("[Ярлык «\(sc.name)»: вердикт гостя — строкой ниже.]\n")
        }
        return sent
    }

    func addShortcut(name: String, command: String) {
        var sc = GuestShortcut(name: name, command: command)
        sc.sanitize()
        guard sc.isValid, guestShortcuts.count < 50 else { return }
        guestShortcuts.append(sc)
        saveGuestShortcuts()
    }

    func deleteShortcut(_ shortcut: GuestShortcut) {
        guestShortcuts.removeAll { $0.id == shortcut.id }
        saveGuestShortcuts()
    }

    /// All shortcuts (builtins + user) as one small JSON file.
    func exportShortcutsURL() -> URL? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(
            GuestShortcut.builtins + guestShortcuts) else { return nil }
        return writeExport(data, name: "linovavm-shortcuts.json")
    }

    /// One door for share-sheet exports. The write used to be
    /// `try?` with the URL returned unconditionally and a fixed
    /// file name: a failed write (disk full) shared the
    /// PREVIOUS export as if it were the current settings, or
    /// a file that does not exist at all. Atomic write + nil
    /// on failure — the caller shows the refusal instead of
    /// opening the share sheet on stale bytes.
    private func writeExport(_ data: Data, name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            append("[Экспорт не записался: \(error.localizedDescription)]\n")
            return nil
        }
    }

    private func saveGuestShortcuts() {
        if let data = try? JSONEncoder().encode(guestShortcuts) {
            UserDefaults.standard.set(data, forKey: guestShortcutsKey)
        }
    }

    @discardableResult
    func sendControlC() -> Bool {
        // Queued Ctrl+C would interrupt whatever runs after
        // resume, not what the user sees now.
        guard guestAcceptsCommands else {
            if state == .running {
                append("[\(commandDoorRefusal)]\n")
            }
            return false
        }
        return engine.send("\u{03}")
    }

    /// INVENTION "rescue button": one tap does the right safety
    /// action for the current state — running guest gets an lbu
    /// checkpoint, stopped VM gets an APFS disk snapshot. Classic
    /// apps make the user know which mechanism applies; we don't.
    /// Returns the honest outcome for the caller: the
    /// assistant used to claim «Спасение выполнено» even
    /// when the pause refusal meant nothing ran, and the
    /// guest printed «[контрольная точка сохранена]» even
    /// when lbu failed.
    @discardableResult
    func rescue() async -> String {
        if state == .running, !guestAcceptsCommands {
            // Paused/shutting down: lbu would queue behind
            // the pause; a disk snapshot under a live (if
            // paused) guest is not safe either.
            append("[\(commandDoorRefusal)]\n")
            return commandDoorRefusal
        } else if state == .running {
            append("\n[Спасение: контрольная точка системы…]\n")
            let sent = send("if LBU_BACKUPDIR=/media/vda1 "
                + "lbu commit -d 2>/dev/null; then "
                + "echo '[контрольная точка' 'сохранена]'; "
                + "else echo '[контрольная точка НЕ' "
                + "'сохранена: lbu не прошёл]'; fi")
            guard sent else {
                return "Консоль гостя недоступна — контрольная точка не отправлена."
            }
            usage.recordAction()
            return "Команда контрольной точки отправлена в гость, вердикт — в консоли."
        } else {
            let ok = await makeSnapshot()
            if ok { usage.recordAction() }
            return ok
                ? "Снапшот диска сохранён."
                : "Снапшот не создан. Причина в консоли."
        }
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
        return writeExport(data, name: "linovavm-session-capsule.json")
    }

    /// Send many lines (inbox transfer) without echoing base64
    /// into the terminal log.
    @discardableResult
    func sendLines(_ lines: [String]) -> Bool {
        guard guestAcceptsCommands else {
            if state == .running {
                append("[\(commandDoorRefusal)]\n")
            }
            return false
        }
        usage.recordAction()
        noteInput()
        append("[передача файла в гость: \(lines.count) строк]\n")
        for line in lines {
            guard engine.send(line + "\n") else {
                append("[Консоль гостя недоступна, передача прервана]\n")
                return false
            }
        }
        return true
    }

    // MARK: - STEAL ghost session

    private var ghostBackupURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ghost-backup.img")
    }

    /// .noDisk is the one honest proceed: first boot has
    /// nothing to roll back to. .failed must stop start()
    /// (see there) — booting anyway ran the whole session
    /// unprotected under a ghost toggle that claimed
    /// otherwise.
    private enum GhostBackupOutcome {
        case ready, noDisk, failed
    }

    private func persistGhostState() {
        let d = UserDefaults.standard
        d.set(ghostBackupReady, forKey: ghostArmedKey)
        d.set(ghostBackupBytes, forKey: ghostBytesKey)
        d.set(ghostBackupFingerprint.map { Int64($0) } ?? -1,
              forKey: ghostFingerprintKey)
    }

    /// Launch recovery for the persisted ghost state. An
    /// armed backup whose offer was never answered (kill
    /// mid-session, kill at the alert, crash) re-offers
    /// the rollback: rolling back an unchanged disk is
    /// harmless, losing the offer after an interrupted
    /// session is the dishonest direction. An unarmed
    /// backup file is an orphan (kill between clone
    /// replace and arming, or a pre-persistence backup
    /// whose ready flag died with the process) — it may
    /// be stale by sessions, so it is reclaimed, never
    /// offered. Armed but file gone: disarm honestly.
    private func recoverGhostBackup() {
        let d = UserDefaults.standard
        let backup = ghostBackupURL
        let exists = FileManager.default
            .fileExists(atPath: backup.path)
        guard d.bool(forKey: ghostArmedKey) else {
            if exists {
                diskQueue.async {
                    try? FileManager.default.removeItem(at: backup)
                }
                append("[Ghost: нашёл непривязанную резервную копию диска — удалил.]\n")
            }
            return
        }
        guard exists else {
            ghostBackupReady = false
            ghostBackupBytes = 0
            ghostBackupFingerprint = nil
            persistGhostState()
            append("[Ghost: резервная копия диска пропала — откатывать нечего.]\n")
            return
        }
        ghostBackupReady = true
        ghostBackupBytes = Int64(d.integer(forKey: ghostBytesKey))
        let fp = d.integer(forKey: ghostFingerprintKey)
        ghostBackupFingerprint = fp >= 0
            ? (d.object(forKey: ghostFingerprintKey)
                as? NSNumber)?.uint32Value : nil
        ghostRollbackPending = true
        append("[Ghost: сессия была прервана — диск сохранён, предложу откат.]\n")
    }

    private func makeGhostBackup() async -> GhostBackupOutcome {
        // Claim the disk interlock like every other clone:
        // start() checked !diskBusy at entry, but downloads
        // and the auto-snapshot awaited since — a destructive
        // door must not slip in beside the ghost clone.
        guard !diskBusy else {
            append("[Ghost: диск занят, резервная копия не сделана]\n")
            return .failed
        }
        diskBusy = true
        defer { diskBusy = false }
        let disk = await store.diskPath
        guard FileManager.default.fileExists(atPath: disk.path)
        else {
            append("[Ghost: диска ещё нет, откатывать нечего]\n")
            return .noDisk
        }
        let backup = ghostBackupURL
        // Atomic clone off main; start() awaits this, so the
        // engine still never boots on a half-copied disk.
        // The old code deleted the previous backup first —
        // a failed clone destroyed it and left
        // ghostBackupReady pointing at a partial/missing
        // file, so the post-session offer rolled back to
        // garbage (or nothing).
        let result = await diskWork {
            () -> (error: String?, bytes: Int64,
                   fingerprint: UInt32?) in
            do {
                try Self.atomicClone(from: disk, to: backup,
                                     tmpPrefix: ".ghost-backup-")
            } catch {
                return (error.localizedDescription, 0, nil)
            }
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: backup.path)[.size]
                as? NSNumber)?.int64Value ?? 0
            return (nil, bytes,
                    Self.sampledFingerprint(of: backup))
        }
        if let error = result.error {
            ghostBackupReady = false
            ghostBackupBytes = 0
            ghostBackupFingerprint = nil
            persistGhostState()
            append("[Ghost: не удалось сохранить диск: \(error)]\n")
            return .failed
        }
        ghostBackupReady = true
        ghostBackupBytes = result.bytes
        ghostBackupFingerprint = result.fingerprint
        // Arm on disk before the guest boots: from here a
        // kill at any point (mid-session, at the alert)
        // re-offers the rollback on next launch instead
        // of orphaning the backup.
        persistGhostState()
        append("[Ghost-сессия: диск сохранён, после выключения предложу откат]\n")
        return .ready
    }

    func ghostRollback() async {
        guard guestStoppedForDisk, ghostBackupReady,
              !startInProgress, !diskBusy else { return }
        diskBusy = true
        defer { diskBusy = false }
        let disk = await store.diskPath
        let backup = ghostBackupURL
        // Integrity gate before anything destructive, same
        // as restoreSnapshot: exact size + sampled CRC32C
        // recorded when the backup was armed. A truncated
        // or rotted backup must never replace a live disk;
        // the offer stays so the user can discard it.
        let expectedBytes = ghostBackupBytes
        let expectedFP = ghostBackupFingerprint
        let check = await diskWork { () -> (bytes: Int64, fp: UInt32?) in
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: backup.path)[.size]
                as? NSNumber)?.int64Value ?? -1
            return (bytes, Self.sampledFingerprint(of: backup))
        }
        if (expectedBytes > 0 && check.bytes != expectedBytes)
            || (expectedFP != nil && check.fp != expectedFP) {
            append("[Ghost: резервная копия повреждена. Диск не тронут.]\n")
            ghostRollbackPending = true
            return
        }
        // Atomic swap like restoreSnapshot: clone beside the
        // live disk, replace only when complete. The old
        // code deleted the live disk first — a failed clone
        // (ENOSPC on the copy fallback, kill mid-copy) left
        // no disk at all, only the backup to dig out by
        // hand, and the guest could not boot meanwhile.
        let error = await diskWork { () -> String? in
            do {
                try Self.atomicClone(from: backup, to: disk,
                                     tmpPrefix: ".ghost-restore-")
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        if let error {
            // Keep the backup (and the offer) on failure;
            // the live disk is untouched either way.
            append("[Ghost: ошибка отката: \(error). Диск не тронут, резервная копия сохранена.]\n")
            ghostRollbackPending = true
        } else {
            append("[Ghost: изменения сессии откачены]\n")
            ghostDiscardLocked()
        }
    }

    /// Public discard door: refused while any disk work
    /// holds the interlock. Unguarded, a discard tapped in
    /// ghostRollback's await window enqueued the backup
    /// removal BEFORE the rollback clone — the clone then
    /// deleted the live disk, found no backup, and both
    /// copies were gone.
    func ghostDiscard() {
        guard !diskBusy else { return }
        ghostDiscardLocked()
    }

    /// Caller holds diskBusy (rollback), just checked it
    /// (ghostDiscard/resetImage), or is the reboot exit
    /// (guest dead, removal only enqueued on the serial
    /// disk queue — ordered vs any later clone).
    private func ghostDiscardLocked() {
        // Deleting a multi-GB backup synchronously on main
        // hitched the UI; the serial disk queue also orders
        // this removal before any later ghost clone.
        let backup = ghostBackupURL
        diskQueue.async {
            try? FileManager.default.removeItem(at: backup)
        }
        ghostBackupReady = false
        ghostBackupBytes = 0
        ghostBackupFingerprint = nil
        ghostRollbackPending = false
        // Disarm on disk too, or the next launch would
        // resurrect an offer for a deleted backup (and
        // then honestly report it missing — noise the
        // user already decided away).
        persistGhostState()
    }

    // MARK: - Snapshots (disk copies; VM must be stopped)

    @discardableResult
    func makeSnapshot() async -> Bool {
        guard !startInProgress else { return false }
        return await makeSnapshot(named: nil, autoBackup: false)
    }

    /// Acquires the diskBusy interlock; used by the manual
    /// button and by auto-snapshot on start/stop (start runs
    /// with startInProgress set, hence no such guard here —
    /// diskBusy alone serializes against other disk work).
    @discardableResult
    private func makeSnapshot(named: String?,
                              autoBackup: Bool) async -> Bool {
        guard !diskBusy else { return false }
        diskBusy = true
        defer { diskBusy = false }
        return await makeSnapshotLocked(named: named,
                                        autoBackup: autoBackup)
    }

    /// Snapshot slot: APFS clone + preview of the last guest frame
    /// (the VNC framebuffer survives disconnect) + metadata.
    /// Preview is a 320px JPEG, tens of KB — the slot list reads
    /// like a photo timeline instead of identical timestamps.
    /// Caller must hold diskBusy (see makeSnapshot/restore/start
    /// paths); the clone + fingerprint + preview themselves run
    /// on diskQueue, never on main.
    @discardableResult
    private func makeSnapshotLocked(named: String?, autoBackup: Bool,
                              protecting protectedID: UUID? = nil) async -> Bool {
        // guestStoppedForDisk: .error included (disk copy after
        // a failed start is still useful, auto-snapshot before
        // a retry must not silently no-op), dying QEMU thread
        // excluded.
        guard guestStoppedForDisk else {
            append("Снапшот делается только при остановленной VM.\n")
            return false
        }
        let folder = await store.snapshotsFolder
        let disk = await store.diskPath
        guard FileManager.default.fileExists(atPath: disk.path) else {
            append("Диска ещё нет — сначала запусти Alpine.\n")
            return false
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let name = "snapshot-\(stamp)-\(UUID().uuidString.prefix(8)).img"
        let slotURL = folder.appendingPathComponent(name)
        let vnc = self.vnc
        // Everything heavy in one diskQueue pass: directory,
        // clone (full-copy fallback = gigabytes), preview
        // (framebuffer copy + thumbnail render + JPEG encode
        // + write), size, sampled fingerprint (768 KB read).
        let result = await diskWork {
            () -> (preview: String?, bytes: Int64,
                   fingerprint: UInt32?, error: String?) in
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: folder,
                                       withIntermediateDirectories: true)
                try Self.cloneFile(from: disk, to: slotURL)
            } catch {
                // A failed full-copy fallback leaves a
                // partial multi-GB slot behind; it is in
                // no list, so nothing would ever delete it.
                try? fm.removeItem(at: slotURL)
                return (nil, 0, nil, error.localizedDescription)
            }
            let preview = Self.saveSnapshotPreview(
                vnc: vnc, folder: folder, stamp: stamp)
            let bytes = (try? fm.attributesOfItem(atPath: disk.path)[.size]
                as? NSNumber)?.int64Value ?? 0
            // Fingerprint the clone itself, not the source: a
            // silently truncated clone is caught at restore time.
            let fp = Self.sampledFingerprint(of: slotURL)
            return (preview, bytes, fp, nil)
        }
        if let error = result.error {
            append("Ошибка снапшота: \(error)\n")
            return false
        }
        usage.recordAction()
        snapshots.append(Snapshot(
            name: named ?? "Снапшот \(snapshots.filter { !$0.autoBackup }.count + 1)",
            date: Date(), fileName: name,
            previewFileName: result.preview, diskBytes: result.bytes,
            profileName: config.profileDisplayName,
            autoBackup: autoBackup, fingerprint: result.fingerprint))
        if autoBackup { await pruneAutoBackups(protecting: protectedID) }
        // The clone is real either way, but the slot list lives
        // in UserDefaults: if encoding it failed, the slot
        // vanishes from the UI on the next app launch while
        // gigabytes stay on disk. Say so instead of a clean
        // «сохранён».
        let listed = saveSnapshots()
        append(autoBackup ? "Авто-бэкап перед откатом сохранён.\n"
                          : "Снапшот сохранён.\n")
        if !listed {
            append("Список снапшотов не записался: после перезапуска приложения этот слот не будет виден.\n")
        }
        return true
    }

    /// diskQueue only (nonisolated): makeImage copies the
    /// framebuffer under the VNC lock, safe from any thread.
    private nonisolated static func saveSnapshotPreview(
        vnc: VNCClient, folder: URL, stamp: Int) -> String? {
        guard let cg = vnc.makeImage() else { return nil }
        let full = UIImage(cgImage: cg)
        let targetW: CGFloat = 320
        let name = "preview-\(stamp)-\(UUID().uuidString.prefix(8)).jpg"
        let image: UIImage
        if full.size.width > targetW {
            let scale = targetW / full.size.width
            let size = CGSize(width: targetW,
                              height: full.size.height * scale)
            image = UIGraphicsImageRenderer(size: size).image { _ in
                full.draw(in: CGRect(origin: .zero, size: size))
            }
        } else {
            image = full
        }
        guard let data = image.jpegData(compressionQuality: 0.7),
              (try? data.write(to: folder.appendingPathComponent(name))) != nil
        else { return nil }
        return name
    }

    func snapshotPreviewURL(_ snap: Snapshot) async -> URL? {
        guard let preview = snap.previewFileName,
              Self.isPlainFileName(preview) else { return nil }
        let url = await store.snapshotsFolder.appendingPathComponent(preview)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// COMBO "restore with safety net": restoring first clones the
    /// current disk into an auto-backup slot, so a wrong restore
    /// is itself undoable. Classic VM apps restore destructively.
    @discardableResult
    func restoreSnapshot(_ snap: Snapshot) async -> Bool {
        guard guestStoppedForDisk, !startInProgress, !diskBusy else {
            append("Откат — только при остановленной VM.\n")
            return false
        }
        guard Self.isPlainFileName(snap.fileName) else {
            append("Имя файла снапшота повреждено, откат отменён.\n")
            return false
        }
        diskBusy = true
        defer { diskBusy = false }
        let src = await store.snapshotsFolder.appendingPathComponent(snap.fileName)
        let disk = await store.diskPath
        guard FileManager.default.fileExists(atPath: src.path) else {
            append("Файл снапшота «\(snap.name)» не найден.\n")
            return false
        }
        // Integrity gate BEFORE anything destructive: exact size
        // (when recorded) + sampled CRC32C fingerprint. A
        // truncated/corrupt slot must never replace a live disk.
        // Reads run on diskQueue, not main.
        let check = await diskWork { () -> (bytes: Int64, fp: UInt32?) in
            let bytes = (try? FileManager.default
                .attributesOfItem(atPath: src.path)[.size]
                as? NSNumber)?.int64Value ?? -1
            return (bytes, Self.sampledFingerprint(of: src))
        }
        if snap.diskBytes > 0 && check.bytes != snap.diskBytes {
            append("Снапшот «\(snap.name)» повреждён: размер \(check.bytes) вместо \(snap.diskBytes). Откат отменён, текущий диск не тронут.\n")
            return false
        }
        if let expected = snap.fingerprint, check.fp != expected {
            append("Снапшот «\(snap.name)» не прошёл проверку целостности (CRC). Откат отменён, текущий диск не тронут.\n")
            return false
        }
        if FileManager.default.fileExists(atPath: disk.path) {
            let ok = await makeSnapshotLocked(
                named: "Перед откатом к «\(snap.name)»", autoBackup: true,
                protecting: snap.id)
            guard ok else {
                append("Откат отменён: не удалось сделать авто-бэкап.\n")
                return false
            }
        }
        // Atomic swap: clone to a temp file beside the disk and
        // replace only when the clone is complete. The old code
        // deleted the live disk first — a failed clone left no
        // disk at all (only the auto-backup slot to dig out).
        let error = await diskWork { () -> String? in
            do {
                try Self.atomicClone(from: src, to: disk,
                                     tmpPrefix: ".restore-")
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        if let error {
            append("Ошибка отката: \(error). Текущий диск не тронут.\n")
            return false
        }
        append("Откачено к «\(snap.name)». Текущее состояние сохранено авто-бэкапом.\n")
        return true
    }

    @discardableResult
    func toggleSnapshotLock(_ snap: Snapshot) -> Bool {
        guard let i = snapshots.firstIndex(where: { $0.id == snap.id })
        else { return false }
        snapshots[i].locked.toggle()
        return saveSnapshots()
    }

    @discardableResult
    func renameSnapshot(_ snap: Snapshot, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let i = snapshots.firstIndex(where: { $0.id == snap.id })
        else { return false }
        snapshots[i].name = trimmed
        return saveSnapshots()
    }

    @discardableResult
    func deleteSnapshot(_ snap: Snapshot) async -> Bool {
        // Same interlock as restore/start: deleting the slot
        // a restore is about to clone (its steps await between
        // enqueues, so the serial queue alone does not order
        // this) killed the restore target mid-flight. Claim
        // diskBusy for the removal too, so a restore/start
        // cannot begin beside it.
        guard !diskBusy, !startInProgress else {
            append("Дождись окончания работы с диском.\n")
            return false
        }
        diskBusy = true
        defer { diskBusy = false }
        // Check the live slot, not the caller's possibly stale copy.
        let locked = snapshots.first(where: { $0.id == snap.id })?.locked
            ?? snap.locked
        guard !locked else {
            append("Снапшот «\(snap.name)» заблокирован от удаления.\n")
            return false
        }
        guard Self.isPlainFileName(snap.fileName) else {
            append("Имя файла снапшота повреждено, удаление отменено.\n")
            return false
        }
        let folder = await store.snapshotsFolder
        let slotURL = folder.appendingPathComponent(snap.fileName)
        let previewURL = snap.previewFileName.flatMap {
            Self.isPlainFileName($0)
                ? folder.appendingPathComponent($0) : nil
        }
        // Judge by the file, not the list: removal used to be
        // `try?` and success meant «metadata gone», so a failed
        // removeItem reported «удалён» while the multi-GB slot
        // stayed orphaned — the list is rebuilt from
        // UserDefaults only, nothing would ever reclaim it.
        // Metadata is dropped only once the slot is actually
        // gone (already-missing counts as gone); on failure the
        // entry stays so the user can retry.
        let failure = await diskWork { () -> String? in
            let fm = FileManager.default
            if fm.fileExists(atPath: slotURL.path) {
                do { try fm.removeItem(at: slotURL) }
                catch { return error.localizedDescription }
            }
            if let previewURL,
               fm.fileExists(atPath: previewURL.path) {
                try? fm.removeItem(at: previewURL)
            }
            return fm.fileExists(atPath: slotURL.path)
                ? "файл слота остался на диске" : nil
        }
        if let failure {
            append("Снапшот «\(snap.name)» не удалён: \(failure). Запись сохранена, можно повторить.\n")
            return false
        }
        snapshots.removeAll { $0.id == snap.id }
        saveSnapshots()
        return true
    }

    /// Keep only the newest N unlocked auto-backups (wide
    /// setting, default 3); locked/manual slots are untouched.
    private func pruneAutoBackups(protecting protectedID: UUID? = nil) async {
        let keep = max(1, config.autoSnapshotKeep)
        // Never prune the snapshot a restore is about to read:
        // restoring an old auto-backup first creates a new one,
        // and pruning to `keep` would delete the restore target.
        let autos = snapshots.filter {
            $0.autoBackup && !$0.locked && $0.id != protectedID
        }
            .sorted { $0.date > $1.date }
        guard autos.count > keep else { return }
        let folder = await store.snapshotsFolder
        let doomed = Array(autos.dropFirst(keep))
        // Same honesty as deleteSnapshot: metadata of a slot
        // whose file survived removal stays, so the next prune
        // retries it instead of orphaning gigabytes invisibly.
        let removedIDs = await diskWork { () -> Set<UUID> in
            let fm = FileManager.default
            var removed: Set<UUID> = []
            for old in doomed {
                guard Self.isPlainFileName(old.fileName) else { continue }
                let slot = folder.appendingPathComponent(old.fileName)
                if fm.fileExists(atPath: slot.path) {
                    do { try fm.removeItem(at: slot) }
                    catch { continue }
                }
                if fm.fileExists(atPath: slot.path) { continue }
                if let preview = old.previewFileName,
                   Self.isPlainFileName(preview) {
                    try? fm.removeItem(
                        at: folder.appendingPathComponent(preview))
                }
                removed.insert(old.id)
            }
            return removed
        }
        if removedIDs.count < doomed.count {
            append("Старые авто-бэкапы удалились не все: \(doomed.count - removedIDs.count) слот(ов) осталось, повторю при следующем бэкапе.\n")
        }
        snapshots.removeAll { removedIDs.contains($0.id) }
    }

    // MARK: - Wide settings: own profile + export/import JSON

    /// Save the current detailed setup as the user's own profile.
    /// It survives applying presets and app restarts.
    @discardableResult
    func saveCurrentAsCustomProfile(name: String) -> Bool {
        var saved = config
        saved.customProfileName = name
        saved.profile = .custom
        saved.sanitize()
        customProfile = saved
        let persisted: Bool
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: customProfileKey)
            persisted = true
        } else {
            persisted = false
        }
        normalizingConfig = true
        config.customProfileName = saved.customProfileName
        config.profile = .custom
        normalizingConfig = false
        scheduleSaveConfig()
        append(persisted
            ? "[Профиль «\(saved.customProfileName)» сохранён]\n"
            : "[Профиль «\(saved.customProfileName)» не записался: после перезапуска приложения его не будет.]\n")
        return persisted
    }

    /// One door for every profile apply (settings cards,
    /// command palette, assistant, onboarding, GPU-games
    /// button via adjust). Returns the honest status and
    /// logs it: while the guest runs only the live half
    /// (FPS/governor/thermal/clipboard/…) takes effect now,
    /// launch-bound fields wait for the next launch — which
    /// means an app restart, one qemu_init per process.
    /// During download/JIT-wait the plan is not captured
    /// yet, so the profile really does join this launch.
    @discardableResult
    func applyProfile(_ p: Profile,
                      adjust: ((inout VMConfig) -> Void)? = nil)
        -> String {
        if p == .custom, adjust == nil {
            return applyCustomProfile()
        }
        var cfg = config
        cfg.apply(p)
        adjust?(&cfg)
        config = cfg
        let message = profileApplyMessage(
            name: config.profileDisplayName)
        append("[\(message)]\n")
        return message
    }

    private func profileApplyMessage(name: String) -> String {
        switch state {
        case .running, .booting:
            if profilePendingNextLaunch {
                let actual = launchedConfig ?? configAtLaunch
                let running = configAtLaunch?.profileDisplayName
                    ?? name
                let res = actual.map {
                    ": \($0.cpuCores) CPU, \($0.memoryMB) МБ"
                } ?? ""
                return "Профиль «\(name)» сохранён: FPS, тепло и губернатор уже действуют, а CPU, память, диск, JIT-кэш и остальные параметры запуска — только после перезапуска приложения и Linux. Сейчас работает «\(running)»\(res)."
            }
            return "Профиль «\(name)» применён: параметры запуска совпадают с работающим гостем, FPS, тепло и губернатор уже действуют."
        case .downloading, .waitingJIT:
            return "Профиль «\(name)» применён и подхватится этим запуском Linux: \(config.cpuCores) CPU, \(config.memoryMB) МБ."
        case .stopped, .error:
            if engineHasRun {
                return "Профиль «\(name)» применён: \(config.cpuCores) CPU, \(config.memoryMB) МБ. Движок уже отработал в этом процессе — Linux запустится с ним после перезапуска приложения."
            }
            return "Профиль «\(name)» применён: \(config.cpuCores) CPU, \(config.memoryMB) МБ."
        }
    }

    @discardableResult
    func applyCustomProfile() -> String {
        guard let saved = customProfile else {
            normalizingConfig = true
            config.profile = .custom
            normalizingConfig = false
            scheduleSaveConfig()
            let message = "Свой профиль ещё не сохранён: детальные настройки остались как есть."
            append("[\(message)]\n")
            return message
        }
        config = saved
        let message = profileApplyMessage(
            name: saved.customProfileName)
        append("[\(message)]\n")
        return message
    }

    @discardableResult
    func deleteCustomProfile() -> Bool {
        let existed = customProfile != nil
        customProfile = nil
        UserDefaults.standard.removeObject(forKey: customProfileKey)
        return existed
    }

    /// Whole wide setup as one small JSON file for share/Files.
    func exportProfileURL() -> URL? {
        let export = ProfileExport(
            name: config.profileDisplayName,
            exportedAt: Date(), config: config)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(export) else { return nil }
        return writeExport(data, name: "linovavm-profile.json")
    }

    /// Import a profile JSON (ProfileExport or bare VMConfig).
    /// Values are sanitized to survivable ranges; hardware
    /// graphics/sound experiments from a file are NOT enabled —
    /// those stay explicit local opt-ins.
    @discardableResult
    func importProfile(data: Data) -> String? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var imported: VMConfig?
        if let export = try? decoder.decode(ProfileExport.self, from: data),
           (export.kind == "linovavm-profile" || export.kind == "alpine-vm-profile"),
           export.version >= 1, export.version <= 1 {
            imported = export.config
        } else if let bare = try? decoder.decode(VMConfig.self, from: data),
                  Self.looksLikeBareConfig(data) {
            // VMConfig decodes *any* JSON object (all fields are
            // decodeIfPresent): a wrong-kind/version export would
            // otherwise silently import as factory defaults.
            imported = bare
        }
        guard var cfg = imported else { return nil }
        cfg.sanitize()
        cfg.graphicsMode = .software
        cfg.soundEnabled = false
        cfg.safeMode = false
        cfg.cpuOverride = nil
        cfg.jitCacheOverrideMB = nil
        cfg.displayOverrideWidth = nil
        cfg.displayOverrideHeight = nil
        cfg.cpuModelOverride = nil
        cfg.minimalDevices = false
        config = cfg
        // config didSet may relabel a mismatched preset to
        // «Своя»; report the name that actually took effect,
        // with the same live-vs-next-launch honesty as a
        // profile tap (import while running used to claim
        // the whole setup applied to the live guest).
        let message = "Импортирован. "
            + profileApplyMessage(name: config.profileDisplayName)
        append("[\(message)]\n")
        return message
    }

    private static func looksLikeBareConfig(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else { return false }
        if obj["kind"] != nil || obj["config"] != nil { return false }
        let known: Set<String> = [
            "profile", "cpuCores", "memoryMB", "diskGB", "enableNetwork",
            "enableGraphics", "vncPort", "sshPort", "jitCacheMB",
            "fpsLimit", "resolution", "governorAggressiveness",
        ]
        return !known.isDisjoint(with: obj.keys)
    }

    @discardableResult
    func resetImage() async -> Bool {
        // !diskBusy: resetting beside an in-flight restore
        // deleted pack+disk, then the restore clone quietly
        // resurrected the disk the user just erased.
        guard !imageBusy, !startInProgress, !diskBusy else {
            append("Дождись окончания загрузки образа или работы с диском.\n")
            return false
        }
        guard guestStoppedForDisk else {
            append("Сначала выключи Alpine, потом удаляй образ.\n")
            return false
        }
        // Claim imageBusy so start/install cannot begin
        // beside the deletion (start checks it at entry).
        imageBusy = true
        defer { imageBusy = false }
        do {
            try await store.deleteAll()
        } catch {
            append("Не удалось сбросить образ.\n")
            return false
        }
        // A pending ghost rollback would resurrect the
        // erased disk from its backup — disarm the offer.
        ghostDiscardLocked()
        consoleStore.clear()
        append("Образ и диск удалены. Следующий запуск скачает Alpine заново.\n")
        return true
    }

    private func append(_ text: String) {
        consoleStore.append(text)
    }

    private func resetBootProgress() {
        bootMilestones = []
        bootConsoleTail = ""
        clearFirstSetupLifecycle()
        // image, engine, kernel, OpenRC, login = 5; DHCP and
        // first VNC frame only when those subsystems are on.
        bootMilestoneTotal = 5
            + (config.enableNetwork ? 1 : 0)
            + (config.enableGraphics ? 1 : 0)
        bootProgress = 0
        bootStageText = "Этап 0 из \(bootMilestoneTotal): проверка образа Alpine"
    }

    private func markBootMilestone(_ id: String, _ title: String) {
        guard startInProgress || state == .downloading
                || state == .booting || state == .running,
              bootMilestoneTotal > 0,
              bootMilestones.insert(id).inserted else { return }
        if id == "kernel" {
            // Kernel reached, login not yet: count it (once
            // per launch — milestone insert guard above).
            // Two of these earn one wide-device attempt;
            // login resets the counter below.
            // Only minimal launches count: a wide attempt
            // reaching kernel must not earn the next wide
            // after a single minimal (cycle stays
            // 2 minimal -> 1 wide).
            if !UserDefaults.standard.bool(
                    forKey: "everProvenBoot"),
               launchedConfig?.minimalDevices == true {
                UserDefaults.standard.set(
                    UserDefaults.standard.integer(
                        forKey: "kernelNoLoginCount") + 1,
                    forKey: "kernelNoLoginCount")
            }
            // Engine+kernel proved: a later process death is
            // not a qemu_init crash (recovery must not arm
            // the ladder), and an already-deep ladder is
            // capped at step 2 — 256 MB/1 core made the TCI
            // first frame later, not likelier (1.5.40).
            UserDefaults.standard.set(
                "running-kernel", forKey: "vmLaunchStage")
            if JITManager.qemuInitCrashCount > 2 {
                UserDefaults.standard.set(
                    2, forKey: "qemuInitCrashCount")
                Stability.journal(
                    "kernel milestone: ladder capped at 2")
            }
            UserDefaults.standard.synchronize()
        }
        if id == "login" {
            UserDefaults.standard.set(0, forKey: "qemuInitCrashCount")
            UserDefaults.standard.removeObject(
                forKey: "lastQemuCrashMode")
            UserDefaults.standard.removeObject(
                forKey: "lastQemuCrashSignature")
            UserDefaults.standard.set(true,
                                      forKey: "lastLaunchProven")
            UserDefaults.standard.set(true,
                                      forKey: "everProvenBoot")
            UserDefaults.standard.set(
                0, forKey: "kernelNoLoginCount")
            jitLostAutoRetried = false
        }
        let done: Int = min(bootMilestones.count, bootMilestoneTotal)
        bootProgress = Double(done) / Double(bootMilestoneTotal)
        bootStageText = "Этап \(done) из \(bootMilestoneTotal): \(title)"
    }

    /// Real guest serial markers (verified in simulation log):
    /// udhcpc lease -> OpenRC starting -> Welcome/login. A tail
    /// buffer catches markers split across serial chunks. Host
    /// warnings also travel via onOutput, so kernel is only
    /// marked by guest markers, never by any output.
    private func noteGuestBootOutput(_ text: String) {
        noteXFCESetupOutput(text)
        guard state == .booting || state == .running,
              !bootMilestones.contains("login") else { return }
        // Only the last ~1 KB can contain a marker split
        // across chunks. The old (tail + text).suffix(1024)
        // copied the whole serial chunk (up to 64 KB from
        // Engine's batching) and grapheme-scanned it on main
        // for every chunk of the boot flood. Markers are
        // ASCII, so a byte tail decoded lossily is exact
        // where it matters.
        let tailBytes = Array(text.utf8.suffix(1024))
        bootConsoleTail = String(
            (bootConsoleTail + String(decoding: tailBytes,
                                      as: UTF8.self)).suffix(1024))
        let tail = bootConsoleTail + text
        if tail.contains("udhcpc:") || tail.contains("OpenRC")
            || tail.contains("Welcome to Alpine")
            || tail.contains("Linux version") {
            markBootMilestone("kernel",
                "Ядро Linux и initramfs работают")
        }
        if tail.contains("lease of ") {
            markBootMilestone("network", "Сеть получена по DHCP")
        }
        if tail.contains("is starting up Linux") {
            markBootMilestone("init", "Init/OpenRC запущен")
        }
        if tail.contains("Welcome to Alpine Linux")
            || tail.contains("login:") {
            markBootMilestone("kernel",
                "Ядро Linux и initramfs работают")
            markBootMilestone("init", "Init/OpenRC запущен")
            markBootMilestone("login",
                "Alpine готова ко входу, XFCE запускается")
            // A ladder step desired since a hot start was
            // held for a shell; login is the first moment
            // delivery can land (receipt+retry cover getty).
            if thermalPendingStep != nil {
                thermalSendAttempts = 0
                deliverThermalGuestCommand()
            }
            // A resolution desired since before login (hot
            // boot, fullscreen from launch) was held for a
            // serial shell; login is its first door.
            reassertDesiredResolution()
            // Graphical Linux is the product, not a bare
            // login: first setup used to run only from a
            // manual button, so a fresh guest sat at the
            // tty1 login forever (Gasan's 1.5.84 video).
            // Until an XFCE desktop frame is proven on
            // this phone, queue the install automatically
            // at every login; it is idempotent and reuses
            // the apk cache on the data partition.
            if config.enableGraphics, !pendingFirstSetup,
               !firstSetupRunning,
               !embeddedDesktopSeeded,
               !UserDefaults.standard.bool(
                   forKey: "xfceDesktopProven") {
                pendingFirstSetup = true
                if JITManager.tunnelState == "other-utun",
                   engineMode != .jit {
                    bootStatus = "Ставлю графический Linux (XFCE) автоматически…"
                } else {
                    bootStatus = "Ставлю графический Linux (XFCE) автоматически…"
                }
                Stability.journal("auto first setup queued at login")
            }
            if pendingFirstSetup {
                // Do not drop the queue on a pause refusal:
                // a tunnel death / backgrounding can land
                // between the guest printing login: and this
                // chunk being processed. retryPendingFirstSetup
                // on the resume doors launches it then.
                pendingFirstSetup = false
                if !runFirstSetup(), state == .running,
                   !shuttingDown {
                    pendingFirstSetup = true
                }
            }
        }
    }

    /// Hears SETUP_DONE after login, when the boot scanner
    /// has already stopped. The typed command line contains
    /// the marker as a suffix; only a line that is exactly
    /// SETUP_DONE (the echo of the command) counts.
    private func noteXFCESetupOutput(_ text: String) {
        // !shuttingDown: a marker landing in the poweroff
        // window must not arm the frame proof — the shutdown
        // repaint is not the desktop.
        guard xfceSetupListening, !shuttingDown,
              state == .booting || state == .running else { return }
        let tailBytes = Array(text.utf8.suffix(1024))
        xfceSetupTail = String(
            (xfceSetupTail + String(decoding: tailBytes,
                                    as: UTF8.self)).suffix(2048))
        let blob = xfceSetupTail + text
        let ready = blob.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces) == "SETUP_DONE"
        }
        guard ready else { return }
        xfceSetupListening = false
        xfceSetupTail = ""
        Stability.journal("xfce setup listener: SETUP_DONE")
        guard config.enableGraphics else {
            append("[XFCE установлена. Графика выключена, кадр не подтверждаю.]\n")
            return
        }
        awaitingXFCEFrame = true
        append("[XFCE установлена. Жду первый кадр рабочего стола.]\n")
        vnc.armNextPresentedFrame { [weak self] in
            Task { @MainActor in
                self?.confirmXFCEDesktopFrame()
            }
        }
        vnc.requestFullRefresh()
    }

    /// Guest DESKTOP_READY (xfwm4 alive, printed by
    /// local.d on every boot and split-echoed so tty echo
    /// cannot fake it): arm the next presented frame as
    /// the desktop proof that lifts the loading screen.
    private func noteDesktopReadyOutput(_ text: String) {
        guard config.enableGraphics, !shuttingDown,
              state == .booting || state == .running,
              !desktopFrameProvenThisLaunch else { return }
        desktopReadyTail = String(
            (desktopReadyTail + text).suffix(512))
        let ready = desktopReadyTail
            .split(whereSeparator: \.isNewline).contains {
                $0.trimmingCharacters(in: .whitespaces)
                    == "DESKTOP_READY"
            }
        guard ready else { return }
        desktopReadyTail = ""
        awaitingXFCEFrame = true
        Stability.journal("guest DESKTOP_READY, arming desktop frame")
        vnc.armNextPresentedFrame { [weak self] in
            Task { @MainActor in
                self?.confirmXFCEDesktopFrame()
            }
        }
        vnc.requestFullRefresh()
    }

    /// Next real VNC pixels after SETUP_DONE. The boot frame
    /// (often the console) is not this one.
    private func confirmXFCEDesktopFrame() {
        guard awaitingXFCEFrame, !shuttingDown else { return }
        awaitingXFCEFrame = false
        desktopFrameProvenThisLaunch = true
        UserDefaults.standard.set(true, forKey: "everProvenFirstFrame")
        UserDefaults.standard.set(true, forKey: "xfceDesktopProven")
        UserDefaults.standard.synchronize()
        Stability.journal("xfce desktop first frame confirmed")
        append("[Первый кадр XFCE на этом iPhone подтверждён.]\n")
    }

    /// Snapshot metadata comes from saved JSON: a fileName like
    /// "../alpine-disk.img" must never turn restore/delete into
    /// an operation outside the Snapshots folder.
    private static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("\\")
            && name != "." && name != ".."
    }

    /// Sampled CRC32C fingerprint: 256 KB windows at start,
    /// middle and end + the exact size, chained through the
    /// ARM crc32 instructions in the C++ core. Reads at most
    /// 768 KB regardless of disk size, so snapshot creation
    /// stays instant; catches truncation and gross corruption.
    /// Honest limit: damage outside the windows is not seen —
    /// this is a sanity gate, not a full-disk audit.
    private nonisolated static func sampledFingerprint(
        of url: URL) -> UInt32? {
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        var crc: UInt32 = 0
        var sizeLE = size.littleEndian
        withUnsafeBytes(of: &sizeLE) { raw in
            crc = core_crc32c(raw.baseAddress?
                .assumingMemoryBound(to: UInt8.self), raw.count, crc)
        }
        let window: UInt64 = 256 * 1024
        let starts: [UInt64] = size <= window
            ? [0]
            : [0, size / 2 - window / 2, size - window]
        for start in starts {
            guard (try? fh.seek(toOffset: start)) != nil,
                  let data = try? fh.read(upToCount: Int(window)),
                  !data.isEmpty else { return nil }
            data.withUnsafeBytes { raw in
                crc = core_crc32c(raw.baseAddress?
                    .assumingMemoryBound(to: UInt8.self),
                    raw.count, crc)
            }
        }
        return crc
    }

    /// Remove atomicClone temps a kill left beside the
    /// disk/backup (fallback copy can be gigabytes).
    /// Runs on diskQueue from start(), which already
    /// refused entry while diskBusy — no live clone can
    /// own a temp here.
    private func sweepDiskTemps() async {
        let dir = ghostBackupURL.deletingLastPathComponent()
        await diskWork {
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(
                atPath: dir.path)) ?? []
            for name in names
            where name.hasSuffix(".tmp")
                && (name.hasPrefix(".ghost-")
                    || name.hasPrefix(".restore-")) {
                try? fm.removeItem(
                    at: dir.appendingPathComponent(name))
            }
        }
    }

    /// Clone src over dst atomically: clone to a temp file
    /// beside dst (same volume, so APFS clone stays CoW
    /// and replaceItemAt is a rename), swap only when the
    /// clone is complete. Any failure leaves dst byte-for-
    /// byte untouched and removes the temp. Deleting dst
    /// first (the old ghost paths) turned a failed clone
    /// into a lost disk/backup.
    private nonisolated static func atomicClone(
        from src: URL, to dst: URL, tmpPrefix: String) throws {
        let fm = FileManager.default
        let tmp = dst.deletingLastPathComponent()
            .appendingPathComponent(
                "\(tmpPrefix)\(UUID().uuidString.prefix(8)).tmp")
        do {
            try cloneFile(from: src, to: tmp)
            if fm.fileExists(atPath: dst.path) {
                _ = try fm.replaceItemAt(dst, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: dst)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    /// APFS clone: snapshot/restore is copy-on-write, near-instant
    /// and takes no extra space until the disk diverges. Falls back
    /// to a plain copy on non-APFS volumes.
    private nonisolated static func cloneFile(
        from src: URL, to dst: URL) throws {
        let rc = copyfile(src.path, dst.path, nil,
                          copyfile_flags_t(COPYFILE_CLONE | COPYFILE_ALL))
        if rc != 0 {
            // A failed clone may leave a partial dst behind;
            // copyItem would then fail with "already exists".
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: src, to: dst)
        }
    }

    /// Settings sliders fire config didSet dozens of times per
    /// second; JSON-encoding + UserDefaults on every tick (plus a
    /// guest-shortcuts decode that used to live in didSet) froze
    /// scrolling. Coalesce to one save 400 ms after the last edit.
    private func scheduleSaveConfig() {
        saveConfigTask?.cancel()
        saveConfigTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self else { return }
            if let data = try? JSONEncoder().encode(self.config) {
                UserDefaults.standard.set(data, forKey: self.configKey)
            }
        }
    }

    @discardableResult
    private func saveSnapshots() -> Bool {
        guard let data = try? JSONEncoder().encode(snapshots)
        else { return false }
        UserDefaults.standard.set(data, forKey: snapshotsKey)
        return true
    }
}


/// Coalescing console buffer: serial chunks arrive many times per
/// second during boot; publishing each one redraws the terminal
/// Text (and scrolls) every time. Buffer and flush at most every
/// 200 ms; cap history at 16k chars — the terminal is
/// a log view, not an archive, and Text layout cost grows with it.
@MainActor
final class ConsoleStore: ObservableObject {
    @Published private(set) var text: String = ""
    private var textUTF8 = 0
    private var pending: String = ""
    private var pendingUTF8 = 0
    private var flushScheduled = false

    /// Last `bytes` UTF-8 bytes as a string. Byte-based on
    /// purpose: String.suffix(n) counts grapheme clusters,
    /// an O(n) Unicode scan of the whole flood buffer on
    /// main per trim. A scalar split at the cut decodes to
    /// one replacement char in a log view — acceptable.
    private static func byteTail(_ s: String, _ bytes: Int) -> String {
        String(decoding: s.utf8.suffix(bytes), as: UTF8.self)
    }

    func append(_ chunk: String) {
        if pending.isEmpty { pending.reserveCapacity(8192) }
        pending += chunk
        pendingUTF8 += chunk.utf8.count
        // Amortized trim: cutting to 32k on every chunk past
        // the cap copied 32 KB per 8 KB of guest flood.
        // Trim only at 2x the cap, back to the cap.
        if pendingUTF8 > 64_000 {
            pending = Self.byteTail(pending, 32_000)
            pendingUTF8 = pending.utf8.count
        }
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 200_000_000)
            self?.flush()
        }
    }

    func clear() {
        pending = ""
        pendingUTF8 = 0
        text = ""
        textUTF8 = 0
    }

    private func flush() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        text += pending
        textUTF8 += pendingUTF8
        pending = ""
        pendingUTF8 = 0
        // Same amortization: trim only when history doubles
        // past the kept window, not every 200 ms flush
        // during a flood. Byte counts, no grapheme scan.
        if textUTF8 > 32_000 {
            text = Self.byteTail(text, 16_000)
            textUTF8 = text.utf8.count
        }
    }
}
