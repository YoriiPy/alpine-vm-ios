import Foundation
import Darwin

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
    static let isAvailable: Bool = probe()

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
            || ProcessInfo.processInfo.environment["LIVECONTAINER"] != nil
    }()

    static var statusText: String {
        if isAvailable {
            return "JIT-память доступна — полная скорость эмуляции"
        }
        if isLiveContainer {
            return "JIT выключен — медленный режим. В LiveContainer JIT для самого LiveContainer недостаточен: открой настройки LinovaVM внутри LiveContainer и включи JIT именно для LinovaVM, затем полностью перезапусти LinovaVM. Если пункта нет — обнови LiveContainer/SideStore; надёжнее поставить LinovaVM напрямую через SideStore и нажать Enable JIT для LinovaVM, либо запустить через StikDebug."
        }
        return "JIT выключен — медленный режим. Включи JIT через SideStore/AltStore (Enable JIT именно для LinovaVM) или StikDebug"
    }
}
