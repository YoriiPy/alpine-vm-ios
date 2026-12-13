import Foundation
import Darwin

/// Anchor symbol in OUR image for dladdr guest-bundle
/// detection inside LiveContainer (see guestBundleURL).
@_cdecl("linova_guest_anchor")
private func linovaGuestAnchor() {}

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
    static var isDebuggerAttached: Bool {
        var flags: UInt32 = 0
        let CS_OPS_STATUS: UInt32 = 0
        let CS_DEBUGGED: UInt32 = 0x10000000
        let rc = csops(getpid(), CS_OPS_STATUS, &flags,
                       MemoryLayout<UInt32>.size)
        return rc == 0 && (flags & CS_DEBUGGED) != 0
    }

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
    /// address, "other-utun" (foreign VPN — never counts as
    /// ready JIT), or "none" (LocalDevVPN off).
    /// Tunnel freshness (Grok root-cause report 2026-12-12):
    /// after LocalDevVPN off -> foreign VPN -> LocalDevVPN on,
    /// the 10.7.* utun can exist while StikDebug's debugserver
    /// path through it is not yet answering. P_TRACED + prefix
    /// alone waved that half-alive state into qemu_init.
    /// Track continuous identity: same 10.7.* address seen
    /// without interruption; any change resets the clock.
    private static let tunnelLock = NSLock()
    private static var tunnelIdentity = ""
    private static var tunnelSince: UInt64 = 0
    private static var tunnelLastSeen: UInt64 = 0
    static var tunnelAgeSeconds: Double {
        _ = tunnelState // refresh identity/clock
        return tunnelAgeLocked
    }

    /// Age of the last noted identity, no new interface
    /// walk: TunnelMonitor.snapshot pairs it with the
    /// state from the same walk.
    static var tunnelAgeLocked: Double {
        tunnelLock.lock(); defer { tunnelLock.unlock() }
        guard tunnelIdentity.contains(LaunchConstants.tunnelPrefix), tunnelSince > 0
        else { return 0 }
        return Double(DispatchTime.now().uptimeNanoseconds
            &- tunnelSince) / 1_000_000_000
    }
    private static func noteTunnel(_ state: String,
                                   identity: String? = nil) -> String {
        tunnelLock.lock(); defer { tunnelLock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        let id = identity ?? state
        // Gap in observation (background/frozen app) breaks
        // continuity: same IP after a swap is a NEW tunnel,
        // age must restart or freshness gate is theatre.
        // Threshold must exceed the slowest legitimate poll
        // (2 s, see startJITMonitor): the old 1 s limit fired
        // on every poll, age restarted from 0 each time and
        // never reached the 2.5 s freshness gate.
        let gap = tunnelLastSeen > 0
            && now &- tunnelLastSeen
                > LaunchConstants.tunnelObservationGapNs
        if id != tunnelIdentity || gap {
            tunnelIdentity = id
            tunnelSince = now
        }
        tunnelLastSeen = now
        return state
    }

    static var tunnelState: String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else {
            return noteTunnel("unknown")
        }
        defer { freeifaddrs(head) }
        var sawUtun = false
        var localIPs: [String] = []
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cur {
            cur = ifa.pointee.ifa_next
            let name = String(cString: ifa.pointee.ifa_name)
            guard name.hasPrefix("utun"),
                  (ifa.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  (ifa.pointee.ifa_flags & UInt32(IFF_RUNNING)) != 0,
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
            if ip.hasPrefix(LaunchConstants.tunnelPrefix) {
                localIPs.append(ip)
            }
        }
        if !localIPs.isEmpty {
            // Identity = sorted IP set, not utun name/order:
            // LocalDevVPN + a second 10.7.* loopback must not
            // reset tunnel age by enumeration order.
            let sorted = Array(Set(localIPs)).sorted()
            return noteTunnel(sorted[0],
                              identity: sorted.joined(separator: ","))
        }
        return noteTunnel(sawUtun ? "other-utun" : "none")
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
    /// Cached once: the bundle cannot change under a running
    /// process, but hasTCIEngine/canRunWithoutJIT are read on
    /// start paths and UI evaluations — up to 3 fileExists
    /// syscalls each time bought nothing.
    /// Guest bundle, NOT Bundle.main: inside LiveContainer
    /// Bundle.main can be the HOST app, so every Frameworks/
    /// resource/version lookup through it finds LiveContainer's
    /// files (engineKind=unknown, TCI "missing", host version
    /// in crash markers) while the real guest bundle sits
    /// elsewhere. dladdr on our own symbol names the image
    /// this code was loaded from — the guest executable —
    /// regardless of who hosts the process.
    static let guestBundleURL: URL = {
        var info = Dl_info()
        let anchor = unsafeBitCast(
            linovaGuestAnchor as @convention(c) () -> Void,
            to: UnsafeRawPointer.self)
        if dladdr(anchor, &info) != 0,
           let path = info.dli_fname {
            let exe = URL(fileURLWithPath: String(cString: path))
            // .../LinovaVM.app/LinovaVM -> .../LinovaVM.app
            return exe.deletingLastPathComponent()
        }
        return Bundle.main.bundleURL
    }()

    static var guestInfo: [String: Any]? {
        Bundle(url: guestBundleURL)?.infoDictionary
            ?? Bundle.main.infoDictionary
    }

    static let tciEngineURL: URL? = {
        let rel = "qemu-tci-aarch64-softmmu.framework/"
            + "qemu-tci-aarch64-softmmu"
        var bases: [URL] = [
            guestBundleURL.appendingPathComponent("Frameworks"),
        ]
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
    }()

    static var hasTCIEngine: Bool {
        engineKind == "extract" || engineKind == "twin"
            || tciEngineURL != nil
    }

    /// Only the LocalDevVPN tunnel counts: a 10.7.* utun.
    /// "other-utun" (foreign VPN), "none" and "unknown" are
    /// NOT ready JIT — CrashDoctor simulation found the old
    /// gate (tunnelState != "none") waved a foreign VPN into
    /// qemu_init, where the legacy brk had no debugserver to
    /// answer it. Without a 10.7.* tunnel: TCI, never JIT.
    static var hasLiveTunnel: Bool {
        tunnelState.hasPrefix(LaunchConstants.tunnelPrefix)
    }

    /// Display/pacing truth (VNC frame cap, governor, UI pills),
    /// cached for 500 ms: VNCClient.minPublishInterval reads
    /// this twice per presented frame, and the uncached probe
    /// is a sysctl plus a getifaddrs walk allocating a String
    /// per interface — 120 walks/s at 60 fps to answer a
    /// question that changes when the user toggles a VPN.
    /// The launch gate (isReadyNow) deliberately does NOT use
    /// this cache: qemu_init must see the tunnel as it is at
    /// that exact moment, never up to 500 ms stale.
    private static let availableLock = NSLock()
    private static var availableCache: (value: Bool, at: UInt64) =
        (false, 0)
    static var isAvailable: Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        availableLock.lock()
        let cached = availableCache
        availableLock.unlock()
        if cached.at != 0, now &- cached.at < 500_000_000 {
            return cached.value
        }
        let value = hasJITEngine && isDebuggerAttachedNow
            && hasLiveTunnel
        availableLock.lock()
        availableCache = (value, now)
        availableLock.unlock()
        return value
    }

    /// Host page size: the TCG code cache is page-aligned by QEMU;
    /// probing with a sub-page size could succeed where a real
    /// tb-size allocation would fail, so probe a full page.
    static let pageSize = max(4096, Int(sysconf(_SC_PAGESIZE)))

    static let hasEntitlementJIT: Bool = probe()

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
        let env = ProcessInfo.processInfo.environment
        if env.keys.contains(where: { $0.hasPrefix("LC_") }) {
            return true
        }
        let guest = guestBundleURL.path
        if guest.contains("LiveContainer")
            || Bundle.main.bundleURL.path.contains("LiveContainer") {
            return true
        }
        // Host bundle != guest bundle: somebody else hosts us.
        if Bundle.main.bundleURL.path != guest { return true }
        // Installed apps live under Bundle/Application/<uuid>/;
        // a guest under Documents/Applications/<uuid>/ is LC.
        return guest.contains("/Documents/Applications/")
    }()

    /// Which QEMU engine(s) CI bundled (engine-kind.txt).
    /// "dual" = JIT engine linked + TCI interpreter framework
    /// for no-JIT launches. "extract" = UTM SE TCI only: no
    /// JIT at all, no script can enable it. "source"/"gpu" =
    /// older JIT-only stamps. Say so plainly instead of
    /// sending the user through StikDebug steps.
    static let engineKind: String = {
        // Guest bundle first (Bundle.main may be the LC host),
        // then host bundle, then fact-of-bundle: a TCI twin on
        // disk + a linked JIT engine means dual even if the
        // stamp file is unreachable in this LC mode.
        var stampBases = [guestBundleURL,
                          Bundle.main.bundleURL]
        // Same extra bases the twin search uses: in some
        // LiveContainer modes the twin is found through
        // Frameworks/ while the stamp at the bundle root
        // is not — that asymmetry misclassified a dual
        // IPA as extract (see fallback below).
        if let u = Bundle.main.privateFrameworksURL {
            stampBases.append(u.deletingLastPathComponent())
        }
        if let exe = Bundle.main.executableURL {
            stampBases.append(exe.deletingLastPathComponent())
        }
        for base in stampBases {
            let url = base.appendingPathComponent("engine-kind.txt")
            if let text = try? String(contentsOf: url,
                                       encoding: .utf8) {
                let kind = text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                if kind != "unknown", !kind.isEmpty { return kind }
            }
        }
        // Twin alone proves TCI, not JIT: no stamp = fail
        // closed to TCI-only, never split-wx=on interpreter.
        // But it must NOT be called "extract": extract means
        // the LINKED framework is the interpreter, so every
        // extract shortcut (resolveEngine linked image,
        // isReadyNow always-true, final-gate bypass) would
        // run a dual build's linked JIT binary as TCI with
        // split-wx=off and no debugger. "twin" = stamp lost,
        // interpreter twin present: TCI through the twin
        // only, JIT never promised, status says so plainly.
        if tciEngineURL != nil { return "twin" }
        return "unknown"
    }()

    /// Engine build id stamped by CI (engine-build.txt:
    /// kind + script hash + git sha). Two IPAs with the
    /// same app version must be distinguishable in a
    /// crash report (Grok guide).
    static let engineBuild: String = {
        for base in [guestBundleURL, Bundle.main.bundleURL] {
            let url = base.appendingPathComponent(
                "engine-build.txt")
            if let text = try? String(contentsOf: url,
                                       encoding: .utf8) {
                let v = text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: " ", with: "-")
                if !v.isEmpty { return String(v.prefix(48)) }
            }
        }
        return "unknown"
    }()

    /// Manual reset of crash counter/ladder/history.
    /// Without it a ladder-4 guest that never reaches
    /// login can never clear itself except reinstall.
    static func resetCrashState() {
        let d = UserDefaults.standard
        for k in ["qemuInitCrashCount", "kernelNoLoginCount",
                  "lastQemuCrashMode",
                  "lastQemuCrashAt", "lastQemuCrashSignature",
                  "lastQemuCrashApp", "crashMarkerHistory"] {
            d.removeObject(forKey: k)
        }
        d.synchronize()
    }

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
        return "движок \(engineKind), P_TRACED=\(isDebuggerAttachedNow ? "да" : "нет"), CS_DEBUGGED=\(isDebuggerAttached ? "да" : "нет"), туннель LocalDevVPN=\(tunnelState), LiveContainer=\(isLiveContainer ? "да" : "нет"), iOS \(v.majorVersion).\(v.minorVersion), скрипт не виден"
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
            return "Вылет в qemu_init (\(facts))."
        }
        if field("mode") == "tci" {
            return "Вылет в qemu_init, TCI (\(facts))."
        }
        if traced == "false" {
            return "Вылет в qemu_init без JIT (\(facts))."
        }
        return "Вылет движка (\(facts))."
    }

    /// Debugger AND tunnel both live right now: the only state
    /// in which the TXM source engine may enter qemu_init.
    static var isReadyNow: Bool {
        if engineKind == "extract" { return true }
        if #available(iOS 26.0, *) {
            return hasJITEngine && isDebuggerAttachedNow
                && hasLiveTunnel
        }
        // Pre-TXM entitlement JIT (TrollStore) needs no tunnel.
        return hasJITEngine
            && (hasEntitlementJIT
                || (isDebuggerAttachedNow && hasLiveTunnel))
    }

    /// JIT must be STABLE, not just live at one instant:
    /// sample debugger+tunnel for ~1.2 s before qemu_init.
    /// A tunnel being swapped (LocalDevVPN -> foreign VPN)
    /// or a debugger detaching during snapshot/preflight
    /// delays flips one of the samples, and the launch then
    /// downgrades to TCI cleanly instead of dying on the
    /// legacy brk inside qemu_init. The Engine final gate
    /// still re-checks at the last moment.
    static func readyStable(samples: Int = 6,
                            intervalMs: UInt64 = 200) async -> Bool {
        // Freshness: a tunnel that rose <2.5 s ago (VPN swap
        // back to LocalDevVPN) is waited out, not trusted:
        // debugserver reachability lags utun creation.
        let deadline = DispatchTime.now().uptimeNanoseconds
            + 5_000_000_000
        while isReadyNow, tunnelAgeSeconds < LaunchConstants.tunnelStabilizationSeconds,
              DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        for i in 0..<max(1, samples) {
            if !isReadyNow { return false }
            if i + 1 < samples {
                try? await Task.sleep(
                    nanoseconds: intervalMs * 1_000_000)
            }
        }
        return isReadyNow && tunnelAgeSeconds >= LaunchConstants.tunnelStabilizationSeconds
    }

    /// Can this build honestly run without JIT? Dual/extract
    /// carry the TCI interpreter: yes, slowly, on any iOS
    /// including 26/27 TXM — TCI generates no executable code,
    /// so no debugger preparation is needed. A JIT-only
    /// source build on iOS 26/27 cannot (first TB dies in
    /// qemu_init); on iOS < 26 it can fall back.
    static var canRunWithoutJIT: Bool {
        // Only an actual interpreter can run without JIT.
        // A JIT-only build on old iOS must use JIT mode, not
        // select .tci and then fail resolving a missing twin.
        hasTCIEngine
    }

    static var noJITExplanation: String {
        canRunWithoutJIT
            ? "Без JIT — медленный TCI."
            : "Нет TCI-движка. Нужен JIT."
    }

    static var statusText: String {
        if engineKind == "extract" {
            return "Только TCI, без JIT."
        }
        if engineKind == "twin" {
            return "Штамп движка не найден: только TCI-близнец, без JIT."
        }
        if !hasJITEngine {
            return "Движок не определён."
        }
        if isAvailable {
            // Debugger+tunnel live, but the StikDebug script
            // name is invisible from inside: "No file
            // selected" in LiveContainer looks exactly like
            // this and dies on the first brk. Never promise.
            return isLiveContainer
                ? "Отладчик+туннель есть. В LiveContainer скрипт должен быть legacy.js, не No file selected, иначе вылет."
                : "JIT включён."
        }
        if isLiveContainer {
            return "JIT выключен — TCI. Для JIT: Launch with JIT + legacy.js + Use LiveContainer Bundle ID."
        }
        return "JIT выключен — TCI."
    }
}
