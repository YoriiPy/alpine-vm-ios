import Foundation
import Darwin

@_silgen_name("csops")
private func csops(_ pid: pid_t, _ ops: UInt32,
                   _ useraddr: UnsafeMutableRawPointer,
                   _ usersize: Int) -> Int32

/// Detects whether JIT is actually available to this process.
///
/// iOS forbids generating executable code unless JIT is enabled from
/// outside: AltStore/SideStore "Enable JIT" (debugger attach),
/// StikDebug, or TrollStore entitlements. The QEMU engine we bundle
/// comes from UTM's fork, which uses MAP_JIT when permitted and
/// falls back to slow interpretation when it is not. This manager
/// probes the real capability so the UI can tell the truth instead
/// of promising speed it cannot deliver.
enum JITManager {
    /// Cached: JIT availability cannot change inside a running
    /// process (it is decided by the debugger/entitlements at
    /// launch), so probing once is enough. Before this, every
    /// SwiftUI body evaluation did an mmap+munmap syscall pair.
    /// TXM devices (iPhone 16 / A18, iOS 26/27): MAP_JIT probe
    /// alone is a false negative. UTM's QEMU allocator uses the
    /// legacy StikDebug protocol (brk #0x69, legacy.js), not a
    /// plain MAP_JIT allocation, so a debugger-attached process
    /// counts as JIT-capable here; QEMU proves execution itself.
    static let isDebuggerAttached: Bool = {
        var flags: UInt32 = 0
        let CS_OPS_STATUS: UInt32 = 0
        let CS_DEBUGGED: UInt32 = 0x10000000
        let rc = csops(getpid(), CS_OPS_STATUS, &flags,
                       MemoryLayout<UInt32>.size)
        return rc == 0 && (flags & CS_DEBUGGED) != 0
    }()

    /// Debugger attached RIGHT NOW (P_TRACED), the same gate QEMU
    /// checks when allocating the code cache. CS_DEBUGGED stays
    /// set after detach and must not open the gate alone.
    static var isDebuggerAttachedNow: Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        return sysctl(&mib, 4, &info, &size, nil, 0) == 0
            && (info.kp_proc.p_flag & 0x800) != 0 // P_TRACED
    }

    /// LocalDevVPN tunnel liveness via interfaces (API check
    /// Gasan suggested): P_TRACED survives a dead tunnel, but
    /// the utun interface does not. LocalDevVPN defaults:
    /// Tunnel IP 10.7.1.1, Device IP 10.7.0.1 — any 10.7.*
    /// address on a utun means its tunnel is up. Returns the
    /// address, "other-utun" (some VPN, maybe custom tunnel
    /// IP), or nil (no VPN tunnel at all = LocalDevVPN off).
    static var tunnelState: String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else {
            return "unknown"
        }
        defer { freeifaddrs(head) }
        var sawUtun = false
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cur {
            cur = ifa.pointee.ifa_next
            let name = String(cString: ifa.pointee.ifa_name)
            guard name.hasPrefix("utun"),
                  let addr = ifa.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            sawUtun = true
            var sin = UnsafeRawPointer(addr)
                .load(as: sockaddr_in.self)
            var buf = [CChar](repeating: 0, count: 64)
            inet_ntop(AF_INET, &sin.sin_addr, &buf,
                      socklen_t(buf.count))
            let ip = String(cString: buf)
            if ip.hasPrefix("10.7.") { return ip }
        }
        return sawUtun ? "other-utun" : "none"
    }

    /// Consecutive qemu_init crashes (reset on first success):
    /// drives the auto safe engine mode (smaller tb, 1 core).
    static var qemuInitCrashCount: Int {
        UserDefaults.standard.integer(forKey: "qemuInitCrashCount")
    }

    /// Fail-closed: only a known source/gpu engine can JIT.
    /// "unknown" (CI did not stamp) must not promise JIT.
    /// Computed, not cached: the debugger can attach after the
    /// app opens (StikDebug waits for the VM start breakpoint).
    /// Dual-engine IPA (1.4.2): the linked framework is the
    /// JIT QEMU, a second renamed framework
    /// (qemu-tci-aarch64-softmmu) is the TCI interpreter,
    /// dlopen'ed only for a no-JIT launch. "dual" is what CI
    /// stamps for a source build; "source"/"gpu" are older
    /// single-engine stamps, "extract" is TCI-only.
    static var hasJITEngine: Bool {
        engineKind == "dual" || engineKind == "source"
            || engineKind == "gpu"
    }

    /// TCI framework actually present in the bundle (not just
    /// promised by the stamp): a cache/CI mixup must degrade
    /// to the JIT-wait screen, never to a dlopen crash.
    static var tciEngineURL: URL? {
        let rel = "qemu-tci-aarch64-softmmu.framework/"
            + "qemu-tci-aarch64-softmmu"
        var bases: [URL] = []
        if let u = Bundle.main.privateFrameworksURL { bases.append(u) }
        bases.append(Bundle.main.bundleURL
            .appendingPathComponent("Frameworks"))
        if let exe = Bundle.main.executableURL {
            bases.append(exe.deletingLastPathComponent()
                .appendingPathComponent("Frameworks"))
        }
        for base in bases {
            let url = base.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    static var hasTCIEngine: Bool {
        engineKind == "extract" || tciEngineURL != nil
    }

    static var isAvailable: Bool {
        hasJITEngine && isDebuggerAttachedNow
    }

    /// Host page size: the TCG code cache is page-aligned by QEMU;
    /// probing with a sub-page size could succeed where a real
    /// tb-size allocation would fail, so probe a full page.
    static let pageSize = max(4096, Int(sysconf(_SC_PAGESIZE)))

    private static func probe() -> Bool {
        // Try to allocate JIT memory the same way QEMU's TCG does.
        // Allocation success is necessary, not sufficient: on newer
        // iOS the debugger/TXM path also decides whether generated
        // code may execute, which only QEMU itself can prove. The
        // UI wording therefore says "JIT memory available", and
        // docs/JIT.md documents the activation check on device.
        let size = pageSize
        let ptr = mmap(nil, size,
                       PROT_READ | PROT_WRITE | PROT_EXEC,
                       MAP_PRIVATE | MAP_ANONYMOUS | MAP_JIT,
                       -1, 0)
        if ptr == MAP_FAILED { return false }
        munmap(ptr, size)
        return true
    }

    /// Heuristic: guest app inside LiveContainer. The bundle then
    /// lives under LiveContainer's container, not its own .app.
    static let isLiveContainer: Bool = {
        let path: String = Bundle.main.bundleURL.path
        return path.contains("LiveContainer")
            || ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil
    }()

    /// Which QEMU engine(s) CI bundled (engine-kind.txt).
    /// "dual" = JIT engine linked + TCI interpreter framework
    /// for no-JIT launches. "extract" = UTM SE TCI only: no
    /// JIT at all, no script can enable it. "source"/"gpu" =
    /// older JIT-only stamps. Say so plainly instead of
    /// sending the user through StikDebug steps.
    static let engineKind: String = {
        guard let url = Bundle.main.url(forResource: "engine-kind",
                                        withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "unknown" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    /// One-line facts for the error screen/journal. The script
    /// name (legacy.js vs universal.js) is NOT visible from
    /// inside the process — only P_TRACED/CS_DEBUGGED are.
    /// P_TRACED alone is necessary, not sufficient: it stays
    /// set when LocalDevVPN is replaced by another VPN, while
    /// the StikDebug tunnel that must answer the legacy brk
    /// is already dead. That is exactly the Germany-VPN
    /// download crash: gate saw a debugger, qemu_init died.
    static var diagnosticText: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "движок \(engineKind), P_TRACED=\(isDebuggerAttachedNow ? "да" : "нет"), CS_DEBUGGED=\(isDebuggerAttached ? "да" : "нет"), туннель LocalDevVPN=\(tunnelState), LiveContainer=\(isLiveContainer ? "да" : "нет"), iOS \(v.majorVersion).\(v.minorVersion), скрипт приложению не виден (legacy.js предпочтителен, universal.js движок теперь тоже понимает)"
    }

    /// Precise crash reason from the persisted launch stage,
    /// instead of guessing "JIT не подключён" when the stage
    /// itself proves a debugger was attached.
    static func crashExplanation(stage: String) -> String {
        func field(_ key: String) -> String? {
            for part in stage.split(separator: " ") {
                if part.hasPrefix(key + "=") {
                    return String(part.dropFirst(key.count + 1))
                }
            }
            return nil
        }
        let traced = field("pTraced") ?? field("debuggerNow")
        let tb = field("accel") ?? "tb-size не записан (старая сборка)"
        let tunnel = field("tunnel") ?? "не записан"
        let facts = "движок \(field("engine") ?? "?"), P_TRACED=\(traced ?? "?"), CS_DEBUGGED=\(field("csDebugged") ?? "?"), туннель=\(tunnel), \(tb), ядер \(field("cores") ?? "?"), RAM \(field("ramMB") ?? "?") МБ, попытка \(field("attempt") ?? "1")"
        if traced == "true" {
            let tunnelHint = tunnel == "none"
                ? "Туннеля LocalDevVPN в момент старта НЕ было (нет utun) — он был выключен, brk отвечать было некому."
                : "Туннель был (\(tunnel)): движок говорит legacy brk #0x69 и сам переходит на universal brk #0xf00d, если universal.js отклонил первый, поэтому дело вероятнее не в выборе скрипта, а в том, что скрипт не запустился/не дожил до нажатия «Продолжить» (Silent Audio и Always Run Scripts в StikDebug, скрипт выбран в LiveContainer, Use LiveContainer Bundle ID включён)."
            return "Вылет внутри qemu_init, хотя отладчик БЫЛ подключён (\(facts)). \(tunnelHint) Имя скрипта приложению не видно. Следующий запуск сам пойдёт по лестнице восстановления (ступень \(min(3, Int(field("attempt") ?? "1") ?? 1)) из 3: tb-size и устройства урезаются сильнее с каждым вылетом, профиль не трогается). Проверь: другой VPN выключен, LocalDevVPN включён, в LiveContainer для LinovaVM Launch with JIT + legacy.js (или universal.js) + Use LiveContainer Bundle ID, в StikDebug Silent Audio и Always Run Scripts, затем сразу «Запуск» без долгой паузы."
        }
        if field("mode") == "tci" {
            return "Вылет внутри qemu_init на TCI-движке без JIT (\(facts)): интерпретатору отладчик не нужен, дело не в StikDebug. Следующий запуск сам урежет план ещё сильнее; если повторяется — включи JIT (LocalDevVPN + StikDebug legacy.js) для запуска на JIT-движке."
        }
        if traced == "false" {
            return "Вылет внутри qemu_init без отладчика (\(facts)): StikDebug отвалился между проверкой JIT и стартом движка. Включи LocalDevVPN + StikDebug (legacy.js) и нажми «Запуск»."
        }
        return "Вылет при запуске движка (\(facts); стадия: \(stage)). Проверь LocalDevVPN + StikDebug legacy.js (не universal.js)."
    }

    /// Debugger AND tunnel both live right now: the only state
    /// in which the TXM source engine may enter qemu_init.
    static var isReadyNow: Bool {
        if engineKind == "extract" { return true }
        return hasJITEngine && isDebuggerAttachedNow
            && tunnelState != "none"
    }

    /// Can this build honestly run without JIT? Dual/extract
    /// carry the TCI interpreter: yes, slowly, on any iOS
    /// including 26/27 TXM — TCI generates no executable code,
    /// so no debugger preparation is needed. A JIT-only
    /// source build on iOS 26/27 cannot (first TB dies in
    /// qemu_init); on iOS < 26 it can fall back.
    static var canRunWithoutJIT: Bool {
        if hasTCIEngine { return true }
        if #available(iOS 26.0, *) { return false }
        return hasJITEngine
    }

    static var noJITExplanation: String {
        canRunWithoutJIT
            ? "Без JIT запускается второй движок — интерпретатор TCI: Linux работает, но в разы медленнее, загрузка может занять несколько минут. Включи JIT (LocalDevVPN + StikDebug legacy.js) для полной скорости."
            : "В этой сборке нет TCI-движка, а JIT-движок без отладчика на iOS 26/27 не запустится. Не включай JIT вручную для LiveContainer в StikDebug — в LiveContainer открой настройки LinovaVM, Launch with JIT + legacy.js (universal.js тоже поддерживается), Use LiveContainer Bundle ID, затем Run LinovaVM из LiveContainer. LocalDevVPN включён, другой VPN выключен."
    }

    static var statusText: String {
        if engineKind == "extract" {
            return "В этой сборке только TCI-движок UTM SE без JIT (план Б): Linux работает медленно, скрипты не помогут. Нужна двухдвижковая сборка."
        }
        if !hasJITEngine {
            return "Вид движка не определён (CI не поставил штамп): JIT не обещаем. Нужна двухдвижковая сборка."
        }
        if isAvailable {
            return "Отладчик подключён сейчас — запуск пойдёт на JIT-движке с полной скоростью (legacy.js предпочтителен, universal.js тоже поддерживается). Без JIT тот же запуск сам уйдёт на медленный TCI-движок."
        }
        if isLiveContainer {
            return "JIT выключен — Linux запустится на медленном TCI-движке без StikDebug; для полной скорости нужен JIT. LiveContainer-порядок для JIT: одного Launch with JIT мало, нужен скрипт. LiveContainer: Settings → JIT → enabler StikDebug; долгое нажатие LinovaVM → Settings → Launch with JIT вкл → JIT Launch Script → Select → legacy.js из On My iPhone → StikDebug → scripts (НЕ universal.js: движок QEMU UTM говорит на legacy-протоколе). В StikDebug включи Silent Audio и Always Run Scripts, LocalDevVPN подключён, затем Run LinovaVM из LiveContainer, включи Use LiveContainer Bundle ID в настройках гостя, StikDebug и LocalDevVPN не закрывай до загрузки гостя (скрипт ждёт нажатия «Запуск» VM). JIT для самого LiveContainer заранее не включай."
        }
        return "JIT выключен — Linux запустится на медленном TCI-движке; для полной скорости запусти через StikDebug с назначенным legacy.js (не universal.js), LocalDevVPN включён. SideStore Enable JIT на TXM не работает."
    }
}
