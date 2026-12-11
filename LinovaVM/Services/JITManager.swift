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

    /// Fail-closed: only a known source/gpu engine can JIT.
    /// "unknown" (CI did not stamp) must not promise JIT.
    /// Computed, not cached: the debugger can attach after the
    /// app opens (StikDebug waits for the VM start breakpoint).
    static var isAvailable: Bool {
        (engineKind == "source" || engineKind == "gpu")
            && isDebuggerAttachedNow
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

    /// Which QEMU engine CI bundled (engine-kind.txt, written by
    /// the workflow). "extract" = UTM SE TCI engine: it has no
    /// JIT at all, no script can enable it. Say so plainly
    /// instead of sending the user through StikDebug steps.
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
        return "движок \(engineKind), P_TRACED=\(isDebuggerAttachedNow ? "да" : "нет"), CS_DEBUGGED=\(isDebuggerAttached ? "да" : "нет"), LiveContainer=\(isLiveContainer ? "да" : "нет"), iOS \(v.majorVersion).\(v.minorVersion), скрипт приложению не виден (нужен legacy.js)"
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
        let facts = "движок \(field("engine") ?? "?"), P_TRACED=\(traced ?? "?"), CS_DEBUGGED=\(field("csDebugged") ?? "?"), \(tb), ядер \(field("cores") ?? "?"), RAM \(field("ramMB") ?? "?") МБ"
        if traced == "true" {
            return "Вылет внутри qemu_init, хотя отладчик БЫЛ подключён (\(facts)). Значит дело не в отсутствии JIT: legacy.js не обработал brk — выбран universal.js/нет скрипта, либо LocalDevVPN был выключен или заменён другим VPN (туннель StikDebug мёртв, а P_TRACED остался). Имя скрипта приложению не видно. Выключи другой VPN, включи LocalDevVPN, проверь в LiveContainer для LinovaVM: Launch with JIT + legacy.js, затем «Запуск»."
        }
        if traced == "false" {
            return "Вылет внутри qemu_init без отладчика (\(facts)): StikDebug отвалился между проверкой JIT и стартом движка. Включи LocalDevVPN + StikDebug (legacy.js) и нажми «Запуск»."
        }
        return "Вылет при запуске движка (\(facts); стадия: \(stage)). Проверь LocalDevVPN + StikDebug legacy.js (не universal.js)."
    }

    static var statusText: String {
        if engineKind == "extract" {
            return "В этой сборке движок UTM SE без JIT (план Б): Linux работает медленно, скрипты не помогут. Нужна сборка с движком из исходников (план А)."
        }
        if engineKind != "source" && engineKind != "gpu" {
            return "Вид движка не определён (CI не поставил штамп): JIT не обещаем. Нужна сборка плана А."
        }
        if isAvailable {
            return "Отладчик подключён сейчас — JIT должен работать (iOS 26/27: нужен legacy.js, не universal.js)"
        }
        if isLiveContainer {
            return "JIT выключен — на iOS 26/27 Linux без StikDebug+legacy.js не запустится (source-движок требует отладчик при старте VM). одного Launch with JIT мало, нужен скрипт. LiveContainer: Settings → JIT → enabler StikDebug; долгое нажатие LinovaVM → Settings → Launch with JIT вкл → JIT Launch Script → Select → legacy.js из On My iPhone → StikDebug → scripts (НЕ universal.js: движок QEMU UTM говорит на legacy-протоколе). В StikDebug включи Silent Audio и Always Run Scripts, LocalDevVPN подключён, затем Run LinovaVM из LiveContainer, включи Use LiveContainer Bundle ID в настройках гостя, StikDebug и LocalDevVPN не закрывай до загрузки гостя (скрипт ждёт нажатия «Запуск» VM). JIT для самого LiveContainer заранее не включай."
        }
        return "JIT выключен — на iOS 26/27 Linux без StikDebug+legacy.js не запустится: запусти через StikDebug с назначенным legacy.js (не universal.js), LocalDevVPN включён. SideStore Enable JIT на TXM не работает."
    }
}
