import Foundation
import Darwin

/// Stability pack: preflight checks, crash journal, safe mode.
/// Everything here is cheap and local — no network, no guest
/// cooperation needed, so it works exactly when things are broken.
enum Stability {
    /// journal() is called from the main actor, the QEMU thread
    /// and the VNC thread; without a lock two appends (or an
    /// append racing the 256 KB truncate) interleave/lose lines.
    private static let journalLock = NSLock()
    private static let journalQueue = DispatchQueue(label: "linovavm.journal", qos: .utility)
    private static let isoFormatter = ISO8601DateFormatter()

    static var journalURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("crash-journal.log")
    }

    /// Append one timestamped line; journal is capped so a crash
    /// loop cannot fill the disk it is supposed to protect.
    static func journal(_ event: String) {
        // Fire-and-forget on a utility queue: callers include the
        // main actor (watchdog), and open/seek/write there is a
        // visible hitch. Order is preserved by the serial queue.
        journalQueue.async { journalSync(event) }
    }

    /// Synchronous journal for the moment before qemu_init:
    /// if the process dies there, the async queue dies with it
    /// and the crash would leave no reason behind.
    static func journalNow(_ event: String) { journalSync(event) }

    private static func journalSync(_ event: String) {
        journalLock.lock()
        defer { journalLock.unlock() }
        // One event = one line: embedded newlines in file names
        // must not forge journal entries or crash-risk signals.
        let flat = event.components(separatedBy: .newlines)
            .joined(separator: " ")
        let line = "\(isoFormatter.string(from: Date())) \(flat)\n"
        let url = journalURL
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            let size = (try? fh.seekToEnd()) ?? 0
            if size > 256 * 1024 {
                // Rotate to the newest half instead of erasing
                // all crash history (risk fell to zero at once).
                let keepFrom = size - 128 * 1024
                try? fh.seek(toOffset: keepFrom)
                let tail = (try? fh.read(upToCount: 128 * 1024))
                    ?? Data()
                try? fh.truncate(atOffset: 0)
                try? fh.seek(toOffset: 0)
                if let nl = tail.firstIndex(of: 10) {
                    try? fh.write(contentsOf:
                        tail[tail.index(after: nl)...])
                }
                try? fh.seekToEnd()
            }
            try? fh.write(contentsOf: Data(line.utf8))
            try? fh.synchronize()
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func journalText() -> String {
        // Journal is append-only; never load it unbounded.
        guard let handle = try? FileHandle(forReadingFrom: journalURL)
        else { return "Журнал пуст" }
        // Append-only journal: read the tail, not ancient history.
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        guard let data = try? handle.read(upToCount: 262_144)
        else { return "Журнал пуст" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Free bytes on the volume holding app data.
    static func freeBytes() -> Int64 {
        let url = FileManager.default.urls(for: .documentDirectory,
                                           in: .userDomainMask)[0]
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        // Unknown free space must not read as infinite in
        // preflight; 0 fails safe with a clear message.
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    /// Preflight before engine start. Returns a user-facing
    /// problem, or nil when safe to boot. Checks: free space
    /// (disk growth + snapshots), disk file sanity (exists or
    /// will be created sparse; a truncated/odd file is flagged),
    /// guest RAM vs actually available memory.
    static func preflight(config: VMConfig, disk: URL) -> String? {
        let free = freeBytes()
        if free < 500 * 1024 * 1024 {
            return "Мало места: \(free / 1024 / 1024) МБ."
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: disk.path),
           let size = attrs[.size] as? Int64, size > 0, size % 512 != 0 {
            journal("disk odd size \(size)")
            return "Диск повреждён."
        }
        let availableMB = Int(os_proc_available_memory() / 1024 / 1024)
        let reserve = memoryReserveMB(config)
        let planned = config.memoryMB
            + config.effectiveTBSizeMB + reserve
        if availableMB > 0, planned > availableMB {
            return "Мало памяти."
        }
        // Unknown budget is not infinite: only a conservative
        // plan may proceed (LiveContainer limits are tighter).
        if availableMB == 0, planned > 1024 {
            return "Мало памяти."
        }
        return nil
    }

    /// Safe mode launch config: minimal everything, software
    /// graphics forced, so a broken profile/GPU experiment can
    /// always boot to a terminal and be fixed from inside.
    static func safeModeConfig(_ config: VMConfig) -> VMConfig {
        var c = config
        c.soundEnabled = false
        c.cpuCores = 1
        // Only shrink: a 256 MB / 640x360 setup must not grow
        // in the mode meant to boot on minimal resources.
        c.memoryMB = min(512, config.memoryMB)
        c.graphicsMode = .software
        if c.displayWidth > 854 {
            c.displayOverrideWidth = 854
            c.displayOverrideHeight = 480
        }
        c.cpuOverride = 1
        c.jitCacheOverrideMB = 32
        return c
    }

    /// Shrink a launch plan to the jetsam budget instead of
    /// refusing to boot: RAM steps down, tb capped, sound
    /// off when tight. Unknown available memory (0) caps the
    /// plan at a conservative 768 MB rather than failing open
    /// at 1024+64 (the attempt-11 TCI jetsam shape).
    static func fitMemory(_ config: VMConfig, mode: EngineMode)
        -> (config: VMConfig, reason: String?) {
        var c = config
        c.sanitize()
        let availableMB = Int(
            os_proc_available_memory() / 1024 / 1024)
        var shrunkLC = false
        var budget = availableMB > 0
            ? max(320, availableMB - memoryReserveMB(c)) : 800
        // LiveContainer: jetsam limit is the HOST's, our
        // increased-memory entitlement is stripped, and
        // os_proc_available_memory in a fresh LC foreground
        // overpromises — guest pages fault in over an hour
        // and jetsam kills mid-work. Hard cap in LC
        // regardless of the reported budget.
        if JITManager.isLiveContainer {
            budget = min(budget, 1024)
            if c.memoryMB > 1024 {
                c.memoryMB = 1024
                shrunkLC = true
            }
        }
        let tbCap = 32 // TCI too, until proven on device
        let tb = min(c.effectiveTBSizeMB, tbCap)
        if c.jitCacheOverrideMB == nil || tb < c.effectiveTBSizeMB {
            c.jitCacheOverrideMB = tb
        }
        var shrunk = shrunkLC
        while c.memoryMB + tb > budget, c.memoryMB > 256 {
            c.memoryMB = c.memoryMB > 1024 ? 1024
                : c.memoryMB > 768 ? 768
                : c.memoryMB > 512 ? 512
                : c.memoryMB > 384 ? 384 : 256
            shrunk = true
        }
        if budget < 900, c.soundEnabled {
            c.soundEnabled = false
            shrunk = true
        }
        guard shrunk else { return (c, nil) }
        return (c, "память подогнана под jetsam-бюджет: "
            + "\(c.memoryMB) МБ RAM, tb \(tb) МБ"
            + (c.soundEnabled ? "" : ", звук выкл"))
    }

    static func memoryReserveMB(_ config: VMConfig) -> Int {
        // LC host process carries LiveContainer itself +
        // other guests' residue; reserve more.
        var reserve = JITManager.isLiveContainer ? 320 : 192
        if config.graphicsMode.isHardware {
            reserve += 256
        }
        if config.enableGraphics {
            let frameMB = max(1, config.displayWidth
                * config.displayHeight * 4 / 1024 / 1024)
            reserve += frameMB * 3
        }
        return reserve
    }

    /// 🧠 Structured crash events only (deep-II topics
    /// 04/20): one source for LocalAI risk and readiness.
    /// The flattened CrashDoctor report and the word
    /// "crash" in ordinary journal lines are not events;
    /// one recovery used to count two or three times, and
    /// a report line alone deducted readiness points.
    static func crashDates() -> [Date] {
        var dates: [Date] = []
        for line in journalText().split(separator: "\n") {
            guard line.contains("recovered after crash/kill")
                    || line.contains("qemu_init rc=")
                        && !line.contains("qemu_init rc=0"),
                  let stamp = line.split(separator: " ").first,
                  let date = isoFormatter.date(from: String(stamp))
            else { continue }
            if let last = dates.last,
               abs(date.timeIntervalSince(last)) < 2 { continue }
            dates.append(date)
        }
        return dates
    }

    static func crashRisk() -> Int {
        LocalAI.crashRisk(crashDates: crashDates())
    }

    /// Crashes inside the window — readiness "recent"
    /// means recent, not every crash since install.
    static func recentCrashCount(days: Double = 7) -> Int {
        let cutoff = Date().addingTimeInterval(-days * 86_400)
        return crashDates().filter { $0 >= cutoff }.count
    }

    /// Crash-recovery ladder level from consecutive qemu_init
    /// crashes: 0 = normal launch, 1...3 = escalating shrink.
    /// One fixed auto-safe config repeated forever was a loop:
    /// if that exact config also died in qemu_init, every next
    /// launch repeated the same crash with nothing new tried.
    static func crashLadderLevel(crashCount: Int) -> Int {
        min(4, max(0, crashCount))
    }

    /// Launch config for a ladder level. Each step only shrinks
    /// (never grows a small setup), touches launch-only fields,
    /// and leaves the saved profile alone; the counter resets on
    /// the first qemu_init success (Engine), so a proven engine
    /// returns to the full profile by itself.
    /// - 1: safe mode + no sound, tb-size 16 MB.
    /// - 2: tb-size 16 MB, RAM <=512 MB, 640x360, no SSH
    ///   forward (one less slirp listener), no dyn. res.
    /// - 3: RAM <=384 MB, cortex-a72 instead of cpu=max (fewer
    ///   TCG features to translate), minimal devices (no USB
    ///   xhci/kbd/tablet, no virtio-rng): framebuffer still
    ///   shows over VNC, input is serial-console only — this
    ///   step proves engine+kernel, it is not a desktop.
    static func crashLadderConfig(_ config: VMConfig, level: Int)
        -> (config: VMConfig, reason: String) {
        var c = safeModeConfig(config)
        c.soundEnabled = false
        switch level {
        case 4...:
            // Terminal experiment, not another identical retry:
            // no display/network/sound/USB, simplest CPU/RAM.
            // Serial console still proves engine+kernel; if this
            // dies, cause is engine/image/host, not a device.
            c.jitCacheOverrideMB = 8
            c.memoryMB = min(256, c.memoryMB)
            c.sshForwarding = false
            c.dynamicResolution = false
            c.cpuModelOverride = "cortex-a72"
            c.minimalDevices = true
            c.enableGraphics = false
            c.enableNetwork = false
            return (c, "лестница восстановления, ступень 4/4: минимум без экрана и сети, cortex-a72, до 256 МБ")
        case 2:
            // Floors raised (1.5.42): 384 MB/256 MB starved
            // the TCI guest so the first frame came later
            // than any wait budget — shrinking past the
            // working set is not a recovery experiment.
            c.jitCacheOverrideMB = 16
            c.memoryMB = min(512, c.memoryMB)
            if c.displayWidth > 640 {
                c.displayOverrideWidth = 640
                c.displayOverrideHeight = 360
            }
            c.sshForwarding = false
            c.dynamicResolution = false
            return (c, "лестница восстановления, ступень 2/3: tb-size 16 МБ, 1 ядро, до 512 МБ, 640×360, без звука и SSH")
        case 3...:
            c.jitCacheOverrideMB = 8
            c.memoryMB = min(384, c.memoryMB)
            if c.displayWidth > 640 {
                c.displayOverrideWidth = 640
                c.displayOverrideHeight = 360
            }
            c.sshForwarding = false
            c.dynamicResolution = false
            c.cpuModelOverride = "cortex-a72"
            c.minimalDevices = true
            return (c, "лестница восстановления, ступень 3/3: tb-size 8 МБ, 1 ядро cortex-a72, до 384 МБ, минимум устройств (ввод только через серийную консоль)")
        default:
            c.jitCacheOverrideMB = 16
            return (c, "лестница восстановления, ступень 1/3: tb-size 16 МБ, 1 ядро, без звука")
        }
    }
}
