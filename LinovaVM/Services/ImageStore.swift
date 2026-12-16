import Foundation
import CryptoKit

/// One downloadable Alpine image pack in the built-in store
/// (FEATURES top-5 no-name idea: готовые образы с возобновляемой
/// загрузкой и sha256). Every pack is the official Alpine aarch64
/// netboot trio for the virt kernel flavour:
/// - vmlinuz-virt + initramfs-virt: direct kernel boot, diskless.
/// - modloop-virt: full kernel module squashfs, attached read-only
///   as /dev/vdb (initramfs alone has no ext4, no sound, ...).
struct ImagePack: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    /// Path segment under .../alpine/<channel>/releases/aarch64/netboot
    let channel: String
    let detail: String
    let approxMB: Int
    let badge: String
}

/// Downloads and verifies Alpine image packs, stores them in
/// Documents (visible in the Files app). The default pack keeps the
/// historic flat layout in Documents root so existing installs and
/// disks keep working; other packs live in Documents/Images/<id>/.
/// Integrity: each file must clear a minimum size (a truncated or
/// HTML error page never boots) and its SHA-256 is recorded in a
/// manifest at download time; «Проверить» re-hashes and compares.
/// Downloads resume once from URLSession resume data and fall back
/// to a public mirror if the CDN fails.
actor ImageStore {
    static let catalog: [ImagePack] = [
        ImagePack(id: "alpine-321", title: "Alpine 3.21",
                  channel: "v3.21",
                  detail: "Проверенная версия проекта, XFCE ставится пресетом",
                  approxMB: 35, badge: "стабильная"),
        ImagePack(id: "alpine-stable", title: "Alpine latest-stable",
                  channel: "latest-stable",
                  detail: "Свежий стабильный релиз Alpine, ядро и пакеты новее",
                  approxMB: 37, badge: "новая"),
        ImagePack(id: "alpine-edge", title: "Alpine edge",
                  channel: "edge",
                  detail: "Разработческая ветка: самое свежее, возможны сюрпризы",
                  approxMB: 37, badge: "эксперимент"),
    ]
    /// Public Alpine mirrors in many countries + our own GitHub
    /// Releases mirror. If one domain is blocked or LocalDevVPN
    /// breaks its DNS route, the next mirror is tried automatically.
    /// All serve the identical official files; SHA-256 is recorded.
    private static let mirrors = [
        "https://dl-cdn.alpinelinux.org/alpine",
        "https://mirror.yandex.ru/mirrors/alpine",
        "https://mirror.leaseweb.com/alpine",
        "https://mirror.math.princeton.edu/pub/alpinelinux",
        "https://mirrors.tuna.tsinghua.edu.cn/alpine",
        "https://mirrors.ustc.edu.cn/alpine",
        "https://ams.edge.kernel.org/alpine",
        "https://mirrors.dotsrc.org/alpine",
        "https://ftp.halifax.rwth-aachen.de/alpine",
        "https://mirror1.hs-esslingen.de/pub/Mirrors/alpine",
        "https://ftp.acc.umu.se/mirror/alpinelinux.org",
        "https://mirror.csclub.uwaterloo.ca/alpine",
    ]
    private static let activeKey = "activeImagePack"
    /// (file name, minimum plausible bytes, expected bytes,
    /// hard maximum bytes) — kernel ~9.7 MB, initrd ~8.7 MB,
    /// modloop ~16.4 MB at 3.21. The maximum is a hard cap
    /// enforced *during* the download: a broken/compromised
    /// mirror must not be able to fill the phone with an
    /// unbounded body (previously only a minimum was checked,
    /// so any size above it was accepted and kept).
    private static let files: [(name: String, minBytes: Int64,
                                expectedBytes: Int64, maxBytes: Int64)] = [
        ("vmlinuz-virt", 5_000_000, 12_000_000, 32_000_000),
        ("initramfs-virt", 4_000_000, 12_000_000, 32_000_000),
        ("modloop-virt", 8_000_000, 24_000_000, 64_000_000),
    ]
    /// Free space that must remain after the pack lands:
    /// filling the volume to zero breaks the guest disk and
    /// snapshots (same reasoning as InboxStore's reserve).
    private static let freeSpaceReserve: Int64 = 128 * 1024 * 1024

    private let fm = FileManager.default
    private(set) var activePackID: String

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.activeKey)
        activePackID = Self.catalog.first { $0.id == saved }?.id
            ?? Self.catalog[0].id
    }

    var activePack: ImagePack {
        Self.catalog.first { $0.id == activePackID } ?? Self.catalog[0]
    }

    var documents: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    var diskPath: URL { documents.appendingPathComponent("alpine-disk.img") }
    var sharedFolder: URL { documents.appendingPathComponent("Shared", isDirectory: true) }
    var snapshotsFolder: URL { documents.appendingPathComponent("Snapshots", isDirectory: true) }
    /// Shortest writable directory wins: sun_path is 104
    /// bytes and LiveContainer container paths are long.
    /// tmp is usually shortest, but Caches/Documents win in
    /// some LC modes — measure, never assume. Pid suffix:
    /// two LC guests sharing a tmp must not unlink each
    /// other's live serial/QMP sockets.
    static var socketDirectory: URL {
        let fm = FileManager.default
        var dirs = [fm.temporaryDirectory]
        for kind in [FileManager.SearchPathDirectory.cachesDirectory,
                     .documentDirectory,
                     .applicationSupportDirectory] {
            if let u = fm.urls(for: kind, in: .userDomainMask).first {
                dirs.append(u)
            }
        }
        return dirs.min {
            $0.path.utf8.count < $1.path.utf8.count
        } ?? fm.temporaryDirectory
    }
    /// Per-instance tag, not pid alone: two LiveContainer
    /// guests share one host process/pid, and pid-named
    /// sockets made the second launch unlink the first
    /// guest's live serial/QMP sockets. 8 hex chars keep
    /// sun_path short.
    private let instanceTag =
        String(UUID().uuidString.prefix(8)).lowercased()
    private var pidTag: String { instanceTag }
    var serialSocket: URL {
        Self.socketDirectory
            .appendingPathComponent("lv\(pidTag)s.sock")
    }
    var qmpSocket: URL {
        Self.socketDirectory
            .appendingPathComponent("lv\(pidTag)q.sock")
    }
    /// FIFO the QEMU wav audiodev writes guest PCM into
    /// (see GuestAudio); tmp, never persisted.
    var audioFIFO: URL {
        Self.socketDirectory.appendingPathComponent(
            "lv\(pidTag).fifo")
    }

    private func folder(for pack: ImagePack) -> URL {
        // Default pack: historic flat Documents layout (compat).
        pack.id == Self.catalog[0].id
            ? documents
            : documents.appendingPathComponent("Images/\(pack.id)",
                                               isDirectory: true)
    }

    var kernelPath: URL { folder(for: activePack).appendingPathComponent("vmlinuz-virt") }
    var initrdPath: URL { folder(for: activePack).appendingPathComponent("initramfs-virt") }
    var modloopPath: URL { folder(for: activePack).appendingPathComponent("modloop-virt") }

    private func fileSize(_ url: URL) -> Int64 {
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func isReady(_ pack: ImagePack) -> Bool {
        let dir = folder(for: pack)
        return Self.files.allSatisfy {
            let size = fileSize(dir.appendingPathComponent($0.name))
            return size >= $0.minBytes && size <= $0.maxBytes
        }
    }

    /// Free bytes on the volume holding Documents. Unknown
    /// free space reads as 0 (fail safe, like Stability), so
    /// the caller reports an honest "not enough space"
    /// instead of starting a download that dies halfway.
    private func freeBytes() -> Int64 {
        let values = try? documents.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func requireSpace(expectedBytes: Int64) throws {
        let free = freeBytes()
        let needed = expectedBytes + Self.freeSpaceReserve
        guard free >= needed else {
            throw ImageStoreError.notEnoughSpace(
                neededMB: Int(needed / 1_000_000),
                freeMB: Int(free / 1_000_000))
        }
    }

    var isImageReady: Bool { isReady(activePack) }

    /// Installed packs and their on-disk size, for the store UI.
    func installedPacks() -> [String: Int64] {
        var out: [String: Int64] = [:]
        for pack in Self.catalog where isReady(pack) {
            let dir = folder(for: pack)
            out[pack.id] = Self.files.reduce(Int64(0)) {
                $0 + fileSize(dir.appendingPathComponent($1.name))
            }
        }
        return out
    }

    func setActivePack(_ id: String) {
        guard Self.catalog.contains(where: { $0.id == id }) else { return }
        activePackID = id
        UserDefaults.standard.set(id, forKey: Self.activeKey)
    }

    /// Embedded Alpine (1.5.30): CI bakes the v3.21 netboot
    /// trio into the IPA (scripts/fetch-embedded-alpine.sh),
    /// so the first launch seeds Documents from the bundle
    /// with zero network. LocalDevVPN (StikDebug JIT) kills
    /// plain internet; before this, downloading the distro
    /// meant toggling VPNs and the half-alive tunnel after
    /// the swap crashed qemu_init. Returns true only when
    /// bytes actually came from the network — a seeded or
    /// already-installed pack must not trigger the 15 s
    /// post-download VPN pause.
    @discardableResult
    func downloadImages(progress: @escaping @Sendable (Double) -> Void) async throws -> Bool {
        try await downloadPack(activePack, progress: progress)
    }

    @discardableResult
    func downloadPack(_ pack: ImagePack,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> Bool {
        // Already installed AND hash-verified against its
        // manifest: nothing to do, and nothing re-blessed.
        // Size alone never proves a trio: latest-stable/edge
        // move under us, so a size-plausible leftover can be
        // last month's kernel beside today's modloop.
        if isReady(pack),
           (try? verifyPack(pack, recordLegacy: false)) == true {
            progress(1)
            return false
        }
        // Embedded trio first (default pack): also repairs a
        // ready-but-unverified/corrupt trio with no network.
        if try seedEmbedded(pack) {
            progress(1)
            return false
        }
        let dir = folder(for: pack)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        sweepSeedTemps(in: dir)
        // The trio is one atomic unit on the network too.
        // The old loop skipped size-plausible files and
        // re-downloaded only the missing piece from today's
        // channel, then writeManifest hashed whatever mix
        // landed and blessed it: new kernel + old modloop
        // boots to dead modules and looks like a QEMU crash.
        // Alpine publishes no per-file .sha256 in netboot/,
        // so consistency comes from fetching all three in
        // one session, pinned to one mirror (mirrors sync
        // at different times), staged beside the live trio,
        // swapped with backups, manifest written last from
        // the staged hashes. A failed/killed download never
        // touches the live files.
        try requireSpace(expectedBytes: Self.files.reduce(Int64(0)) {
            $0 + $1.expectedBytes
        })
        let weights = [0.28, 0.25, 0.47]
        var done = 0.0
        let tag = UUID().uuidString
        var staged: [(tmp: URL, dest: URL, name: String)] = []
        var entries: [Manifest.Entry] = []
        var pinHost: String? = nil
        do {
            for (index, file) in Self.files.enumerated() {
                try requireSpace(expectedBytes: file.expectedBytes)
                let tmp = dir.appendingPathComponent(
                    ".\(file.name).dl-\(tag)")
                let base = done
                let weight = weights[index]
                pinHost = try await downloadWithFallback(
                    pack: pack, file: file.name,
                    minBytes: file.minBytes,
                    maxBytes: file.maxBytes,
                    pinHost: pinHost, to: tmp) {
                    progress(base + $0 * weight)
                }
                staged.append((tmp,
                               dir.appendingPathComponent(file.name),
                               file.name))
                entries.append(Manifest.Entry(
                    name: file.name, bytes: fileSize(tmp),
                    sha256: try sha256(of: tmp)))
                done += weight
                progress(done)
            }
        } catch {
            for s in staged { try? fm.removeItem(at: s.tmp) }
            throw error
        }
        try swapStagedTrio(pack, staged: staged, entries: entries,
                           backupMarker: ".dl-old-\(tag)")
        progress(1)
        return true
    }

    /// Swap a staged trio over the live files with backups
    /// and rollback, then write the manifest last from the
    /// staged entries (never re-hashed from whatever
    /// landed): a kill mid-swap leaves a mix the pre-boot
    /// verify catches, not a blessed one. Shared by the
    /// embedded seed and the network download.
    private func swapStagedTrio(
        _ pack: ImagePack,
        staged: [(tmp: URL, dest: URL, name: String)],
        entries: [Manifest.Entry],
        backupMarker: String
    ) throws {
        let dir = folder(for: pack)
        var backups: [(backup: URL, dest: URL)] = []
        var placed: [URL] = []
        do {
            for s in staged where fm.fileExists(atPath: s.dest.path) {
                let backup = dir.appendingPathComponent(
                    ".\(s.name)\(backupMarker)")
                try fm.moveItem(at: s.dest, to: backup)
                backups.append((backup, s.dest))
            }
            for s in staged {
                try fm.moveItem(at: s.tmp, to: s.dest)
                placed.append(s.dest)
            }
        } catch {
            for dest in placed { try? fm.removeItem(at: dest) }
            for b in backups where !fm.fileExists(atPath: b.dest.path) {
                try? fm.moveItem(at: b.backup, to: b.dest)
            }
            for s in staged { try? fm.removeItem(at: s.tmp) }
            throw error
        }
        for b in backups { try? fm.removeItem(at: b.backup) }
        try writeManifest(pack, entries: entries)
    }

    /// Seed the default pack from the trio baked into the IPA
    /// (embedded-* in the bundle root). Guest bundle first:
    /// inside LiveContainer Bundle.main is the host and its
    /// root holds LiveContainer's files, not ours. Every file
    /// is size-checked and SHA-256-verified against the
    /// embedded manifest before copying; any mismatch returns
    /// false and the caller falls back to the network mirrors
    /// instead of booting a corrupt kernel. Only the default
    /// v3.21 pack is embedded; latest-stable/edge still
    /// download (they change under us by design).
    private func seedEmbedded(_ pack: ImagePack) throws -> Bool {
        guard pack.id == Self.catalog[0].id else { return false }
        let bases = [JITManager.guestBundleURL,
                     Bundle.main.bundleURL]
        func embeddedURL(_ name: String) -> URL? {
            for base in bases {
                let url = base.appendingPathComponent(
                    "embedded-\(name)")
                if fm.fileExists(atPath: url.path) { return url }
            }
            return nil
        }
        guard let manifestURL = embeddedURL("alpine-manifest.json"),
              let handle = try? FileHandle(
                forReadingFrom: manifestURL),
              let data = try? handle.read(upToCount: 1_000_001),
              data.count <= 1_000_000,
              let manifest = try? JSONDecoder().decode(
                EmbeddedManifest.self, from: data),
              manifest.packID == pack.id,
              manifest.files.count == Self.files.count else {
            return false
        }
        var sources: [(src: URL, name: String,
                       entry: EmbeddedManifest.Entry)] = []
        var total: Int64 = 0
        for file in Self.files {
            guard let entry = manifest.files.first(
                    where: { $0.name == file.name }),
                  let src = embeddedURL(file.name) else {
                return false
            }
            let size = fileSize(src)
            guard size == entry.bytes,
                  size >= file.minBytes, size <= file.maxBytes,
                  try sha256(of: src) == entry.sha256 else {
                Stability.journalNow(
                    "embedded alpine \(file.name) hash/size mismatch, network fallback")
                return false
            }
            sources.append((src, file.name, entry))
            total += size
        }
        try requireSpace(expectedBytes: total)
        let dir = folder(for: pack)
        try fm.createDirectory(at: dir,
                               withIntermediateDirectories: true)
        sweepSeedTemps(in: dir)
        // Stage the whole trio beside the destinations and
        // re-verify every staged copy before touching a
        // live file. The old per-file copy/remove/move left
        // a mixed-version trio (new kernel, old modloop)
        // when the app died mid-seed, and the size-only
        // isReady blessed it: modules would not load and
        // the failure looked like a QEMU crash. Staged
        // copies that fail their hash never go live; the
        // caller falls back to the network instead.
        let tag = UUID().uuidString
        var staged: [(tmp: URL, dest: URL, name: String)] = []
        do {
            for (src, name, entry) in sources {
                let tmp = dir.appendingPathComponent(
                    ".\(name).seed-\(tag)")
                try fm.copyItem(at: src, to: tmp)
                staged.append((tmp,
                               dir.appendingPathComponent(name),
                               name))
                guard fileSize(tmp) == entry.bytes,
                      try sha256(of: tmp) == entry.sha256 else {
                    Stability.journalNow(
                        "embedded alpine staged \(name) hash mismatch, network fallback")
                    for s in staged { try? fm.removeItem(at: s.tmp) }
                    return false
                }
            }
        } catch {
            for s in staged { try? fm.removeItem(at: s.tmp) }
            throw error
        }
        // Swap with backups (swapStagedTrio): a failure
        // mid-swap restores the previous trio whole instead
        // of leaving a hole where the kernel was. A kill
        // mid-swap can still mix versions, but the manifest
        // is written last from the embedded hashes (never
        // re-hashed from whatever landed), so the pre-boot
        // verify catches the mix and reseeds.
        try swapStagedTrio(pack, staged: staged,
                           entries: sources.map {
            Manifest.Entry(name: $0.entry.name,
                           bytes: $0.entry.bytes,
                           sha256: $0.entry.sha256)
        }, backupMarker: ".seed-old-\(tag)")
        Stability.journalNow(
            "embedded alpine seeded from bundle bytes=\(total) no network, no VPN toggle")
        return isReady(pack)
    }

    /// Remove staged/backup leftovers of a seed the app
    /// died inside (each can hold a whole 35 MB trio in
    /// Documents). Only our own hidden seed names go.
    func sweepSeedTemps() {
        sweepSeedTemps(in: folder(for: activePack))
    }

    private func sweepSeedTemps(in dir: URL) {
        let names = (try? fm.contentsOfDirectory(
            atPath: dir.path)) ?? []
        for name in names
        where name.hasPrefix(".")
            && (name.contains(".seed-") || name.contains(".dl-")) {
            try? fm.removeItem(
                at: dir.appendingPathComponent(name))
        }
    }

    /// Embedded offline XFCE disk (1.5.91): prebuilt apkovl
    /// + local apk repositories baked into the IPA by
    /// scripts/fetch-embedded-xfce.sh. Guest bundle first
    /// (LiveContainer), same as the embedded trio. Verified
    /// against its manifest (size + SHA-256) before use; a
    /// mismatch returns nil and the guest falls back to the
    /// network setup instead of booting a corrupt desktop.
    var embeddedXfceDisk: URL? {
        let bases = [JITManager.guestBundleURL,
                     Bundle.main.bundleURL]
        for base in bases {
            let img = base.appendingPathComponent(
                "embedded-xfce-disk.img")
            let man = base.appendingPathComponent(
                "embedded-xfce-manifest.json")
            guard fm.fileExists(atPath: img.path),
                  let handle = try? FileHandle(
                    forReadingFrom: man),
                  let data = try? handle.read(
                    upToCount: 1_000_001),
                  data.count <= 1_000_000,
                  let manifest = try? JSONDecoder().decode(
                    EmbeddedXfceManifest.self, from: data),
                  manifest.packID == "xfce-offline-321",
                  fileSize(img) == manifest.imageBytes,
                  (try? sha256(of: img)) == manifest.imageSHA256
            else { continue }
            return img
        }
        return nil
    }

    private struct EmbeddedXfceManifest: Codable {
        let packID: String
        let channel: String
        let imageBytes: Int64
        let imageSHA256: String
    }

    /// Seed a blank data disk from the embedded XFCE disk:
    /// first launch then boots straight into the desktop
    /// (apkovl + local repos already on /dev/vda1), zero
    /// downloads. Only a provably blank disk is seeded —
    /// absent, empty, or no MBR signature in the first
    /// sector. An existing disk with user data is never
    /// touched (install-over preserves data); it repairs
    /// from the read-only /dev/vdc copy instead.
    /// Returns true when the disk now holds the embedded
    /// desktop (seeded now or already seeded earlier).
    @discardableResult
    func seedEmbeddedXfceDiskIfBlank() -> Bool {
        guard let src = embeddedXfceDisk else { return false }
        let disk = diskPath
        if fm.fileExists(atPath: disk.path) {
            let size = fileSize(disk)
            if size > 0 {
                guard let fh = try? FileHandle(
                        forReadingFrom: disk),
                      let head = try? fh.read(upToCount: 512),
                      head.count == 512,
                      head[510] != 0x55 || head[511] != 0xAA
                else {
                    // Existing partitioned disk: user data,
                    // never overwrite.
                    return UserDefaults.standard.bool(
                        forKey: "embeddedXfceSeeded")
                }
            }
        }
        do {
            try requireSpace(
                expectedBytes: fileSize(src))
            let tmp = documents.appendingPathComponent(
                ".alpine-disk.seed-\(UUID().uuidString)")
            try fm.copyItem(at: src, to: tmp)
            if fm.fileExists(atPath: disk.path) {
                try fm.removeItem(at: disk)
            }
            try fm.moveItem(at: tmp, to: disk)
            UserDefaults.standard.set(
                true, forKey: "embeddedXfceSeeded")
            Stability.journalNow(
                "embedded xfce disk seeded bytes=\(fileSize(src)) offline desktop")
            return true
        } catch {
            Stability.journalNow(
                "embedded xfce seed failed: \(error)")
            return false
        }
    }

    private struct EmbeddedManifest: Codable {
        struct Entry: Codable {
            let name: String
            let bytes: Int64
            let sha256: String
        }
        let packID: String
        let channel: String
        let files: [Entry]
    }

    /// Re-hash the active pack and compare with the manifest saved
    /// at download time. No manifest (legacy install): record one
    /// from the current files and report unverified-but-recorded.
    func verifyActivePack() throws -> Bool {
        try verifyPack(activePack, recordLegacy: true)
    }

    /// recordLegacy: a manifest-less legacy install gets
    /// one recorded from current files (pre-boot/UI path).
    /// The download path passes false: there, an unverified
    /// trio must be re-fetched whole, never blessed by
    /// hashing whatever mix is on disk.
    private func verifyPack(_ pack: ImagePack,
                            recordLegacy: Bool) throws -> Bool {
        guard isReady(pack) else { throw ImageStoreError.notInstalled }
        let manifestURL = folder(for: pack)
            .appendingPathComponent("image-manifest.json")
        guard let handle = try? FileHandle(
                forReadingFrom: manifestURL),
              let data = try? handle.read(upToCount: 1_000_001),
              data.count <= 1_000_000,
              let manifest = try? JSONDecoder().decode(Manifest.self,
                                                       from: data),
              manifest.packID == pack.id else {
            if recordLegacy { try writeManifest(pack) }
            return false
        }
        // An empty/subset manifest must not verify as "OK".
        guard manifest.files.count == Self.files.count,
              Set(manifest.files.map(\.name))
                == Set(Self.files.map(\.name)) else {
            throw ImageStoreError.hashMismatch("image-manifest.json")
        }
        for entry in manifest.files {
            let url = folder(for: pack).appendingPathComponent(entry.name)
            guard fileSize(url) == entry.bytes,
                  try sha256(of: url) == entry.sha256 else {
                throw ImageStoreError.hashMismatch(entry.name)
            }
        }
        return true
    }

    func deletePack(_ id: String) throws {
        guard id != activePackID,
              let pack = Self.catalog.first(where: { $0.id == id })
        else { return }
        let dir = folder(for: pack)
        if pack.id == Self.catalog[0].id {
            var urls = Self.files.map { dir.appendingPathComponent($0.name) }
            urls.append(dir.appendingPathComponent("image-manifest.json"))
            for url in urls where fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
        } else if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
    }

    /// Delete only image files+manifest, never the guest disk.
    func invalidateActivePackFiles() {
        let dir = folder(for: activePack)
        for file in Self.files {
            try? fm.removeItem(
                at: dir.appendingPathComponent(file.name))
        }
        try? fm.removeItem(at: dir.appendingPathComponent(
            "image-manifest.json"))
    }

    func deleteAll() throws {
        let dir = folder(for: activePack)
        var urls = Self.files.map { dir.appendingPathComponent($0.name) }
        urls.append(dir.appendingPathComponent("image-manifest.json"))
        urls.append(diskPath)
        for url in urls where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    // MARK: - Manifest + hashing

    private struct Manifest: Codable {
        struct Entry: Codable {
            let name: String
            let bytes: Int64
            let sha256: String
        }
        let packID: String
        let channel: String
        let downloadedAt: Date
        let files: [Entry]
    }

    /// entries nil: hash whatever is on disk (download
    /// path, no authoritative hashes). The embedded seed
    /// passes the bundle manifest's entries instead, so
    /// the saved manifest is the authority the pre-boot
    /// verify checks against — a mixed trio left by a
    /// kill mid-swap mismatches instead of being blessed
    /// by re-hashing the mix.
    private func writeManifest(_ pack: ImagePack,
                               entries given: [Manifest.Entry]? = nil) throws {
        let dir = folder(for: pack)
        let entries: [Manifest.Entry]
        if let given {
            entries = given
        } else {
            entries = try Self.files.map { file -> Manifest.Entry in
                let url = dir.appendingPathComponent(file.name)
                return Manifest.Entry(name: file.name,
                                      bytes: fileSize(url),
                                      sha256: try sha256(of: url))
            }
        }
        let manifest = Manifest(packID: pack.id, channel: pack.channel,
                                downloadedAt: Date(), files: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(
            to: dir.appendingPathComponent("image-manifest.json"),
            options: .atomic)
    }

    /// Streaming SHA-256: 35 MB never sits in RAM at once.
    private func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20),
              !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: - Download with mirror fallback

    /// Returns the host that served the file so the next
    /// file of the trio pins to the same mirror: mirrors
    /// sync at different times, and kernel from mirror A
    /// plus modloop from mirror B can be two releases.
    /// The pin is a preference, not a lock — if the pinned
    /// mirror dies mid-trio the rest still fall back.
    private func downloadWithFallback(
        pack: ImagePack, file: String, minBytes: Int64,
        maxBytes: Int64, pinHost: String?, to dest: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> String? {
        let path = "\(pack.channel)/releases/aarch64/netboot/\(file)"
        var urls = Self.mirrors.map { "\($0)/\(path)" }
        // Own repository mirror (parent uploads the trio to the
        // alpine-images release): GitHub is often reachable when
        // Alpine domains are blocked.
        urls.append(
            "https://github.com/YoriiPy/alpine-vm-ios/releases/download/alpine-images/\(pack.channel)-\(file)")
        // 🧠 LocalAI ranks mirrors by learned success/speed on
        // this network; unknown mirrors keep curated order.
        let ranked = LocalAI.rankMirrors(urls.compactMap(URL.init(string:)))
        let urlList = ranked.filter { $0.host == pinHost }
            + ranked.filter { $0.host != pinHost }
        var lastError: Error = ImageStoreError.notInstalled
        // Three rounds over all mirrors with backoff: LocalDevVPN
        // (needed for StikDebug JIT) breaks plain downloads for
        // some users, and a transient VPN/DNS failure must not
        // abort the whole 35 MB pack on the first hiccup.
        for round in 0..<3 {
            for url in urlList {
                let started = Date()
                do {
                    try await download(url, to: dest, name: file,
                                       maxBytes: maxBytes,
                                       progress: progress)
                    // Size is validated here, not only by the caller:
                    // a truncated/HTML body from the CDN must fall
                    // back to the mirror, not abort the whole pack.
                    // An oversized body from one mirror likewise
                    // falls back (another mirror may be sane); the
                    // cap already stopped it mid-download.
                    let landed = fileSize(dest)
                    guard landed >= minBytes else {
                        try? fm.removeItem(at: dest)
                        throw ImageStoreError.tooSmall(file)
                    }
                    guard landed <= maxBytes else {
                        try? fm.removeItem(at: dest)
                        throw ImageStoreError.tooLarge(
                            file, limitMB: Int(maxBytes / 1_000_000))
                    }
                    LocalAI.recordMirror(
                        host: url.host ?? "", success: true,
                        seconds: Date().timeIntervalSince(started))
                    return url.host
                } catch {
                    LocalAI.recordMirror(
                        host: url.host ?? "", success: false,
                        seconds: Date().timeIntervalSince(started))
                    lastError = error
                }
            }
            if round < 2 {
                try? await Task.sleep(
                    nanoseconds: UInt64(round + 1) * 2_000_000_000)
            }
        }
        // If every mirror served an oversized body, say so
        // plainly instead of wrapping it as a network failure.
        if let storeError = lastError as? ImageStoreError,
           case .tooLarge = storeError {
            throw storeError
        }
        throw ImageStoreError.network(file, lastError.localizedDescription)
    }

    /// Download with real progress and one resume attempt. The
    /// previous byte-by-byte AsyncBytes loop appended ~35M single
    /// bytes to Data, needlessly slow and memory-hungry on a phone.
    private func download(_ url: URL, to dest: URL, name: String,
                          maxBytes: Int64,
                          progress: @escaping @Sendable (Double) -> Void) async throws {
        let downloader = FileDownloader(name: name, maxBytes: maxBytes,
                                        progress: progress)
        let tmp = try await downloader.download(url)
        // Belt and braces: the downloader cancels past the cap,
        // but never move an oversized temp file into place.
        guard fileSize(tmp) <= maxBytes else {
            try? fm.removeItem(at: tmp)
            throw ImageStoreError.tooLarge(
                name, limitMB: Int(maxBytes / 1_000_000))
        }
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.moveItem(at: tmp, to: dest)
        progress(1)
    }
}

enum ImageStoreError: LocalizedError {
    case tooSmall(String)
    case tooLarge(String, limitMB: Int)
    case notEnoughSpace(neededMB: Int, freeMB: Int)
    case hashMismatch(String)
    case notInstalled
    case httpStatus(Int)
    case network(String, String)

    var errorDescription: String? {
        switch self {
        case .tooSmall(let name):
            return "Файл \(name) скачался обрезанным, попробуй ещё раз"
        case .tooLarge(let name, let limitMB):
            return "Файл \(name) больше допустимых \(limitMB) МБ — зеркало отдаёт что-то не то, загрузка остановлена"
        case .notEnoughSpace(let neededMB, let freeMB):
            return "Мало места для образа: нужно около \(neededMB) МБ с запасом, свободно \(freeMB) МБ. Освободи место и попробуй ещё раз"
        case .hashMismatch(let name):
            return "Образ повреждён: \(name)."
        case .notInstalled:
            return "Образ не установлен"
        case .httpStatus(let code):
            return "Сервер образов ответил HTTP \(code), попробуй ещё раз"
        case .network(let name, let detail):
            return "Не скачался \(name): \(detail)."
        }
    }
}

private final class FileDownloader: NSObject, URLSessionDownloadDelegate {
    private let name: String
    private let maxBytes: Int64
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private var resumeRetries = 0
    /// Set when we cancel for exceeding the cap, so the
    /// resulting NSURLErrorCancelled is reported as tooLarge
    /// and never retried from resume data.
    private var exceededCap = false

    init(name: String, maxBytes: Int64,
         progress: @escaping @Sendable (Double) -> Void) {
        self.name = name
        self.maxBytes = maxBytes
        self.progress = progress
    }

    func download(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 30
            cfg.timeoutIntervalForResource = 600
            cfg.waitsForConnectivity = false
            let session = URLSession(configuration: cfg,
                                     delegate: self, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        // Hard cap during the transfer, not after it: an
        // unbounded body must not fill the disk first and be
        // rejected second. Expected size can lie/be unknown,
        // so written bytes are the authoritative check.
        if totalBytesWritten > maxBytes
            || totalBytesExpectedToWrite > maxBytes {
            if !exceededCap {
                exceededCap = true
                downloadTask.cancel()
            }
            return
        }
        if totalBytesExpectedToWrite > 0 {
            progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // URLSession treats an HTTP 404/500 body as a successful
        // download; without this check an error page would be
        // moved into place as if it were a kernel image.
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            continuation?.resume(
                throwing: ImageStoreError.httpStatus(http.statusCode))
            continuation = nil
            session.finishTasksAndInvalidate()
            return
        }
        // The temp file is deleted when this returns; move it out first.
        let keep = FileManager.default.temporaryDirectory
            .appendingPathComponent("alpine-dl-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: keep)
            continuation?.resume(returning: keep)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if exceededCap {
            continuation?.resume(throwing: ImageStoreError.tooLarge(
                name, limitMB: Int(maxBytes / 1_000_000)))
            continuation = nil
            session.finishTasksAndInvalidate()
            return
        }
        guard let error else { return }
        // One resume attempt from where the connection dropped —
        // 35 MB on mobile data should not restart from zero.
        let resumeData = (error as NSError)
            .userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        if let resumeData, resumeRetries < 5 {
            resumeRetries += 1
            session.downloadTask(withResumeData: resumeData).resume()
            return
        }
        continuation?.resume(throwing: error)
        continuation = nil
        session.finishTasksAndInvalidate()
    }
}
