import Foundation
import Darwin

/// Runs Alpine Linux (aarch64) on the QEMU ARM64 engine bundled with
/// the app. Console is a Unix-socket serial port; control (shutdown,
/// pause, resume) goes through QMP on another Unix socket, because
/// qemu_system_shutdown_request is not exported by the framework.
///
/// Boot model — Alpine *diskless* (the mode the netboot kernel +
/// initramfs are designed for):
/// - No root= on the kernel command line: the initramfs brings up
///   networking (ip=dhcp over slirp), installs alpine-base from
///   alpine_repo into tmpfs and switch_roots into it.
/// - root=/dev/vda would NOT work on first boot: the disk is empty
///   and the netboot initramfs has no ext4 module (CONFIG_EXT4_FS=m,
///   ext4.ko lives only in modloop), so mounting an ext4 root from
///   this initramfs is impossible. Persistence instead uses the
///   classic Alpine diskless scheme: a FAT data partition on /dev/vda
///   holding the apk cache and the apkovl overlay (lbu commit);
///   FAT/vfat modules ARE in the initramfs, so nlplug-findfs finds
///   the overlay on every boot. See SetupScript.
/// - modloop-virt is attached read-only as /dev/vdb so the running
///   system can load the full module set (ext4, snd, ...) by mounting
///   the squashfs; the initramfs only carries a boot subset.
///
/// QEMU can be initialised only once per process (UTM has the same
/// limitation): after the guest exits, the app must be relaunched
/// before starting again. `hasRun` enforces that honestly instead of
/// aborting inside QEMU on a second qemu_init.
/// Which of the two bundled QEMU engines runs this launch.
/// .jit = linked source engine (TCG JIT, needs the debugger
/// on iOS 26/27 TXM). .tci = renamed interpreter framework
/// dlopen'ed at launch (threaded TCI, generates no code,
/// runs with no JIT at all — slowly). Same guest, disk,
/// devices and arguments either way; only the translator
/// differs. UTM ships several qemu-*-softmmu frameworks in
/// one app and dlopens the chosen one the same way.
enum EngineMode: String {
    case jit
    case tci
    var label: String {
        self == .jit ? "JIT" : "без JIT (TCI)"
    }
}

final class Engine {
    var onOutput: ((String) -> Void)?
    var onExit: (() -> Void)?
    var onError: ((String) -> Void)?
    var onAudioStatus: ((String) -> Void)?
    var onDiskStatus: ((String) -> Void)?
    var onJITLost: (() -> Void)?
    private let guestAudio = GuestAudio()

    private var thread: Thread?
    private var socketFD: Int32 = -1
    private var qmpFD: Int32 = -1
    private var readThread: Thread?
    private(set) var running = false
    private(set) var hasRun = false
    private(set) var selectedVNCPort: Int?
    private(set) var selectedSSHPort: Int?
    /// Host loopback port forwarded to guest :8080
    /// (code-server preset). Probed like SSH: a busy
    /// 8080 must shift the forward, not fail qemu_init
    /// with «Could not set up host forwarding rule».
    private(set) var selectedCodePort: Int?
    /// RAM the guest actually launched with (ladder/TCI/
    /// fitMemory may shrink below saved config). Balloon
    /// targets must be computed from this, not config:
    /// a target above real guest RAM is a QMP error and
    /// no jetsam protection in shrunk launches.
    private(set) var launchedMemoryMB: Int?
    private let qmpLock = NSLock()
    private var qmpReady = false
    /// One queued QMP intent. Tracked commands carry an id
    /// so their return/error can be matched (below).
    private struct QMPIntent {
        let text: String
        let id: String?
        let command: String?
    }
    private var pendingQMP: [QMPIntent] = []
    /// QMP ack tracking. Commands used to be fire-and-
    /// forget with no id: a lost/errored "stop" left the
    /// guest running while the controller believed it
    /// paused (tunnel dead, JIT guest cooking, input gate
    /// shut), a lost "cont" left it paused forever under
    /// a "running" UI with no frame, and query-status was
    /// sent once after caps with its answer ignored — a
    /// half-open QMP link looked ready forever. Now every
    /// command gets an id, stop/cont/quit/powerdown acks
    /// are journaled, unacked stop/cont retry then force
    /// a reconnect, query-status repeats every 15 s (5 s
    /// answer deadline, else reconnect), and the known
    /// guest state is reconciled against the desired one
    /// (desiredPaused): status paused + nobody wants pause
    /// -> cont; status running + pause wanted -> stop.
    private var qmpSeq = 0
    private var qmpInFlight:
        [String: (command: String, wire: String,
                  sentAt: Date, retries: Int)] = [:]
    private var qmpDesiredPaused = false
    /// Desired balloon target / cpu-throttle, same pattern
    /// as desiredPaused. Both used to be fire-and-forget:
    /// a lost/errored/timed-out balloon or throttle was
    /// dropped silently ("next ladder step re-sends" — but
    /// a latched thermal step and a one-shot pressure
    /// event have no next step), an in-flight one died
    /// with the QMP link, and balloon was sent even when
    /// the device was not in argv (TCI/minimal/pre-proven:
    /// a QMP error per resume, journal only). Now: desired
    /// survives link loss and is re-asserted after every
    /// caps handshake, pending intents dedupe to the
    /// latest value, error/timeout retry bounded like
    /// stop/cont, balloon without the device is a no-op.
    private var qmpDesiredBalloonMB: Int?
    private var qmpDesiredThrottle: Int?
    /// Actual balloon size from query-balloon /
    /// BALLOON_CHANGE. The balloon ack only proves QEMU
    /// accepted the TARGET: with the guest driver absent
    /// (module loads only after first setup), late, or
    /// deflate-on-oom inflating back under guest OOM, the
    /// guest keeps its RAM while the journal said the
    /// shrink worked — exactly under the host memory
    /// pressure balloon exists for. Actual is read back,
    /// divergence re-asserts bounded, then journals
    /// honestly instead of claiming the shrink.
    private var qmpKnownBalloonMB: Int?
    private var balloonAssertAt = Date.distantPast
    private var balloonRetries = 0
    private var balloonUnconfirmed = false
    private var balloonPresent = false
    private var qmpKnownStatus: String?
    private var qmpShuttingDown = false
    private var qmpStatusSentAt: Date?
    private var qmpLastReconcileAt = Date.distantPast
    private var qmpQuitDeadline: Date?
    /// QMP writes get their OWN queue: they used to share
    /// sendQueue with serial, so a guest that stopped
    /// reading its console filled the serial socket buffer,
    /// wedged write() forever, and pause/resume/quit queued
    /// behind it — control died exactly when the guest hung.
    private let qmpQueue = DispatchQueue(label: "engine.qmp")
    /// Control-link supervisor state (serial + QMP). First
    /// connect used to be the only attempt: a failed connect,
    /// a caps handshake that never acked, or an EOF mid-
    /// session left a zombie guest — qmpReady stuck false
    /// (or stuck true on a dead fd), pause/quit queued or
    /// written into the void, forceStop a no-op, exit only
    /// by killing the app. Supervisors reconnect with
    /// backoff while the guest runs; generation + wanted
    /// flag stop them on forceStop/exit so our own shutdown
    /// never resurrects a link.
    private let linkLock = NSLock()
    private var linkGeneration = 0
    private var linksWanted = false

    /// A new launch attempt must never inherit QMP intent
    /// from the previous one. The queue was never cleared:
    /// tunnel dies during the final JIT gate, the monitor
    /// queues pause ("stop"), the gate refuses, auto-TCI
    /// starts in the same process, connectQMP flushes the
    /// stale stop — the TCI guest is BORN PAUSED, the
    /// controller thinks "running", no frame ever comes,
    /// and nobody calls resume (the tunnel monitor does
    /// not run for TCI). Same for stale quit/balloon/
    /// throttle from a refused attempt.
    private func resetQMPState() {
        qmpLock.lock()
        qmpReady = false
        pendingQMP.removeAll()
        qmpInFlight.removeAll()
        qmpDesiredPaused = false
        qmpDesiredBalloonMB = nil
        qmpDesiredThrottle = nil
        qmpKnownBalloonMB = nil
        balloonAssertAt = .distantPast
        balloonRetries = 0
        balloonUnconfirmed = false
        balloonPresent = false
        qmpKnownStatus = nil
        qmpShuttingDown = false
        qmpStatusSentAt = nil
        qmpQuitDeadline = nil
        qmpLastStatusAt = .distantPast
        qmpLastReconcileAt = .distantPast
        qmpLock.unlock()
    }

    private func linksAlive(_ gen: Int) -> Bool {
        linkLock.lock()
        defer { linkLock.unlock() }
        return linksWanted && gen == linkGeneration && running
    }

    private func stopControlLinks() {
        linkLock.lock()
        linksWanted = false
        linkGeneration += 1
        linkLock.unlock()
    }

    /// forceStop with caps not yet acked queues quit and
    /// deliberately does not shutdown QMP: the current
    /// handshake flush must still happen even though
    /// stopControlLinks already ran. Supervisor drains
    /// while a quit is pending, then exits on EOF.
    private func qmpQuitPending() -> Bool {
        qmpLock.lock()
        defer { qmpLock.unlock() }
        // Queued quit (caps not acked) or quit written but
        // unconfirmed: supervisor keeps draining until the
        // guest exits (EOF) or the quit deadline passes —
        // a wedged handshake used to drain forever.
        if let deadline = qmpQuitDeadline, Date() > deadline {
            return false
        }
        return qmpQuitDeadline != nil
            || pendingQMP.contains { $0.command == "quit" }
    }

    private func claimLinkGeneration() -> Int {
        linkLock.lock()
        linksWanted = true
        let gen = linkGeneration
        linkLock.unlock()
        return gen
    }

    struct Paths {
        var kernel: URL
        var initrd: URL
        var modloop: URL
        var disk: URL
        var sharedFolder: URL
        var serialSocket: URL
        var qmpSocket: URL
        var audioFIFO: URL
        /// Alpine channel of the active image pack
        /// (v3.21 / latest-stable / edge). Boot repo must
        /// match kernel/modloop: pinning v3.21 while the
        /// pack was edge mixed package worlds.
        var alpineChannel: String = "v3.21"
        /// Embedded offline XFCE disk (1.5.91): prebuilt
        /// apkovl + local apk repositories baked into the
        /// IPA, attached read-only as /dev/vdc. nil in
        /// builds without it (doctor/sim): guest falls back
        /// to the network setup path.
        var xfceDisk: URL? = nil
    }

    enum EngineError: LocalizedError {
        case alreadyRan
        case alreadyRunning
        case lowMemory
        case badSocketPath(String)
        case noFreePort(String)
        case jitNotLive
        case tciLoadFailed(String)
        case qemuDataFailed(String)
        var errorDescription: String? {
            switch self {
            case .alreadyRan:
                return "Перезапусти приложение."
            case .alreadyRunning:
                return "Linux уже запускается."
            case .lowMemory:
                return "Мало памяти."
            case .badSocketPath(let why):
                return "Сокет консоли: \(why)"
            case .noFreePort(let why):
                return "Порт: \(why)"
            case .jitNotLive:
                return "Нет JIT и нет TCI."
            case .tciLoadFailed(let why):
                return "TCI не загрузился: \(why)."
            case .qemuDataFailed(let why):
                return "Данные QEMU: \(why)."
            }
        }
    }

    // Resolved entry points for the chosen engine. The JIT
    // engine is linked (bridging header); the TCI engine
    // exports the same symbol names, so it must NOT be
    // linked — dlopen RTLD_LOCAL + dlsym, exactly like UTM's
    // QEMULauncher. Two-level Mach-O namespaces keep each
    // engine's internal references bound to itself; the
    // shared dependency closure (glib, pixman, slirp, …)
    // is loaded once and used by both.
    private typealias QemuInit = @convention(c) (
        Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
    private typealias QemuVoid = @convention(c) () -> Void
    private var fnInit: QemuInit?
    private var fnMainLoop: QemuVoid?
    private var fnCleanup: QemuVoid?
    private(set) var mode: EngineMode = .jit

    private func resolveEngine(_ mode: EngineMode) throws {
        self.mode = mode
        // Hard rule (1.4.2 crash, attempt 6): a no-JIT launch
        // NEVER runs the linked JIT engine, on any iOS. The
        // linked framework is used only for a live-JIT launch,
        // or in extract builds where the linked framework IS
        // the TCI interpreter. .tci in a dual build always
        // dlopens the interpreter twin; any failure is a clean
        // on-screen error, never a qemu_init crash.
        // Linked image for TCI ONLY in a true extract build
        // with no twin: if a twin exists it is the proven
        // interpreter and always wins for .tci, whatever the
        // stamp says — a lost stamp ("twin") or a mixed
        // bundle must never run the linked JIT binary with
        // interpreter accel and no debugger.
        if mode == .jit
            || (JITManager.engineKind == "extract"
                && JITManager.tciEngineURL == nil) {
            // Journal which image qemu_init really lives in:
            // a death report must name the binary, not guess.
            var info = Dl_info()
            let sym = unsafeBitCast(
                qemu_init as @convention(c) (Int32,
                    UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                    UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?)
                    -> Int32,
                to: UnsafeRawPointer.self)
            if dladdr(sym, &info) != 0, let f = info.dli_fname {
                Stability.journalNow(
                    "engine image mode=\(mode.rawValue) qemu_init=\(String(cString: f)) base=\(String(describing: info.dli_fbase))")
            }
            fnInit = { qemu_init($0, $1, $2) }
            fnMainLoop = { qemu_main_loop() }
            fnCleanup = { qemu_cleanup() }
            return
        }
        guard let url = JITManager.tciEngineURL else {
            throw EngineError.tciLoadFailed(
                "qemu-tci-aarch64-softmmu.framework нет в бандле")
        }
        // RTLD_FIRST: the TCI binary's own qemu_* symbols win
        // over the already-loaded JIT engine's. RTLD_NOW, not
        // LAZY: every undefined symbol of the twin must bind
        // NOW, inside resolveEngine, where a failure is a
        // clean on-screen error. With LAZY, a missing/mixed
        // symbol binds on first call deep inside qemu_init —
        // through the global scope, i.e. potentially into the
        // already-loaded JIT twin with the same qemu_* names —
        // and the process dies there with no message (the
        // 1.5.19 TCI report shape: crash inside qemu_init,
        // every config, sound already off).
        guard let handle = dlopen(url.path,
                                  RTLD_LOCAL | RTLD_NOW | RTLD_FIRST)
        else {
            throw EngineError.tciLoadFailed(
                dlerror().map { String(cString: $0) }
                    ?? "dlopen вернул NULL без причины")
        }
        // Intentionally never dlclose: QEMU runs once per
        // process and its threads/globals outlive the guest.
        guard let i = dlsym(handle, "qemu_init"),
              let m = dlsym(handle, "qemu_main_loop"),
              let c = dlsym(handle, "qemu_cleanup") else {
            throw EngineError.tciLoadFailed(
                "нет qemu_init/qemu_main_loop/qemu_cleanup: "
                + (dlerror().map { String(cString: $0) } ?? "?"))
        }
        // Identity check: the resolved qemu_init must live in
        // the TCI twin image, not in the already-loaded linked
        // JIT engine (same exported names). If dyld handed us
        // the JIT copy, entering it without a debugger is the
        // exact qemu_init crash — refuse with a clear error.
        // Check ALL THREE symbols, not just qemu_init: a
        // mixed resolution (init from twin, main_loop from
        // linked JIT) would enter JIT code on the second call.
        var twinBase: UnsafeMutableRawPointer?
        for (sym, name) in [(i, "qemu_init"),
                            (m, "qemu_main_loop"),
                            (c, "qemu_cleanup")] {
            var info = Dl_info()
            guard dladdr(sym, &info) != 0,
                  let fname = info.dli_fname,
                  let fbase = info.dli_fbase else {
                throw EngineError.tciLoadFailed(
                    "\(name): образ не проверен, запуск отменён")
            }
            let image = String(cString: fname)
            guard image.contains("qemu-tci-aarch64-softmmu")
            else {
                throw EngineError.tciLoadFailed(
                    "\(name) разрешился в чужой образ \(image), а не в TCI-движок")
            }
            // All three entry points must come from ONE image:
            // same path string with a different load base is a
            // second copy of the twin (or the JIT engine under
            // a renamed path), and mixing globals between two
            // QEMU copies corrupts both.
            if let twinBase, twinBase != fbase {
                throw EngineError.tciLoadFailed(
                    "\(name) из другого образа TCI, запуск отменён")
            }
            twinBase = fbase
        }
        Stability.journalNow(
            "engine image mode=tci qemu_init/qemu_main_loop/qemu_cleanup one image base=\(String(describing: twinBase)) path=\(url.path)")
        fnInit = unsafeBitCast(i, to: QemuInit.self)
        fnMainLoop = unsafeBitCast(m, to: QemuVoid.self)
        fnCleanup = unsafeBitCast(c, to: QemuVoid.self)
    }

    /// Serial/QMP writes run here, never on the main actor:
    /// a guest that stops reading serial filled the socket
    /// buffer and froze UI in write() until watchdog kill.
    private let sendQueue = DispatchQueue(label: "engine.send")
    private var sendPendingBytes = 0
    private let sendLock = NSLock()

    /// Returns the ACTUAL mode + effective config after the
    /// entry downgrade/normalization: controller engineMode,
    /// dynRes ceiling and fullscreen budget must match the
    /// engine that really runs, or the tunnel monitor
    /// QMP-pauses a TCI guest when LocalDevVPN dies and
    /// dynRes steps a TCI guest back up to the JIT plan.
    @discardableResult
    func start(config rawConfig: VMConfig, paths: Paths,
               mode: EngineMode = .jit) throws
        -> (mode: EngineMode, config: VMConfig) {
        // Never trust numeric fields blindly (sshPort is a free
        // TextField): a negative diskGB would trap in UInt64()
        // below and an out-of-range port makes QEMU refuse to
        // start with no useful message.
        // write() to a socket QEMU closed must return EPIPE,
        // not kill the app with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        var config = rawConfig
        config.sanitize()
        guard !running else { throw EngineError.alreadyRunning }
        guard !hasRun else { throw EngineError.alreadyRan }
        resetQMPState()
        // Re-decide HERE, not only in the controller: snapshot/
        // preflight delays sit between the controller's choice
        // and this call, and JIT can die in between (LocalDevVPN
        // toggled, StikDebug detached). Without live JIT the
        // launch always goes to TCI; with no TCI in the bundle
        // it refuses cleanly. The JIT engine is never entered
        // without a live debugger+tunnel on iOS 26/27.
        var mode = mode
        var downgraded = false
        if mode == .jit, #available(iOS 26.0, *),
           JITManager.engineKind != "extract",
           !JITManager.isReadyNow {
            if JITManager.hasTCIEngine {
                mode = .tci
                downgraded = true
                Stability.journalNow("engine downgraded JIT->TCI: JIT not live at start")
            } else {
                throw EngineError.jitNotLive
            }
        }
        if mode == .tci {
            // Normalize HERE too: a JIT->TCI downgrade above
            // carries the JIT launch plan (sound on, JIT tb,
            // profile RAM/cores) into the interpreter — the
            // 1.5.17 report (mode=tci, sound=true, ladder=3
            // recorded but never applied, same crash attempt
            // 5/6/7). After any qemu_init crash the ladder
            // applies to TCI exactly as to JIT: sound off,
            // 1 core, shrunk RAM/tb, minimal devices at 3.
            // Same pre-proven contract as ResourcePlanner:
            // before the first proven login the ladder caps
            // at 3 and RAM floors at 512 MB. Re-applying the
            // raw level here undid both — at 4+ crashes TCI
            // went headless (level 4: no display/network,
            // 256 MB) while the controller still waited for
            // a VNC frame and connected to a port nobody
            // listens on; login could never be proven, so
            // every TCI retry fell into the same trap. At
            // level 3 the raw re-apply also cut the 512 MB
            // floor back to 384 MB. Level 4 stays available
            // only after a proven boot.
            let everProvenBoot = UserDefaults.standard.bool(
                forKey: "everProvenBoot")
            var level = Stability.crashLadderLevel(
                crashCount: JITManager.qemuInitCrashCount)
            if !everProvenBoot { level = min(level, 3) }
            if level > 0 {
                config = Stability.crashLadderConfig(
                    config, level: level).config
                if !everProvenBoot, level == 3 {
                    config.memoryMB = max(config.memoryMB, 512)
                }
                Stability.journalNow(
                    "tci crash ladder level \(level): sound off, shrunk plan")
            } else {
                // Planned TCI keeps its 3-core plan; a JIT->TCI
                // downgrade gets the full interpreter shape:
                // sound off, display capped, 2 cores — the JIT
                // plan must not ride into the interpreter.
                config.cpuOverride = min(config.effectiveCores,
                                         downgraded ? 2 : 3)
                // TCI caps until a first frame is proven on
                // device: RAM <=768 MB, tb <=32 MB. The
                // 1.5.19 crash ran 1024+64 with 6 GB free, so
                // jetsam was not it — but a smaller bytecode
                // cache and guest remove two variables from
                // the interpreter's first-boot equation, and
                // 32 MB of TB bytecode is plenty for XFCE.
                config.memoryMB = min(config.memoryMB, 768)
                config.jitCacheOverrideMB = min(
                    config.jitCacheOverrideMB ?? 32, 32)
                config.graphicsMode = .software
                if downgraded {
                    config.soundEnabled = false
                    if config.displayWidth > 854 {
                        config.displayOverrideWidth = 854
                        config.displayOverrideHeight = 480
                    }
                }
            }
        }
        if config.graphicsMode.isHardware,
           JITManager.engineKind != "gpu" {
            // Minimal/dual engines reject virtio-gpu-gl inside
            // qemu_init; never spend a crash learning that.
            config.graphicsMode = .software
            Stability.journalNow("hardware GPU disabled: engine is not gpu build")
        }
        if mode == .tci {
            // Interpreter device set is the least proven path:
            // sound is optional and must not kill first boot.
            config.soundEnabled = false
        }
        let fitted = Stability.fitMemory(config, mode: mode)
        config = fitted.config
        if let fitReason = fitted.reason {
            Stability.journalNow("engine \(fitReason)")
        }
        let availNowMB = Int(os_proc_available_memory() / 1024 / 1024)
        let plannedMB = config.memoryMB + config.effectiveTBSizeMB
            + Stability.memoryReserveMB(config)
        if (availNowMB > 0 && plannedMB > availNowMB)
            || (availNowMB == 0 && plannedMB > 1024) {
            throw EngineError.lowMemory
        }
        // sun_path is 104 bytes. LiveContainer tmp paths run
        // ~99-107 bytes with the old socket names, so the
        // 1.5.21 length guard refused EVERY launch with a
        // generic "Ошибка запуска." before qemu_init (no
        // crash, no guest-started journal line). Never refuse
        // for a name we chose: relocate to short names in
        // tmp, and only fail with the exact lengths shown.
        var paths = paths
        if paths.serialSocket.path.utf8.count >= 104
            || paths.qmpSocket.path.utf8.count >= 104 {
            // Relocate to the REAL shortest writable dir
            // (1.5.22 "relocated" into the same tmp: no-op).
            let dir = ImageStore.socketDirectory
            let tag = ProcessInfo.processInfo.processIdentifier % 100000
            let ser = dir.appendingPathComponent("lv\(tag)s.sock")
            let qmp = dir.appendingPathComponent("lv\(tag)q.sock")
            Stability.journalNow(
                "socket paths too long (serial=\(paths.serialSocket.path.utf8.count) qmp=\(paths.qmpSocket.path.utf8.count) bytes), relocated to \(ser.path) / \(qmp.path)")
            paths.serialSocket = ser
            paths.qmpSocket = qmp
        }
        guard paths.serialSocket.path.utf8.count < 104,
              paths.qmpSocket.path.utf8.count < 104 else {
            throw EngineError.badSocketPath(
                "путь сокета длиннее 104 байт (sun_path) даже в самом коротком каталоге: serial=\(paths.serialSocket.path) (\(paths.serialSocket.path.utf8.count) байт), qmp=\(paths.qmpSocket.path) (\(paths.qmpSocket.path.utf8.count) байт). Запуск отменён до QEMU.")
        }
        // Port probe is advisory, never a hard gate: if every
        // bind probe fails (sandbox/LiveContainer may deny
        // the probe itself), fall back to the preferred port
        // and let QEMU try, exactly as pre-1.5.21 launches
        // that reached qemu_init. A probe stricter than QEMU
        // turned a working launch into a clean error screen.
        if config.enableGraphics {
            if let port = Self.freePort(
                preferred: config.vncPort, range: 5900...5999) {
                config.vncPort = port
            } else {
                Stability.journalNow(
                    "VNC port probe failed for 5900-5999 (errno=\(Self.lastProbeErrno)), using preferred \(config.vncPort)")
            }
            selectedVNCPort = config.vncPort
        }
        if config.enableNetwork, config.sshForwarding {
            if let port = Self.freePort(
                preferred: config.sshPort, range: 2222...2321) {
                config.sshPort = port
            } else {
                Stability.journalNow(
                    "SSH port probe failed for 2222-2321 (errno=\(Self.lastProbeErrno)), using preferred \(config.sshPort)")
            }
            selectedSSHPort = config.sshPort
        }
        if config.enableNetwork {
            // code-server forward exists whenever NAT does,
            // independent of the SSH toggle: the preset is
            // useless if its only door depends on an
            // unrelated switch. Advisory probe, same
            // fallback posture as VNC/SSH above.
            var codePort = Self.freePort(
                preferred: 8080, range: 8080...8179) ?? 8080
            if codePort == selectedSSHPort {
                // Probes bind-and-close, so a user-set
                // sshPort=8080 probes free twice; QEMU
                // would then fail the second hostfwd.
                codePort = codePort >= 8179 ? 8080 : codePort + 1
                Stability.journalNow(
                    "code-server port collided with SSH port, shifted to \(codePort)")
            }
            selectedCodePort = codePort
        }
        if mode == .tci, JITManager.engineKind != "extract",
           !JITManager.hasTCIEngine {
            throw EngineError.tciLoadFailed(
                "qemu-tci-aarch64-softmmu.framework нет в бандле")
        }
        // Resolve before hasRun: a dlopen failure is a clean,
        // retryable error (enable JIT and launch again), not
        // a spent one-shot engine.
        try resolveEngine(mode)
        try? FileManager.default.removeItem(at: paths.serialSocket)
        try? FileManager.default.removeItem(at: paths.qmpSocket)
        // QGA socket too: stale file after a crash made
        // QEMU bind fail inside qemu_init (serial/QMP were
        // unlinked, QGA was not).
        try? FileManager.default.removeItem(
            at: paths.qmpSocket.deletingLastPathComponent()
                .appendingPathComponent(
                    paths.qmpSocket.lastPathComponent
                        .replacingOccurrences(of: "q.sock",
                                              with: "g.sock")))
        try FileManager.default.createDirectory(
            at: paths.sharedFolder, withIntermediateDirectories: true)

        // Create the data disk sparse; grow it if the user raised the
        // size in settings (shrinking is never attempted).
        let targetBytes = UInt64(config.diskGB) * 1024 * 1024 * 1024
        if !FileManager.default.fileExists(atPath: paths.disk.path) {
            FileManager.default.createFile(atPath: paths.disk.path, contents: nil)
        }
        let fh = try FileHandle(forWritingTo: paths.disk)
        let current = try fh.seekToEnd()
        if current < targetBytes {
            try fh.truncate(atOffset: targetBytes)
        }
        try fh.close()
        // Truncating the file alone left the MBR partition and
        // FAT32 volume at the old size forever (SetupScript
        // creates /dev/vda1 once, Alpine has no fatresize):
        // grow both offline now, guest not yet started.
        // A skip boots old-size and says so, never silently.
        switch DiskGrow.growIfNeeded(disk: paths.disk,
                                     targetBytes: targetBytes) {
        case .notNeeded:
            break
        case .grown(let fromGB, let toGB, let recovered):
            onDiskStatus?("Диск вырос: \(fromGB) → \(toGB) ГБ"
                + (recovered ? " (после прерванного роста)" : ""))
        case .skipped(let reason):
            onDiskStatus?("Диск не вырос: \(reason). Linux со старым размером диска.")
        }

        // Guest audio reader must exist before qemu_init opens
        // the FIFO for writing (that open blocks). If it cannot
        // start, drop the sound device entirely: audiodev=wav
        // pointing at a regular file would grow without bound.
        if config.soundEnabled {
            guestAudio.onStatus = { [weak self] in self?.onAudioStatus?($0) }
            if !guestAudio.start(fifoPath: paths.audioFIFO.path) {
                config.soundEnabled = false
            }
        }
        if config.enableGraphics {
            // QEMU VNC defaults to keymap en-us and fatals in
            // qemu_init when its compiled datadir has no
            // keymaps/en-us (1.5.50 device video, attempt 2).
            // Materialise our own data dir and pass -L below;
            // failure is clean/retryable before hasRun.
            try Self.ensureQemuKeymap(paths: paths)
        }
        launchedMemoryMB = config.memoryMB
        let args = Self.arguments(config: config, paths: paths,
                                  mode: mode,
                                  selectedCodePort: selectedCodePort)
        balloonPresent = args.contains {
            $0.hasPrefix("virtio-balloon-pci")
        }
        running = true
        hasRun = true

        let t = Thread { [weak self] in
            var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
            cArgs.append(nil)
            // envp: QEMU/glib read HOME and TMPDIR; pass a minimal,
            // valid environment instead of inheriting garbage.
            let env = [
                "HOME=\(NSHomeDirectory())",
                "TMPDIR=\(NSTemporaryDirectory())",
                "PATH=/usr/bin:/bin",
            ]
            var cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup($0) }
            cEnv.append(nil)
            if cArgs.dropLast().contains(where: { $0 == nil })
                || cEnv.dropLast().contains(where: { $0 == nil }) {
                cArgs.forEach { free($0) }
                cEnv.forEach { free($0) }
                self?.guestAudio.stop()
                self?.running = false
                self?.hasRun = false
                self?.onError?("Мало памяти.")
                self?.onExit?()
                return
            }
            // Persist launch stage BEFORE qemu_init: a crash
            // inside it (TXM/JIT brk without legacy.js) kills
            // the process, so the reason must already be on
            // disk for the next launch to show it on screen.
            let appVer = JITManager.guestInfo?["CFBundleShortVersionString"] as? String ?? "?"
            let appBuild = JITManager.guestInfo?["CFBundleVersion"] as? String ?? "?"
            let availMB = Int(os_proc_available_memory() / 1024 / 1024)
            let ios = ProcessInfo.processInfo.operatingSystemVersion
            let stage = "qemu_init engine=\(JITManager.engineKind) mode=\(mode.rawValue) pTraced=\(JITManager.isDebuggerAttachedNow) csDebugged=\(JITManager.isDebuggerAttached) tunnel=\(JITManager.tunnelState) attempt=\(JITManager.qemuInitCrashCount + 1) liveContainer=\(JITManager.isLiveContainer) accel=\(Self.accelArg(config, mode: mode)) sound=\(config.soundEnabled) gpu=\(config.graphicsMode.machineCode) cores=\(config.effectiveCores) ramMB=\(config.memoryMB) ladder=\(config.minimalDevices ? (!config.enableGraphics && !config.enableNetwork ? 4 : 3) : Stability.crashLadderLevel(crashCount: JITManager.qemuInitCrashCount)) cpu=\(config.cpuModelOverride ?? "max") minimal=\(config.minimalDevices) availMB=\(availMB) tunnelAge=\(Int(JITManager.tunnelAgeSeconds)) ios=\(ios.majorVersion).\(ios.minorVersion) app=\(appVer).\(appBuild) engBuild=\(JITManager.engineBuild)"
            UserDefaults.standard.set(stage, forKey: "vmLaunchStage")
            UserDefaults.standard.set(stage, forKey: "lastLaunchStage")
            UserDefaults.standard.set(mode.rawValue, forKey: "lastLaunchMode")
            UserDefaults.standard.set(false, forKey: "lastLaunchProven")
            UserDefaults.standard.set(true, forKey: "vmWasRunning")
            // Flush now: UserDefaults writes are async, and a
            // crash in qemu_init would take the unsynced marker
            // with it — next launch must show the reason.
            UserDefaults.standard.synchronize()
            Stability.journalNow("launch stage: \(stage)")
            // Final JIT gate in the engine thread, right before
            // qemu_init: the controller gate ran earlier, and a
            // debugger that detached since (snapshot/preflight
            // delay, LocalDevVPN toggled) must produce a clear
            // error here, never a TXM brk crash. Without JIT
            // the source engine cannot run on iOS 26/27 at all,
            // so there is no slow mode to fall back to — pause
            // with instructions instead of dying.
            // Tunnel gate: P_TRACED can outlive LocalDevVPN
            // (another VPN replaced it), but the utun cannot.
            // Only a 10.7.* LocalDevVPN tunnel counts. An
            // "other-utun" is a foreign VPN: the legacy brk
            // has nobody to answer it — clear error, never
            // a crash (CrashDoctor-found hole, closed).
            // TCI generates no executable code: no debugger,
            // no tunnel, no gate — it just runs, slowly.
            // Fresh-but-live tunnel: wait out stabilization
            // here (<=4 s) instead of silently downgrading
            // the whole launch to TCI. Observation gaps can
            // reset tunnel age while debugserver is fine.
            if mode == .jit, #available(iOS 26.0, *),
               JITManager.isDebuggerAttachedNow,
               JITManager.hasLiveTunnel,
               JITManager.tunnelAgeSeconds
                   < LaunchConstants.tunnelStabilizationSeconds {
                let waitDeadline = Date().addingTimeInterval(4)
                while Date() < waitDeadline,
                      JITManager.isDebuggerAttachedNow,
                      JITManager.hasLiveTunnel,
                      JITManager.tunnelAgeSeconds
                          < LaunchConstants
                              .tunnelStabilizationSeconds {
                    Thread.sleep(forTimeInterval: 0.2)
                }
                Stability.journalNow(
                    "final gate tunnel wait done age=\(String(format: "%.1f", JITManager.tunnelAgeSeconds))s")
            }
            let tunnelDead = !JITManager.hasLiveTunnel
            // Freshness re-check at the last moment: tunnel
            // swapped back <2.5 s ago (same threshold as readyStable) = debugserver may not
            // answer the brk yet (Grok root-cause report).
            let tunnelAge = JITManager.tunnelAgeSeconds
            let tunnelFresh = tunnelAge
                < LaunchConstants.tunnelStabilizationSeconds
            if mode == .jit, #available(iOS 26.0, *),
               JITManager.engineKind != "extract",
               !JITManager.isDebuggerAttachedNow || tunnelDead
                || tunnelFresh {
                UserDefaults.standard.set(false, forKey: "vmWasRunning")
                UserDefaults.standard.removeObject(forKey: "vmLaunchStage")
                UserDefaults.standard.synchronize()
                Stability.journalNow("qemu_init blocked: debugger/tunnel gate tunnelAge=\(String(format: "%.1f", tunnelAge))s")
                self?.guestAudio.stop()
                cArgs.forEach { free($0) }
                cEnv.forEach { free($0) }
                self?.running = false
                self?.hasRun = false
                // Drop QMP intent queued for the refused
                // attempt (monitor pause etc.): the auto-TCI
                // guest below must not be born paused by a
                // stale "stop" flushed at its QMP handshake.
                self?.resetQMPState()
                // Auto-TCI instead of an error screen: the
                // race class Monte Carlo counted as crash is
                // now a slow launch. No onExit: controller
                // restarts without JIT in the same process.
                if JITManager.hasTCIEngine, let lost = self?.onJITLost {
                    lost()
                } else {
                    self?.onError?("JIT отвалился. Запуск ещё раз.")
                    self?.onExit?()
                }
                return
            }
            guard let fnInit = self?.fnInit,
                  let fnMainLoop = self?.fnMainLoop,
                  let fnCleanup = self?.fnCleanup else {
                self?.guestAudio.stop()
                self?.onError?("Ошибка движка.")
                cArgs.forEach { free($0) }
                cEnv.forEach { free($0) }
                self?.running = false
                self?.hasRun = false
                self?.onExit?()
                return
            }
            // Capture QEMU stderr to a file BEFORE qemu_init:
            // error_fatal (unknown device/property, socket
            // bind, drive option) exits the process with the
            // exact reason on stderr — until 1.5.27 it was
            // thrown away and every death looked identical.
            // Next launch journal/report shows the tail.
            let errPath = NSHomeDirectory()
                + "/Documents/qemu-stderr.log"
            let errFD = open(errPath,
                             O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            if errFD >= 0 {
                dup2(errFD, STDERR_FILENO)
                close(errFD)
            }
            Stability.journalNow(
                "qemu argv: " + args.joined(separator: " "))
            let rc = fnInit(Int32(args.count), &cArgs, &cEnv)
            Stability.journalNow("qemu_init rc=\(rc)")
            if rc == 0 {
                // Teach the outcome forecast the good news too:
                // until now only crashes recorded an outcome,
                // so the AI learned a prior of pure failure.
                // Exactly once per launch: this thread runs
                // once, and hasRun (never reset after rc=0)
                // makes the engine one-shot per process. A
                // later kill sees stage="running", which
                // recordCrash does not count as a launch
                // outcome — no double count either way.
                CrashDoctor.recordLaunchOutcome(stage: stage,
                                                success: true)
                // qemu_init proved JIT works: clear breaker
                // keys now, ladder stays until login.
                for k in ["lastQemuCrashMode", "lastQemuCrashAt",
                          "lastQemuCrashSignature",
                          "lastQemuCrashMinimal"] {
                    UserDefaults.standard.removeObject(forKey: k)
                }
                UserDefaults.standard.set("running", forKey: "vmLaunchStage")
                // Crash count resets on guest login
                // (VMController milestone), not here: jetsam
                // between rc=0 and login keeps ladder armed.
                UserDefaults.standard.synchronize()
            }
            if rc == 0 {
                self?.connectSerial(path: paths.serialSocket.path)
                self?.connectQMP(path: paths.qmpSocket.path)
                fnMainLoop()
                fnCleanup()
            } else {
                UserDefaults.standard.set(
                    JITManager.qemuInitCrashCount + 1,
                    forKey: "qemuInitCrashCount")
                CrashDoctor.recordQemuInitFailure(stage: stage)
                // Counted once here: clear the recovery
                // marker or next app launch counts it again
                // and the ladder jumps two steps per crash.
                UserDefaults.standard.set(false, forKey: "vmWasRunning")
                UserDefaults.standard.removeObject(forKey: "vmLaunchStage")
                UserDefaults.standard.synchronize()
                self?.onError?("QEMU не запустился (код \(rc)).")
            }
            self?.stopControlLinks()
            self?.guestAudio.stop()
            cArgs.forEach { free($0) }
            cEnv.forEach { free($0) }
            self?.running = false
            self?.onExit?()
        }
        t.name = "qemu-aarch64"
        t.stackSize = 8 << 20
        // Sustained, not peak: userInitiated keeps vCPU work on
        // performance cores without competing with UI/VNC
        // (userInteractive) and cooking the phone into throttling.
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
        return (mode: mode, config: config)
    }

    /// Graceful shutdown: serial poweroff + QMP ACPI.
    /// Alpine virt kernel: ACPI disabled, system_powerdown
    /// alone is a dead letter and stop degraded to quit
    /// after 15 s (unclean FAT/apkovl). Serial console is
    /// a root login shell: poweroff there is the graceful
    /// path today; QGA guest-shutdown replaces it once
    /// qemu-guest-agent is in the guest (SetupScript).
    /// Blind serial poweroff was its own bug: before the
    /// login milestone getty eats "poweroff" as a username
    /// (same trap first-setup queues around), and a dead
    /// serial link made send() return false into the void
    /// — both silently degraded to the unclean 15 s quit.
    /// shellReady=false holds the serial line; the caller
    /// retries once login lands inside the grace window.
    /// Returns whether the serial command was delivered.
    @discardableResult
    func stop(shellReady: Bool) -> Bool {
        qmpLock.lock()
        qmpShuttingDown = true
        qmpLock.unlock()
        let delivered = gracefulSerial("poweroff",
                                       shellReady: shellReady)
        qmpCommand("system_powerdown")
        return delivered
    }

    /// Guest reboot over serial (-no-reboot: QEMU exits,
    /// one qemu_init per process, so the app must restart
    /// to boot again — the caller says so honestly).
    @discardableResult
    func rebootGuest(shellReady: Bool) -> Bool {
        qmpLock.lock()
        qmpShuttingDown = true
        qmpLock.unlock()
        return gracefulSerial("reboot", shellReady: shellReady)
    }

    private func gracefulSerial(_ command: String,
                                shellReady: Bool) -> Bool {
        guard shellReady else {
            Stability.journal(
                "serial \(command) held: shell not ready, "
                + "getty would eat it as a username")
            return false
        }
        let delivered = send(command + "\n")
        if !delivered {
            Stability.journal(
                "serial \(command) NOT delivered: "
                + "console link down")
        }
        return delivered
    }

    /// QMP balloon: shrink guest RAM to targetMB under host
    /// memory pressure (floor guards tmpfs-root Alpine).
    /// Desired-state: recorded even if the link is down,
    /// re-asserted after caps; no-op when the device is
    /// not in this launch's argv.
    func balloon(targetMB: Int) {
        let mb = max(256, targetMB)
        qmpLock.lock()
        let present = balloonPresent
        let changed = qmpDesiredBalloonMB != mb
        if changed {
            balloonRetries = 0
            balloonUnconfirmed = false
        }
        qmpDesiredBalloonMB = mb
        // Same-value re-assert used to be a no-op even
        // when actual had diverged (deflate-on-oom gave
        // the RAM back): resume/.normal doors calling
        // inflate again healed nothing.
        let diverged = qmpKnownBalloonMB.map {
            abs($0 - mb) > 32
        } ?? false
        qmpLock.unlock()
        guard present else { return }
        if changed || diverged { sendBalloon(mb) }
    }

    private func queryBalloon(fd: Int32) {
        qmpSendNow(
            "{\"execute\":\"query-balloon\",\"id\":\"balloonq\"}\n",
            fd: fd)
    }

    /// Record actual from query-balloon/BALLOON_CHANGE;
    /// journal desired vs actual so a shrink that never
    /// happened is visible, not acked into existence.
    private func noteBalloonActual(bytes: Int) {
        let mb = bytes / 1024 / 1024
        qmpLock.lock()
        let changed = qmpKnownBalloonMB != mb
        qmpKnownBalloonMB = mb
        let desired = qmpDesiredBalloonMB
        if let desired, abs(mb - desired) <= 32 {
            balloonRetries = 0
            balloonUnconfirmed = false
        }
        qmpLock.unlock()
        if changed {
            Stability.journal(
                "balloon actual \(mb)MB desired "
                + "\(desired.map(String.init) ?? "-")MB")
        }
    }

    private func sendBalloon(_ mb: Int) {
        let bytes = mb * 1024 * 1024
        qmpSend("{\"execute\":\"balloon\",\"arguments\":{\"value\":\(bytes)}}\n",
                command: "balloon")
    }

    private(set) static var lastProbeErrno: Int32 = 0

    private static func freePort(preferred: Int,
                                 range: ClosedRange<Int>) -> Int? {
        func available(_ port: Int) -> Bool {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                lastProbeErrno = errno
                return false
            }
            defer { close(fd) }
            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                       socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port)).bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self,
                                     capacity: 1) {
                    bind(fd, $0,
                         socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc != 0 { lastProbeErrno = errno }
            return rc == 0
        }
        if available(preferred) { return preferred }
        for port in range where port != preferred {
            if available(port) { return port }
        }
        return nil
    }

    /// Hard quit via QMP (no guest cooperation).
    func forceStop() {
        // QMP link down (mid-reconnect, qmpFD=-1) while the
        // guest lives: quit used to go nowhere, supervisors
        // were stopped first so no reconnect could deliver
        // it, pending intent was wiped — guest lived
        // forever under shuttingDown, repeat taps no-ops,
        // exit only by killing the app. Queue quit and
        // keep supervisors alive: the reconnect handshake
        // flushes it; deadline branch gives up honestly.
        qmpLock.lock()
        let linkDown = qmpFD < 0
        qmpLock.unlock()
        if linkDown, running {
            qmpLock.lock()
            qmpShuttingDown = true
            qmpQuitDeadline = Date().addingTimeInterval(10)
            qmpLock.unlock()
            Stability.journal(
                "forceStop with QMP down, quit queued for reconnect")
            qmpCommand("quit")
            return
        }
        // Supervisors must not reconnect the links we are
        // about to shutdown; queued quit intent below is
        // flushed by the CURRENT handshake, not a new one.
        stopControlLinks()
        // Quit must reach QEMU BEFORE the shutdown below.
        // qmpCommand writes async on a queue; shutdown()
        // raced it and almost always won, so quit never
        // arrived, the guest lived on, qmpReady stayed
        // true with fd=-1, and a second forceStop silently
        // dropped its quit too — a hung guest with no exit
        // but killing the app. Write quit synchronously
        // (non-blocking, tiny) when the link is ready;
        // when caps have not acked yet, queue it as
        // priority intent and do NOT shutdown the QMP
        // socket — the caps flush delivers it.
        qmpLock.lock()
        qmpShuttingDown = true
        let ready = qmpReady
        let qfd = qmpFD
        qmpLock.unlock()
        var qmpShutdown = true
        if ready, qfd >= 0 {
            let wire = "{\"execute\":\"quit\",\"id\":\"quit\"}\n"
            let bytes = Array(wire.utf8)
            var sentTotal = 0
            bytes.withUnsafeBufferPointer { buf in
                while sentTotal < buf.count {
                    let n = Darwin.send(qfd, buf.baseAddress! + sentTotal,
                                 buf.count - sentTotal,
                                 Int32(MSG_DONTWAIT))
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { break }
                    sentTotal += n
                }
            }
            if sentTotal < bytes.count {
                // Partial/failed sync write (full QMP buffer
                // = wedged QEMU): shutting the socket down
                // here used to lose quit for good. Keep the
                // link open, write quit on the QMP queue so
                // it lands when the buffer drains, and let
                // the supervisor drain until EOF or the
                // 10 s quit deadline.
                Stability.journal(
                    "qmp quit sync write \(sentTotal)/\(bytes.count), queued")
                qmpLock.lock()
                qmpQuitDeadline = Date().addingTimeInterval(10)
                qmpLock.unlock()
                qmpSendNow(wire, fd: qfd)
                qmpShutdown = false
            }
        } else if qfd >= 0 {
            qmpLock.lock()
            qmpQuitDeadline = Date().addingTimeInterval(10)
            qmpLock.unlock()
            qmpCommand("quit")
            qmpShutdown = false
        }
        qmpLock.lock()
        qmpReady = false
        if qmpShutdown { pendingQMP.removeAll() }
        qmpLock.unlock()
        // shutdown, not close: the reader threads are blocked in
        // read() on these fds. Closing would let the fd number be
        // reused (e.g. by VNC) while a reader still holds it, and
        // that reader would steal bytes from the new socket. The
        // engine runs once per process, so leaking the two fds
        // until exit is the safe trade.
        if socketFD >= 0 { shutdown(socketFD, Int32(SHUT_RDWR)); socketFD = -1 }
        if qmpShutdown, qmpFD >= 0 { shutdown(qmpFD, Int32(SHUT_RDWR)); qmpFD = -1 }
    }

    /// QMP-confirmed guest pause state: true only after a
    /// STOP event / query-status says paused, false only
    /// after RESUME / status running, nil while unknown.
    /// Desired owners live in VMController; this is the
    /// guest's own word, so UI/chat never claim «на паузе»
    /// from a merely queued stop command.
    var knownGuestPaused: Bool? {
        qmpLock.lock(); defer { qmpLock.unlock() }
        switch qmpKnownStatus {
        case "paused": return true
        case "running": return false
        default: return nil
        }
    }
    /// Fired on STOP/RESUME events (QMP reader thread).
    var onGuestStateKnown: ((Bool) -> Void)?

    func pause() {
        qmpLock.lock()
        qmpDesiredPaused = true
        let duplicate = qmpInFlight.values.contains {
            $0.command == "stop"
        } || pendingQMP.contains { $0.command == "stop" }
        qmpLock.unlock()
        if !duplicate { qmpCommand("stop") }
    }
    func resume() {
        qmpLock.lock()
        qmpDesiredPaused = false
        pendingQMP.removeAll { $0.command == "stop" }
        let duplicate = qmpInFlight.values.contains {
            $0.command == "cont"
        } || pendingQMP.contains { $0.command == "cont" }
        qmpLock.unlock()
        if !duplicate { qmpCommand("cont") }
    }

    /// COMBO #14: QMP cpu-throttle — vCPUs periodically sleep
    /// `percent` of each 10 ms cycle, cutting guest CPU (and
    /// heat) evenly. Best-effort: a trimmed engine build may
    /// not carry the command; QMP then answers with an error
    /// that the reader thread drains, and the guest-side cgroup
    /// step of the ladder still applies. 0 turns it off.
    func cpuThrottle(percent: Int) {
        let p = min(99, max(0, percent))
        qmpLock.lock()
        let changed = qmpDesiredThrottle != p
        qmpDesiredThrottle = p
        qmpLock.unlock()
        if changed { sendThrottle(p) }
    }

    private func sendThrottle(_ p: Int) {
        qmpSend("{\"execute\":\"cpu-throttle\",\"arguments\":{\"percentage\":\(p)}}\n",
                command: "cpu-throttle")
    }

    /// true means QUEUED for the serial socket, not
    /// delivered: the write runs async and a wedged/dead
    /// guest can still refuse it. A short/failed write is
    /// journaled with byte counts (below) instead of
    /// vanishing; callers that need proof wait for a guest
    /// verdict marker, never for this Bool.
    @discardableResult
    func send(_ text: String) -> Bool {
        let fd = socketFD
        guard fd >= 0, !text.isEmpty else { return false }
        let bytes = Array(text.utf8)
        sendLock.lock()
        // Cap queued bytes: a wedged guest must not grow memory.
        guard sendPendingBytes + bytes.count <= 4_194_304 else {
            sendLock.unlock()
            return false
        }
        sendPendingBytes += bytes.count
        sendLock.unlock()
        sendQueue.async { [weak self] in
            // Full write loop: a partial write silently
            // truncates a guest command mid-line. fd is never
            // closed (number-reuse guard), snapshot is safe.
            var sentTotal = 0
            var writeErrno: Int32 = 0
            bytes.withUnsafeBufferPointer { buf in
                while sentTotal < buf.count {
                    let n = write(fd, buf.baseAddress! + sentTotal,
                                  buf.count - sentTotal)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { writeErrno = errno; break }
                    sentTotal += n
                }
            }
            if sentTotal < bytes.count {
                Stability.journal(
                    "serial write failed sent=\(sentTotal)/\(bytes.count) errno=\(writeErrno): queued command NOT delivered")
            }
            self?.sendLock.lock()
            self?.sendPendingBytes -= bytes.count
            self?.sendLock.unlock()
        }
        return true
    }

    /// MTTCG only pays with >1 vCPU and real JIT. One core,
    /// no-JIT or the TCI extract engine: single-thread TCG,
    /// less heat and no pointless host threads.
    static func accelArg(_ config: VMConfig,
                         mode: EngineMode = .jit) -> String {
        if mode == .tci {
            // Threaded interpreter (--enable-tcg-threaded-
            // interpreter, as UTM SE ships): no executable code
            // cache to prepare, no debugger brk. It is built
            // for MTTCG (one interpreter thread per vCPU, plan
            // caps at 3 cores on a cool 6-core phone);
            // thread=single was the 1.4.2 qemu_init crash
            // config (tb16, 2 cores, 768 MB, no debugger).
            // tb-size holds TB bytecode: capped at 32 MB
            // until TCI boots proven on device (see the
            // normalize caps in start()).
            //
            // split-wx=off explicit for TCI: fork default is
            // already off (accel/tcg/tcg-all.c), but with
            // splitwx=1 the interpreter hits error_fatal
            // "jit split-wx not supported" in qemu_init.
            // Interpreter needs no RX region, no debugger,
            // no brk, no TXM. JIT below is the opposite:
            // split-wx=on is REQUIRED for the debugger
            // protocol (UTM sets it when no JIT entitlement):
            // without it QEMU takes MAP_JIT path and the
            // brk #0x69 region-prepare (legacy.js) never
            // runs — dual-protocol hunk was dead code.
            let tb = min(max(config.effectiveTBSizeMB, 8), 32)
            // Threaded interpreter always multi (UTM SE
            // shape), even 1 vCPU: single was the 1.4.2
            // crash config and is unproven on device.
            return "tcg,thread=multi,tb-size=\(tb),split-wx=off"
        }
        // iOS 26/27 TXM + legacy.js: the code-cache region is
        // prepared through the debugger breakpoint protocol.
        // MTTCG vCPU threads racing into first translation
        // while that region is being prepared is the prime
        // suspect for the crash right after engine start
        // (before the first VNC frame) on iPhone 16. Single-
        // thread TCG until a first frame is proven on device.
        // tb-size capped at 32 MB: legacy.js prepares the
        // region page by page through debugserver (16 KB
        // pages), so 128 MB = 8192 debugger writes before
        // the first instruction — slow enough to look dead
        // or time out. 32 MB = 2048 writes, still a usable
        // code cache for Alpine/XFCE. After a qemu_init
        // crash, auto safe mode drops to 16 MB.
        if #available(iOS 26.0, *),
           JITManager.hasJITEngine {
            // Ladder: 16 MB at levels 1-2, 8 MB from level 3
            // (Stability.crashLadderConfig
            // asks for the same via jitCacheOverrideMB; the cap
            // here is the belt to that braces on the TXM path).
            let level = Stability.crashLadderLevel(
                crashCount: JITManager.qemuInitCrashCount)
            let cap = level >= 3 ? 8 : (level >= 1 ? 16 : 32)
            let tb = min(config.effectiveTBSizeMB, cap)
            return "tcg,thread=single,tb-size=\(tb),split-wx=on"
        }
        // Extract engine is the TCI interpreter even if a
        // caller defaults mode=.jit: split-wx=on is its
        // error_fatal. Cap tb here too (512 MB code cache
        // is jetsam bait, never proven on device).
        if JITManager.engineKind == "extract"
            || JITManager.engineKind == "twin" {
            let tb = min(max(config.effectiveTBSizeMB, 8), 32)
            let thread = config.effectiveCores > 1 ? "multi" : "single"
            return "tcg,thread=\(thread),tb-size=\(tb),split-wx=off"
        }
        let multi = config.effectiveCores > 1 && JITManager.isAvailable
        let tb = min(config.effectiveTBSizeMB, 32)
        return "tcg,thread=\(multi ? "multi" : "single"),tb-size=\(tb),split-wx=on"
    }

    /// Extra virtqueues only pay when vCPUs really run in
    /// parallel. On the iOS 26/27 single-thread TCG path all
    /// vCPUs timeshare one host thread, so cores-many queues
    /// just multiply virtqueue interrupts and guest lock
    /// traffic for zero parallelism.
    private static func virtioQueues(_ config: VMConfig,
                                     mode: EngineMode) -> Int {
        if mode == .jit, JITManager.hasJITEngine {
            if #available(iOS 26.0, *) { return 1 }
        }
        return max(1, config.effectiveCores)
    }

    private static func qemuOptionPath(_ path: String) -> String {
        // QEMU option lists split on commas; a comma in a
        // container path must be doubled, not truncate options.
        path.replacingOccurrences(of: ",", with: ",,")
    }


    static func qemuDataDir(paths: Paths) -> URL {
        paths.disk.deletingLastPathComponent()
            .appendingPathComponent("qemu-data", isDirectory: true)
    }

    /// Self-contained VNC keymap. No include chain: the
    /// include chain is exactly the missing-datadir class
    /// that killed 1.5.50. Written atomically every launch
    /// so a truncated/corrupt copy self-heals.
    static func ensureQemuKeymap(paths: Paths) throws {
        let dir = qemuDataDir(paths: paths)
            .appendingPathComponent("keymaps", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            try Self.enUSKeymap.write(
                to: dir.appendingPathComponent("en-us"),
                atomically: true, encoding: .utf8)
        } catch {
            throw EngineError.qemuDataFailed(
                "keymap en-us не записался: \(error.localizedDescription)")
        }
        Stability.journalNow("qemu keymap en-us ready dir=\(dir.path)")
    }

    static let enUSKeymap = """
    # LinovaVM self-contained en-us for QEMU VNC keysym input
    map 0x409
    Escape 0x01 localstate
    1 0x02
    exclam 0x02 shift
    2 0x03
    at 0x03 shift
    3 0x04
    numbersign 0x04 shift
    4 0x05
    dollar 0x05 shift
    5 0x06
    percent 0x06 shift
    6 0x07
    asciicircum 0x07 shift
    7 0x08
    ampersand 0x08 shift
    8 0x09
    asterisk 0x09 shift
    9 0x0a
    parenleft 0x0a shift
    0 0x0b
    parenright 0x0b shift
    minus 0x0c
    underscore 0x0c shift
    equal 0x0d
    plus 0x0d shift
    BackSpace 0x0e
    Tab 0x0f localstate
    ISO_Left_Tab 0x0f shift
    q 0x10 addupper
    w 0x11 addupper
    e 0x12 addupper
    r 0x13 addupper
    t 0x14 addupper
    y 0x15 addupper
    u 0x16 addupper
    i 0x17 addupper
    o 0x18 addupper
    p 0x19 addupper
    bracketleft 0x1a
    braceleft 0x1a shift
    bracketright 0x1b
    braceright 0x1b shift
    Return 0x1c localstate
    Control_L 0x1d
    a 0x1e addupper
    s 0x1f addupper
    d 0x20 addupper
    f 0x21 addupper
    g 0x22 addupper
    h 0x23 addupper
    j 0x24 addupper
    k 0x25 addupper
    l 0x26 addupper
    semicolon 0x27
    colon 0x27 shift
    apostrophe 0x28
    quotedbl 0x28 shift
    grave 0x29
    asciitilde 0x29 shift
    Shift_L 0x2a
    backslash 0x2b
    bar 0x2b shift
    z 0x2c addupper
    x 0x2d addupper
    c 0x2e addupper
    v 0x2f addupper
    b 0x30 addupper
    n 0x31 addupper
    m 0x32 addupper
    comma 0x33
    less 0x33 shift
    period 0x34
    greater 0x34 shift
    slash 0x35
    question 0x35 shift
    Shift_R 0x36
    KP_Multiply 0x37
    Alt_L 0x38
    space 0x39 localstate
    Caps_Lock 0x3a
    F1 0x3b localstate
    F2 0x3c localstate
    F3 0x3d localstate
    F4 0x3e localstate
    F5 0x3f localstate
    F6 0x40 localstate
    F7 0x41 localstate
    F8 0x42 localstate
    F9 0x43 localstate
    F10 0x44 localstate
    Num_Lock 0x45
    Scroll_Lock 0x46
    KP_Home 0x47
    KP_Up 0x48
    KP_Prior 0x49
    KP_Subtract 0x4a
    KP_Left 0x4b
    KP_Begin 0x4c
    KP_Right 0x4d
    KP_Add 0x4e
    KP_End 0x4f
    KP_Down 0x50
    KP_Next 0x51
    KP_Insert 0x52
    KP_Delete 0x53
    F11 0x57 localstate
    F12 0x58 localstate
    Control_R 0x9d
    KP_Divide 0xb5
    Print 0xb7 localstate
    Sys_Req 0xb7 localstate
    Alt_R 0xb8
    Home 0xc7 localstate
    Up 0xc8 localstate
    Prior 0xc9 localstate
    Left 0xcb localstate
    Right 0xcd localstate
    End 0xcf localstate
    Down 0xd0 localstate
    Next 0xd1 localstate
    Insert 0xd2 localstate
    Delete 0xd3 localstate
    Super_L 0xdb
    Super_R 0xdc
    Menu 0xdd
    KP_Enter 0x9c localstate
    """

    static func arguments(config rawConfig: VMConfig, paths: Paths,
                          mode: EngineMode = .jit,
                          selectedCodePort: Int? = nil) -> [String] {
        var config = rawConfig
        config.sanitize()
        // Diskless Alpine: no root=, network repo, DHCP over slirp.
        // modules= lists what the initramfs must load before switch_root;
        // every name here exists in the netboot initramfs (verified by
        // unpacking initramfs-virt: virtio_blk, virtio_net, virtio-gpu,
        // xhci-hcd, usbhid, hid-generic, squashfs, loop, overlay, vfat).
        // Only load initramfs modules for devices this launch
        // actually has: a headless/no-network TCI boot should
        // not spend interpreted cycles probing GPU/USB/net.
        // Everything else stays reachable via modloop after
        // setup links /lib/modules.
        var modules = ["virtio_blk", "squashfs", "loop",
                       "overlay", "vfat"]
        if config.enableNetwork { modules.append("virtio_net") }
        if config.enableGraphics {
            modules += ["virtio-gpu", "xhci-hcd", "usbhid",
                        "hid-generic"]
        }
        var bootargsList = [
            "console=tty0 console=ttyAMA0,115200",
            "earlycon=pl011,0x9000000",
            "modules=" + modules.joined(separator: ","),
            "pkgs=alpine-base",
            // Less guest work for the JIT to translate: quieter
            // boot logging, no CPU mitigations (meaningless under
            // TCG, they only add guest branches), no watchdog.
            "quiet",
            "loglevel=3",
            "mitigations=off",
            "nowatchdog",
            // Thermal/JIT hygiene: spread timer ticks across vCPUs
            // instead of waking them all at once, no audit subsystem
            // wakeups, no init-on-alloc/free zeroing passes for TCG
            // to translate (local single-user VM; see docs/JIT.md).
            "skew_tick=1",
            "audit=0",
            "init_on_alloc=0",
            "init_on_free=0",
        ]
        if mode == .tci || config.minimalDevices {
            // Minimal shape drops virtio-rng; without
            // trust_cpu a cortex-a72 guest can stall on
            // entropy before login: — and login is the only
            // exit from the minimal shape. Same for TCI.
            // Interpreter-only guest cuts: THP compaction and
            // entropy waits are pure interpreted overhead in a
            // 1 GB diskless VM; trust the emulated CPU RNG and
            // drop the virtio-rng device below.
            bootargsList += ["transparent_hugepage=never",
                             "random.trust_cpu=on",
                             "printk.time=0"]
        }
        if config.enableNetwork {
            // ip=dhcp for the guest's own networking only.
            // No alpine_repo= network URL (1.5.91): the
            // initramfs find_boot_repositories then picks up
            // the .boot_repository markers on the embedded
            // XFCE disk (/dev/vdc1) and the seeded data disk
            // (/dev/vda1), so first launch installs the
            // desktop from inside the app, zero downloads.
            bootargsList += ["ip=dhcp"]
        }
        let bootargs = bootargsList.joined(separator: " ")

        var a: [String] = [
            "qemu-system-aarch64",
            // highmem=off: guest RAM <=1.5 GB, no >4GB PCI window
            // or its page tables to emulate. secure/virtualization
            // stay off (defaults): no TrustZone/EL2 code paths.
            "-machine", "virt,gic-version=3,highmem=off,secure=off,virtualization=off",
            // cpu=max = best TCG emulation, minus two features that
            // only cost heat here: SVE (Alpine/musl binaries take
            // NEON paths; SVE state is huge and TCG translates it
            // slowly) and PMU (perf counters nobody reads, periodic
            // interrupts). Everything else max gives stays.
            // Crash ladder step 3 swaps in cortex-a72 wholesale:
            // sve/pmu properties do not exist on that model and
            // QEMU would refuse the unknown property.
            "-cpu", ["cortex-a72", "max,sve=off,pmu=off"]
                .contains(config.cpuModelOverride ?? "")
                ? config.cpuModelOverride! : "max,sve=off,pmu=off",
            // MTTCG: one host thread per vCPU. No icount (it is
            // incompatible with MTTCG and serialises vCPUs), no
            // one-insn-per-tb. split-wx is explicit in
            // accelArg: on for JIT (brk legacy.js protocol),
            // off for TCI (interpreter, no RX region).
            "-accel", accelArg(config, mode: mode),
            "-smp", "\(config.effectiveCores)",
            "-m", "\(config.memoryMB)",
            "-kernel", paths.kernel.path,
            "-initrd", paths.initrd.path,
            "-append", bootargs,
            // PCI virtio (virtio_pci=y built into the Alpine virt
            // kernel) rather than virtio-mmio transports.
            // cache=writeback: host page cache absorbs guest writes
            // (safe enough for a phone VM; a host crash can lose the
            // last writes). discard/detect-zeroes=unmap keep the
            // sparse disk file actually sparse on APFS.
            // iothread: block IO off the main loop thread.
            "-object", "iothread,id=io1",
            "-drive", "file=\(qemuOptionPath(paths.disk.path)),format=raw,if=none,id=disk0,cache=writeback,discard=unmap,detect-zeroes=unmap,aio=threads,werror=enospc,rerror=report",
            "-device", "virtio-blk-pci,id=blk0,drive=disk0,iothread=io1,num-queues=\(virtioQueues(config, mode: mode))",
            "-drive", "file=\(qemuOptionPath(paths.modloop.path)),format=raw,if=none,id=modloop0,readonly=on,cache=unsafe,aio=threads",
            "-device", "virtio-blk-pci,id=blk1,drive=modloop0,iothread=io1,num-queues=\(virtioQueues(config, mode: mode))",
        ]
        // Embedded offline XFCE disk as /dev/vdc (1.5.91):
        // apkovl + local main/community repositories inside
        // the IPA. Read-only: the guest can never corrupt
        // the baked-in desktop, and an existing data disk
        // repairs its install from here with no network.
        if let xfceDisk = paths.xfceDisk {
            a += [
                "-drive", "file=\(qemuOptionPath(xfceDisk.path)),format=raw,if=none,id=xfce0,readonly=on,cache=unsafe,aio=threads",
                "-device", "virtio-blk-pci,id=blk2,drive=xfce0,iothread=io1,num-queues=\(virtioQueues(config, mode: mode))",
            ]
        }
        a += [
            // NO "-global virtio-pci.disable-legacy=on":
            // a global property is applied to every
            // virtio-pci subclass, and modern-only /
            // non-transitional types (virtio-net-pci on
            // this machine resolves to
            // virtio-net-pci-non-transitional, likewise
            // gpu/rng/balloon/sound/serial) do not expose
            // disable-legacy at all — QEMU dies in
            // qemu_init with "can't apply global
            // virtio-pci.disable-legacy=on: Property
            // 'virtio-net-pci-non-transitional.
            // disable-legacy' not found" (device report
            // 1.5.38, stderr exact). Those devices are
            // already modern-only; transitional blk/net
            // negotiate virtio 1.x with the Alpine
            // kernel. Legacy transport stays available
            // but unused — removing the global is the
            // compatibility fix, not a feature cut.
            "-chardev", "socket,id=ser0,path=\(qemuOptionPath(paths.serialSocket.path)),server=on,wait=off",
            "-serial", "chardev:ser0",
            "-chardev", "socket,id=qmp0,path=\(qemuOptionPath(paths.qmpSocket.path)),server=on,wait=off",
            "-mon", "chardev=qmp0,mode=control",
            "-rtc", "base=utc",
            "-nodefaults",
            "-no-reboot",
        ]
        if !config.minimalDevices, mode != .tci {
            // Entropy, throttled: unthrottled virtio-rng can wake
            // the host constantly; 1 KB/s is plenty for a desktop.
            a += ["-device", "virtio-rng-pci,max-bytes=1024,period=1000"]
        }
        let balloonPresent = !config.minimalDevices && mode != .tci
            && UserDefaults.standard.bool(forKey: "everProvenBoot")
        if balloonPresent {
            // Balloon/QGA are NEW in 1.5.25 and unproven on
            // device: both 1.5.27 launches (JIT+TCI, ladder=1,
            // minimal=false) died in qemu_init with them in
            // the device set. First proven boot runs without
            // them; they join only after a login-proven launch.
            // QEMU-native layers (docs/QEMU-CORE.md): balloon
            // returns guest pages under jetsam pressure instead
            // of only pausing; QGA virtio-serial port is the
            // guest-agent channel (guest-shutdown/fsfreeze/
            // set-time/file API) replacing serial-shell hacks.
            // --disable-guest-agent only cuts host qemu-ga
            // binary, not this device. Socket lives beside
            // the (already relocated, sun_path-safe) QMP one.
            // Instance-tagged like serial/QMP: two LC guests
            // share pid/tmp, fixed QGA name let the second
            // unlink the first guest's live QGA socket.
            let qgaName = paths.qmpSocket.lastPathComponent
                .replacingOccurrences(of: "q.sock", with: "g.sock")
            let qga = paths.qmpSocket
                .deletingLastPathComponent()
                .appendingPathComponent(qgaName)
            a += ["-device",
                  "virtio-balloon-pci,id=balloon0,deflate-on-oom=on,free-page-reporting=on",
                  "-chardev",
                  "socket,id=qga0,path=\(qemuOptionPath(qga.path)),server=on,wait=off",
                  "-device", "virtio-serial-pci,id=virtio-serial0",
                  "-device",
                  "virtserialport,chardev=qga0,name=org.qemu.guest_agent.0"]
        }
        if config.enableNetwork {
            // Wide settings: NAT with or without the SSH forward.
            // No network at all = isolated guest (no netdev device).
            // Bind loopback only: bare "tcp::port" listens on
            // every interface, exposing guest SSH (known
            // gasan/alpine login from SetupScript) to the LAN.
            // Second forward: guest :8080 (code-server
            // preset) on the probed loopback port. The
            // preset used to bind guest 127.0.0.1:8080
            // with no hostfwd at all — installed, running,
            // and unreachable from the iPhone it was for.
            // Loopback-only like SSH/VNC; code-server
            // runs --auth none inside the NAT-isolated
            // guest, reachable only through this forward.
            var netdev = "user,id=net0,ipv6=off,hostname=linovavm"
            if config.sshForwarding {
                netdev += ",hostfwd=tcp:127.0.0.1:\(config.sshPort)-:22"
            }
            netdev += ",hostfwd=tcp:127.0.0.1:\(selectedCodePort ?? 8080)-:8080"
            a += [
                "-netdev", netdev,
                "-device", "virtio-net-pci,id=nic0,netdev=net0,mac=52:54:00:6c:69:6e,romfile=",
            ]
        }
        if config.soundEnabled {
            // Quality guest sound (docs/AUDIO.md): virtio-sound
            // (light, modern ALSA driver snd_virtio in modloop)
            // into QEMU's always-compiled wav audiodev pointed
            // at a FIFO; GuestAudio plays the lossless PCM via
            // AVAudioSourceNode + lock-free ring. Fixed 48 kHz
            // stereo s16 = iPhone native rate, no guest
            // resampling. timer-period/buffer-length are
            // microseconds: 4 ms timer + 20 ms backend buffer
            // (1 ms meant QEMU's audio timer woke 1000x/s even
            // in silence); the adaptive ring target
            // (25-80 ms) absorbs the underrun jitter this
            // creates under TCG instead of a fixed big buffer.
            a += ["-audiodev",
                  "wav,id=snd0,path=\(qemuOptionPath(paths.audioFIFO.path)),timer-period=4000,out.fixed-settings=on,out.frequency=48000,out.channels=2,out.format=s16,out.buffer-length=20000",
                  "-device", "virtio-sound-pci,audiodev=snd0,streams=1"]
        }
        if config.enableGraphics {
            // Graphical display: virtio-gpu rendered by our own VNC
            // client over QEMU's built-in VNC server on loopback.
            // Guest resolution per profile: 1280x720 normally
            // (10% fewer pixels than 1280x800), 960x540 in the
            // Games profile where FPS beats sharpness.
            // docs/GPU.md combo: software 2D device by default.
            // Hardware (experimental, opt-in) switches to the
            // virglrenderer backend: blob+hostmem unlock OpenGL
            // 4.6-class capsets, venus=true adds the Vulkan
            // capset (guest Mesa Venus -> virglrenderer ->
            // MoltenVK -> Metal). hostmem 512M is a window, not
            // an allocation: big enough for 960x540 textures,
            // small enough for a phone. Needs the GPU engine
            // build; minimal engine rejects virtio-gpu-gl-pci.
            // VirGL first (stable stage): venus=false keeps
            // the Vulkan capset out until the user opts into
            // the Venus experiment in Settings.
            let gpuDevice = config.graphicsMode.isHardware
                ? "virtio-gpu-gl-pci,max_outputs=1,hostmem=512M,blob=true,venus=\(config.graphicsMode.venusEnabled),xres=\(min(max(config.displayWidth, 320), 2560)),yres=\(min(max(config.displayHeight, 240), 1600))"
                : "virtio-gpu-pci,max_outputs=1,xres=\(min(max(config.displayWidth, 320), 2560)),yres=\(min(max(config.displayHeight, 240), 1600))"
            a += ["-device", gpuDevice]
            if !config.minimalDevices {
                a += ["-device", "qemu-xhci",
                      "-device", "usb-kbd",
                      "-device", "usb-tablet"]
            }
            // -L points QEMU's data search at our keymaps/
            // en-us (see ensureQemuKeymap); without it VNC
            // fatals on the missing compiled-in datadir.
            // No -k: default en-us is what our keysym client
            // sends, and -L makes that file exist.
            a += ["-L", qemuDataDir(paths: paths).path,
                  "-display", "vnc=127.0.0.1:\(config.vncPort - 5900),lossy=off,non-adaptive=on"]
        } else {
            a += ["-display", "none"]
        }
        return a
    }

    // MARK: - QMP

    private func connectQMP(path: String) {
        let gen = claimLinkGeneration()
        let t = Thread { [weak self] in
            self?.qmpSupervisor(path: path, gen: gen)
        }
        t.name = "qmp-supervisor"
        t.start()
    }

    /// Reconnect loop: connect -> caps handshake (3 s ack
    /// deadline) -> read until EOF -> journal, qmpReady=false
    /// (intent queue takes over again), backoff 0.2->2 s,
    /// repeat while the guest runs. A caps error or a silent
    /// handshake reconnects instead of wedging qmpReady=false
    /// forever; an EOF resets ready so pause/quit queue for
    /// the next handshake instead of writing into a dead fd.
    private func qmpSupervisor(path: String, gen: Int) {
        var delay = 0.2
        var announced = false
        while linksAlive(gen) {
            guard let fd = connectUnixSocket(path: path,
                                             attempts: 1) else {
                if !announced {
                    announced = true
                    Stability.journal(
                        "qmp connect failed errno=\(errno), retrying")
                    onOutput?("\n[QMP нет, переподключаюсь]\n")
                }
                Thread.sleep(forTimeInterval: delay)
                delay = min(delay * 2, 2.0)
                continue
            }
            delay = 0.2
            announced = false
            qmpLock.lock()
            qmpFD = fd
            qmpReady = false
            qmpLock.unlock()
            // Handshake: greeting -> qmp_capabilities -> ack,
            // only then other commands (pending flush in
            // handleQMPLine). Pipelining before the ack could
            // get commands rejected silently.
            qmpSendNow(
                "{\"execute\":\"qmp_capabilities\",\"id\":\"caps\"}\n",
                fd: fd)
            let capsDeadline = Date().addingTimeInterval(3)
            var buf = [UInt8](repeating: 0, count: 4096)
            var line: [UInt8] = []
            while linksAlive(gen) || qmpQuitPending() {
                qmpLock.lock()
                let ready = qmpReady
                let quitDeadline = qmpQuitDeadline
                qmpLock.unlock()
                if let quitDeadline, Date() > quitDeadline {
                    Stability.journal(
                        "qmp quit unconfirmed after 10s, giving up link")
                    qmpLock.lock()
                    qmpQuitDeadline = nil
                    qmpLock.unlock()
                    stopControlLinks()
                    break
                }
                if !ready, !qmpQuitPending(),
                   Date() > capsDeadline {
                    Stability.journal(
                        "qmp caps ack timeout, reconnecting")
                    break
                }
                if ready { qmpWatchdog(fd: fd) }
                var pfd = pollfd(fd: fd,
                                 events: Int16(POLLIN),
                                 revents: 0)
                let pr = poll(&pfd, 1, 500)
                if pr == 0 { continue }
                if pr < 0, errno == EINTR { continue }
                if pr < 0 { break }
                let n = read(fd, &buf, buf.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                for byte in buf[0..<n] {
                    if byte == 0x0A {
                        handleQMPLine(
                            String(decoding: line, as: UTF8.self),
                            fd: fd)
                        line.removeAll(keepingCapacity: true)
                    } else if line.count < 65536 {
                        line.append(byte)
                    }
                }
            }
            qmpLock.lock()
            if qmpFD == fd {
                qmpFD = -1
                qmpReady = false
            }
            // In-flight commands may or may not have run;
            // desired state survives and is re-asserted by
            // status reconcile after the next handshake.
            // EOF with a quit outstanding = guest exited.
            qmpInFlight.removeAll()
            qmpStatusSentAt = nil
            qmpKnownStatus = nil
            if qmpQuitDeadline != nil, !linksAlive(gen) {
                qmpQuitDeadline = nil
            }
            qmpLock.unlock()
            shutdown(fd, Int32(SHUT_RDWR))
            if linksAlive(gen) {
                Stability.journal("qmp link lost, reconnecting")
                Thread.sleep(forTimeInterval: delay)
                delay = min(delay * 2, 2.0)
            }
        }
    }

    private func handleQMPLine(_ line: String, fd: Int32) {
        guard !line.isEmpty,
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(
                with: data) as? [String: Any] else { return }
        if let event = obj["event"] as? String {
            Stability.journal("qmp event \(event)")
            qmpLock.lock()
            if event == "STOP" { qmpKnownStatus = "paused" }
            if event == "RESUME" { qmpKnownStatus = "running" }
            let knownPaused: Bool? = event == "STOP" ? true
                : (event == "RESUME" ? false : nil)
            if event == "SHUTDOWN" { qmpKnownStatus = "shutdown" }
            qmpLock.unlock()
            if let knownPaused { onGuestStateKnown?(knownPaused) }
            if event == "BALLOON_CHANGE",
               let data = obj["data"] as? [String: Any],
               let actual = data["actual"] as? Int {
                noteBalloonActual(bytes: actual)
            }
            reconcileQMPState()
            return
        }
        if let error = obj["error"] as? [String: Any] {
            let id = obj["id"] as? String
            qmpLock.lock()
            let failed = id.flatMap { qmpInFlight.removeValue(forKey: $0) }
            qmpLock.unlock()
            Stability.journal(
                "qmp error \(failed?.command ?? id ?? "?") \(error["class"] ?? "?"): \(error["desc"] ?? "?")")
            // A rejected caps handshake never becomes ready;
            // shutdown wakes the supervisor reader, which
            // reconnects and re-handshakes instead of leaving
            // qmpReady=false (and every pause/quit queued)
            // for the whole session.
            if id == "caps" {
                shutdown(fd, Int32(SHUT_RDWR))
                return
            }
            // stop/cont rejected: bounded immediate retry,
            // then the 15 s status reconcile keeps trying
            // at a sane rate instead of a tight loop.
            if let failed, let id,
               ["stop", "cont", "balloon", "cpu-throttle"]
                   .contains(failed.command),
               failed.retries < 2 {
                qmpLock.lock()
                qmpInFlight[id] = (failed.command, failed.wire,
                                   Date(), failed.retries + 1)
                qmpLock.unlock()
                Stability.journal(
                    "qmp \(failed.command) retry \(failed.retries + 1)")
                qmpSendNow(failed.wire, fd: fd)
            }
            return
        }
        guard obj["return"] != nil else { return }
        let id = obj["id"] as? String
        if id == "caps" {
            qmpLock.lock()
            qmpReady = true
            qmpStatusSentAt = Date()
            qmpLastStatusAt = Date()
            let pending = pendingQMP
            pendingQMP.removeAll()
            for intent in pending {
                if let intentID = intent.id,
                   let command = intent.command {
                    qmpInFlight[intentID] =
                        (command, intent.text, Date(), 0)
                }
            }
            qmpLock.unlock()
            Stability.journal("qmp ready")
            qmpSendNow(
                "{\"execute\":\"query-status\",\"id\":\"status\"}\n",
                fd: fd)
            for intent in pending { qmpSendNow(intent.text, fd: fd) }
            // Desired balloon/throttle survive link loss:
            // in-flight copies died with the old link and
            // nothing re-sent them (latched shrink, lost
            // thermal throttle). Re-assert latest values;
            // dedupe in qmpSend keeps this from doubling a
            // pending intent flushed just above.
            qmpLock.lock()
            let wantBalloon = balloonPresent
                ? qmpDesiredBalloonMB : nil
            let wantThrottle = qmpDesiredThrottle
            qmpLock.unlock()
            if let wantBalloon { sendBalloon(wantBalloon) }
            if let wantThrottle { sendThrottle(wantThrottle) }
            return
        }
        if id == "status" {
            let ret = obj["return"] as? [String: Any]
            qmpLock.lock()
            qmpStatusSentAt = nil
            qmpLastStatusAt = Date()
            if let status = ret?["status"] as? String {
                qmpKnownStatus = status
            } else if let running = ret?["running"] as? Bool {
                qmpKnownStatus = running ? "running" : "paused"
            }
            let known = qmpKnownStatus
            qmpLock.unlock()
            Stability.journal("qmp status \(known ?? "?")")
            reconcileQMPState()
            return
        }
        if id == "balloonq" {
            if let ret = obj["return"] as? [String: Any],
               let actual = ret["actual"] as? Int {
                noteBalloonActual(bytes: actual)
            }
            return
        }
        if id == "quit" {
            qmpLock.lock()
            qmpQuitDeadline = nil
            qmpLock.unlock()
            Stability.journal("qmp ack quit")
            return
        }
        if let id {
            qmpLock.lock()
            let acked = qmpInFlight.removeValue(forKey: id)
            qmpLock.unlock()
            if let acked,
               ["stop", "cont", "system_powerdown",
                "balloon", "cpu-throttle"]
                   .contains(acked.command) {
                Stability.journal("qmp ack \(acked.command)")
                // Ack = target accepted, not RAM returned.
                // Read actual back; watchdog re-asserts on
                // divergence (driver absent/late/OOM).
                if acked.command == "balloon" {
                    qmpLock.lock()
                    balloonAssertAt = Date()
                    qmpLock.unlock()
                    queryBalloon(fd: fd)
                }
            }
        }
    }

    /// Desired vs known guest state. A lost stop leaves a
    /// running guest nobody wants running; a lost cont (or
    /// a born-paused guest) leaves a paused guest under a
    /// running UI. Re-assert at most every 10 s, never
    /// while the same command is in flight/queued, never
    /// during shutdown (poweroff transits paused-looking
    /// states; only exact "paused" heals to cont).
    private func reconcileQMPState() {
        qmpLock.lock()
        var action: String?
        if qmpReady, !qmpShuttingDown, qmpQuitDeadline == nil,
           Date().timeIntervalSince(qmpLastReconcileAt) >= 10 {
            let busy = Set(qmpInFlight.values.map { $0.command })
                .union(pendingQMP.compactMap { $0.command })
            if qmpDesiredPaused, qmpKnownStatus == "running",
               !busy.contains("stop") {
                action = "stop"
            } else if !qmpDesiredPaused,
                      qmpKnownStatus == "paused",
                      !busy.contains("cont") {
                action = "cont"
            }
            if action != nil { qmpLastReconcileAt = Date() }
        }
        qmpLock.unlock()
        if let action {
            Stability.journal("qmp reconcile -> \(action)")
            qmpCommand(action)
        }
    }

    /// Runs on the supervisor thread each poll tick.
    /// Periodic query-status proves the link is alive (a
    /// half-open socket used to look ready forever);
    /// unacked stop/cont retry twice, then the link is
    /// presumed wedged and reconnected — desired state
    /// is re-asserted after the handshake.
    private func qmpWatchdog(fd: Int32) {
        let now = Date()
        var resends: [String] = []
        var reconnect = false
        var askStatus = false
        qmpLock.lock()
        if let sentAt = qmpStatusSentAt,
           now.timeIntervalSince(sentAt) > 5 {
            Stability.journal("qmp status timeout, reconnecting")
            qmpStatusSentAt = nil
            reconnect = true
        } else if qmpStatusSentAt == nil {
            askStatus = true  // requestQMPStatus gates 15 s
        }
        for (id, flight) in Array(qmpInFlight)
        where now.timeIntervalSince(flight.sentAt) > 4 {
            if ["stop", "cont", "balloon", "cpu-throttle"]
                .contains(flight.command) {
                if flight.retries < 2 {
                    qmpInFlight[id] = (flight.command, flight.wire,
                                       now, flight.retries + 1)
                    resends.append(flight.wire)
                    Stability.journal(
                        "qmp \(flight.command) ack timeout, retry \(flight.retries + 1)")
                } else {
                    Stability.journal(
                        "qmp \(flight.command) unconfirmed, reconnecting")
                    qmpInFlight.removeValue(forKey: id)
                    reconnect = true
                }
            } else {
                // powerdown only: drop silently, the 15 s
                // graceful-exit fallback owns that path.
                // Balloon/throttle retry above and their
                // desired state re-asserts after reconnect.
                qmpInFlight.removeValue(forKey: id)
            }
        }
        qmpLock.unlock()
        for wire in resends { qmpSendNow(wire, fd: fd) }
        // Balloon divergence: desired set, actual read
        // back far from it, ack long past. Re-assert up
        // to 3x20 s (driver may load late), then say so
        // once — never claim a shrink that did not happen.
        qmpLock.lock()
        var balloonResend: Int?
        var balloonGiveUp = false
        if balloonPresent, qmpReady, !qmpShuttingDown,
           let desired = qmpDesiredBalloonMB,
           let actual = qmpKnownBalloonMB,
           abs(actual - desired) > 32,
           now.timeIntervalSince(balloonAssertAt) >= 20 {
            if balloonRetries < 3 {
                balloonRetries += 1
                balloonAssertAt = now
                balloonResend = desired
            } else if !balloonUnconfirmed {
                balloonUnconfirmed = true
                balloonGiveUp = true
            }
        }
        qmpLock.unlock()
        if let balloonResend {
            Stability.journal(
                "balloon diverged, re-assert \(balloonResend)MB")
            sendBalloon(balloonResend)
        }
        if balloonGiveUp {
            qmpLock.lock()
            let actual = qmpKnownBalloonMB ?? -1
            let desired = qmpDesiredBalloonMB ?? -1
            qmpLock.unlock()
            Stability.journal(
                "balloon unconfirmed by guest actual "
                + "\(actual)MB desired \(desired)MB")
        }
        if reconnect {
            shutdown(fd, Int32(SHUT_RDWR))
            return
        }
        if askStatus { requestQMPStatus(fd: fd) }
    }

    private var qmpLastStatusAt = Date.distantPast
    private func requestQMPStatus(fd: Int32) {
        qmpLock.lock()
        guard qmpReady, qmpStatusSentAt == nil,
              Date().timeIntervalSince(qmpLastStatusAt) >= 15
        else {
            qmpLock.unlock()
            return
        }
        qmpLastStatusAt = Date()
        qmpStatusSentAt = Date()
        qmpLock.unlock()
        qmpSendNow(
            "{\"execute\":\"query-status\",\"id\":\"status\"}\n",
            fd: fd)
    }

    private func qmpCommand(_ command: String) {
        qmpSend("{\"execute\":\"\(command)\"}\n", command: command)
    }

    private func qmpSend(_ text: String, command: String? = nil) {
        guard !text.isEmpty else { return }
        qmpLock.lock()
        // Every command carries an id: anonymous return/
        // error used to be unmatchable, so a rejected
        // stop/cont looked exactly like success.
        var wire = text
        var id: String?
        if let command, wire.hasSuffix("}\n") {
            qmpSeq += 1
            id = "c\(qmpSeq)-\(command)"
            wire = String(wire.dropLast(2))
                + ",\"id\":\"\(id!)\"}\n"
        }
        let ready = qmpReady
        let fd = qmpFD
        if !ready {
            // Pause/stop during qemu_init used to vanish into
            // qmpFD=-1. Queue intent; connectQMP flushes it
            // after qmp_capabilities, in order.
            // quit/stop are never dropped by the cap: a
            // queue full of throttle/balloon updates used
            // to silently eat the quit. Evict the oldest
            // non-priority entry instead.
            // State commands dedupe: a queued shrink must
            // not apply after a later inflate queued behind
            // it (pressure flapping filled the queue and the
            // inflate was the one dropped).
            if command == "balloon" || command == "cpu-throttle" {
                pendingQMP.removeAll { $0.command == command }
            }
            let priority = command == "quit" || command == "stop"
            if pendingQMP.count >= 16, priority,
               let i = pendingQMP.firstIndex(where: {
                   $0.command != "quit" && $0.command != "stop"
               }) {
                pendingQMP.remove(at: i)
            }
            if pendingQMP.count < 16 || priority {
                pendingQMP.append(
                    QMPIntent(text: wire, id: id, command: command))
            }
            qmpLock.unlock()
            return
        }
        if let id, let command {
            qmpInFlight[id] = (command, wire, Date(), 0)
        }
        qmpLock.unlock()
        guard fd >= 0 else { return }
        qmpSendNow(wire, fd: fd)
    }

    private func qmpSendNow(_ text: String, fd: Int32) {
        let bytes = Array(text.utf8)
        // Own queue, not serial's: a wedged guest console
        // must not block pause/quit behind a stuck serial
        // write, and a full QMP buffer must not freeze UI.
        qmpQueue.async {
            bytes.withUnsafeBufferPointer { buf in
                var sent = 0
                while sent < buf.count {
                    let n = write(fd, buf.baseAddress! + sent,
                                  buf.count - sent)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 {
                        // Ack watchdog retries/reconnects;
                        // journal so the loss is visible.
                        Stability.journal(
                            "qmp write failed errno=\(errno)")
                        return
                    }
                    sent += n
                }
            }
        }
    }

    // MARK: - Serial socket

    private func connectSerial(path: String) {
        let gen = claimLinkGeneration()
        let t = Thread { [weak self] in
            self?.serialSupervisor(path: path, gen: gen)
        }
        t.name = "serial-supervisor"
        t.start()
    }

    /// Same contract as QMP: a failed first connect or a
    /// mid-session EOF used to kill the console forever —
    /// no boot milestones, no login, no first setup, and
    /// send() silently dropping into fd=-1 while callers
    /// reported success. Reconnect with backoff while the
    /// guest runs; socketFD=-1 between links so send()
    /// honestly returns false.
    private func serialSupervisor(path: String, gen: Int) {
        var delay = 0.2
        var announced = false
        while linksAlive(gen) {
            guard let fd = connectUnixSocket(path: path,
                                             attempts: 1) else {
                if !announced {
                    announced = true
                    Stability.journal(
                        "serial connect failed errno=\(errno), retrying")
                    onOutput?("\n[Консоли нет, переподключаюсь]\n")
                }
                Thread.sleep(forTimeInterval: delay)
                delay = min(delay * 2, 2.0)
                continue
            }
            delay = 0.2
            announced = false
            socketFD = fd
            runSerialReader(fd: fd)
            if socketFD == fd { socketFD = -1 }
            shutdown(fd, Int32(SHUT_RDWR))
            if linksAlive(gen) {
                Stability.journal(
                    "serial link lost, reconnecting")
                Thread.sleep(forTimeInterval: delay)
                delay = min(delay * 2, 2.0)
            }
        }
    }

    private func connectUnixSocket(path: String,
                                   attempts: Int = 50) -> Int32? {
        // sun_path is ~104 bytes: a longer path would silently
        // truncate and connect to the wrong socket (or none).
        guard path.utf8.count < 104 else {
            Stability.journal("unix socket path too long")
            return nil
        }
        // QEMU creates the listening sockets during init; retry briefly.
        for _ in 0..<max(1, attempts) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            path.withCString { src in
                withUnsafeMutablePointer(to: &addr.sun_path) { dst in
                    dst.withMemoryRebound(to: CChar.self, capacity: maxLen) {
                        strncpy($0, src, maxLen - 1)
                    }
                }
            }
            let len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, len)
                }
            }
            if rc == 0 { return fd }
            close(fd)
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    /// Synchronous reader: runs on the serial supervisor
    /// thread and returns on EOF so the supervisor can
    /// reconnect. (Was a fire-and-forget thread: EOF was
    /// final.) Batching/UTF-8 carry below unchanged.
    private func runSerialReader(fd: Int32) {
        do {
            var buf = [UInt8](repeating: 0, count: 32768)
            // A multi-byte UTF-8 scalar split across reads used
            // to make String(bytes:) fail and drop the whole
            // chunk (Cyrillic guest output). Carry the
            // incomplete tail into the next read.
            var pending: [UInt8] = []
            pending.reserveCapacity(65536)
            // Batching: every emitted chunk becomes a Task on
            // the main actor plus a String copy. A guest
            // flooding serial (yes, apk upgrade, dmesg) used
            // to enqueue those tasks faster than main could
            // drain them — unbounded queue, unbounded memory,
            // the 32 KB console cap sits after the queue and
            // cannot save it. Coalesce here instead: emit at
            // 64 KB, or when the guest pauses for 16 ms.
            // Interactive echo gains at most 16 ms.
            var pfd = pollfd(fd: fd, events: Int16(POLLIN),
                             revents: 0)
            var batchStart = Date.distantPast
            func emit() {
                // Lossy-decode all but a possible incomplete
                // trailing scalar (<=3 bytes). Binary guest
                // output used to grow pending without bound
                // and re-decode it O(n^2).
                // Empty batch (final emit after the serial
                // socket closed, i.e. guest shutdown): 1...0
                // is a Swift range trap that killed the app
                // on stop. (Claude fixed-44821750.)
                guard !pending.isEmpty else { return }
                var keep = 0
                for back in 1...min(3, pending.count) {
                    let b = pending[pending.count - back]
                    if b & 0xC0 != 0x80 {
                        let need = b >= 0xF0 ? 4 : b >= 0xE0 ? 3
                            : b >= 0xC0 ? 2 : 1
                        if need > back { keep = back }
                        break
                    }
                }
                let cut = pending.count - keep
                guard cut > 0 else { return }
                onOutput?(String(
                        decoding: pending[0..<cut], as: UTF8.self))
                pending.removeFirst(cut)
            }
            while true {
                let n = read(fd, &buf, buf.count)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { break }
                if pending.isEmpty { batchStart = Date() }
                pending.append(contentsOf: buf[0..<n])
                // Size cap, plus age cap: a slow trickle with
                // gaps under 16 ms must not hold output hostage
                // until 64 KB accumulate.
                if pending.count >= 65536
                    || Date().timeIntervalSince(batchStart) > 0.25 {
                    emit()
                    continue
                }
                // More already queued? Keep coalescing without
                // waiting; only a real pause flushes.
                pfd.revents = 0
                let ready = poll(&pfd, 1, 16)
                if ready == 0 { emit() }
                // ready > 0: loop and read more into the batch.
                // ready < 0 (EINTR): loop; read handles it.
            }
            emit()
        }
    }
}
