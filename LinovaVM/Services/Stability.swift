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
                try? fh.truncate(atOffset: 0)
                try? fh.seek(toOffset: 0)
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
        // Reserve for QEMU overhead, VNC framebuffer/scratch,
        // virtio-gpu, slirp and the audio ring: RAM+tb exactly
        // equal to available used to pass and jetsam in
        // qemu_main_loop. fitMemory already shrank the plan;
        // this is the fail-closed backstop.
        if availableMB > 0
            && config.memoryMB + config.effectiveTBSizeMB + 192
                > availableMB {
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
        let budget = availableMB > 0
            ? max(384, availableMB - 192) : 960
        let tbCap = 32 // TCI too, until proven on device
        let tb = min(c.effectiveTBSizeMB, tbCap)
        if c.jitCacheOverrideMB == nil || tb < c.effectiveTBSizeMB {
            c.jitCacheOverrideMB = tb
        }
        var shrunk = false
        while c.memoryMB + tb > budget, c.memoryMB > 256 {
            c.memoryMB = c.memoryMB > 1024 ? 1024
                : c.memoryMB > 768 ? 768
                : c.memoryMB > 512 ? 512
                : c.memoryMB > 384 ? 384 : 256
            shrunk = true
        }
        if budget < 768, c.soundEnabled {
            c.soundEnabled = false
            shrunk = true
        }
        guard shrunk else { return (c, nil) }
        return (c, "память подогнана под jetsam-бюджет: "
            + "\(c.memoryMB) МБ RAM, tb \(tb) МБ"
            + (c.soundEnabled ? "" : ", звук выкл"))
    }

    /// 🧠 LocalAI crash risk 0…100 from journal crash lines
    /// with exponential decay (recent crashes weigh more).
    static func crashRisk() -> Int {
        let dates = journalText().split(separator: "\n").compactMap {
            line -> Date? in
            guard line.contains("crash")
                    || line.contains("engine error"),
                  let stamp = line.split(separator: " ").first
            else { return nil }
            return isoFormatter.date(from: String(stamp))
        }
        return LocalAI.crashRisk(crashDates: dates)
    }

    /// Crash-recovery ladder level from consecutive qemu_init
    /// crashes: 0 = normal launch, 1...3 = escalating shrink.
    /// One fixed auto-safe config repeated forever was a loop:
    /// if that exact config also died in qemu_init, every next
    /// launch repeated the same crash with nothing new tried.
    static func crashLadderLevel(crashCount: Int) -> Int {
        min(3, max(0, crashCount))
    }

    /// Launch config for a ladder level. Each step only shrinks
    /// (never grows a small setup), touches launch-only fields,
    /// and leaves the saved profile alone; the counter resets on
    /// the first qemu_init success (Engine), so a proven engine
    /// returns to the full profile by itself.
    /// - 1: safe mode + no sound, tb-size 16 MB.
    /// - 2: tb-size 8 MB, RAM <=384 MB, 640x360, no SSH forward
    ///   (one less slirp listener), no dynamic resolution.
    /// - 3: RAM <=256 MB, cortex-a72 instead of cpu=max (fewer
    ///   TCG features to translate), minimal devices (no USB
    ///   xhci/kbd/tablet, no virtio-rng): framebuffer still
    ///   shows over VNC, input is serial-console only — this
    ///   step proves engine+kernel, it is not a desktop.
    static func crashLadderConfig(_ config: VMConfig, level: Int)
        -> (config: VMConfig, reason: String) {
        var c = safeModeConfig(config)
        c.soundEnabled = false
        switch level {
        case 2:
            c.jitCacheOverrideMB = 8
            c.memoryMB = min(384, c.memoryMB)
            if c.displayWidth > 640 {
                c.displayOverrideWidth = 640
                c.displayOverrideHeight = 360
            }
            c.sshForwarding = false
            c.dynamicResolution = false
            return (c, "лестница восстановления, ступень 2/3: tb-size 8 МБ, 1 ядро, до 384 МБ, 640×360, без звука и SSH")
        case 3...:
            c.jitCacheOverrideMB = 8
            c.memoryMB = min(256, c.memoryMB)
            if c.displayWidth > 640 {
                c.displayOverrideWidth = 640
                c.displayOverrideHeight = 360
            }
            c.sshForwarding = false
            c.dynamicResolution = false
            c.cpuModelOverride = "cortex-a72"
            c.minimalDevices = true
            return (c, "лестница восстановления, ступень 3/3: tb-size 8 МБ, 1 ядро cortex-a72, до 256 МБ, минимум устройств (ввод только через серийную консоль)")
        default:
            c.jitCacheOverrideMB = 16
            return (c, "лестница восстановления, ступень 1/3: tb-size 16 МБ, 1 ядро, без звука")
        }
    }
}
