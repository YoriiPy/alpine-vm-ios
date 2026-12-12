import Foundation
import Combine

/// STEAL (Telegram Saved Messages): an inbox folder that is the
/// single obvious place for files moving iOS <-> guest.
/// Files land in Documents/Inbox (visible in the Files app),
/// can be imported with the document picker, shared back out,
/// and pushed into the guest over the serial console as base64 —
/// works before SSH is installed, no network needed.
/// Serial transfer is for small files; big ones should use SCP.
@MainActor
final class InboxStore: ObservableObject {
    struct Item: Identifiable {
        var id: String { url.path }
        let url: URL
        let size: Int64
        var name: String { url.lastPathComponent }
        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
    }

    @Published private(set) var items: [Item] = []
    /// Local History: every inbox file is revisioned on change,
    /// before deletion and before restore (see LocalHistoryStore).
    let history = LocalHistoryStore()
    static let serialLimit: Int64 = 2 * 1024 * 1024

    var folder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    init() { reload() }

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        items = urls.map { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return Item(url: url, size: Int64(size))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // Capture edits made outside the app (Files app, guest
        // round-trip); identical content is deduplicated inside.
        for item in items { history.record(item.url) }
    }

    func importFile(from src: URL) {
        let fm = FileManager.default
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        // Never import a file bigger than free space: filling
        // the disk to zero breaks the guest disk and snapshots.
        // Regular files only: a folder/symlink reports size 0 or
        // nil and copyItem would recurse unbounded past the guard.
        let values = try? src.resourceValues(
            forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values?.isRegularFile == true,
              let srcSize = values?.fileSize else { return }
        let free = (try? folder.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
        // Keep a reserve: filling exactly to zero breaks the
        // guest disk and snapshots just as surely as overflow.
        let reserve: Int64 = 64 * 1024 * 1024
        guard Int64(srcSize) + reserve <= free else { return }
        var dest = folder.appendingPathComponent(src.lastPathComponent)
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            let base = src.deletingPathExtension().lastPathComponent
            let ext = src.pathExtension
            dest = folder.appendingPathComponent(
                ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        try? fm.copyItem(at: src, to: dest)
        reload()
    }

    func delete(_ item: Item) {
        history.record(item.url) // deletion stays undoable
        try? FileManager.default.removeItem(at: item.url)
        reload()
    }

    func restore(_ revision: LocalHistoryStore.Revision) {
        history.restore(revision, into: folder)
        reload()
    }

    /// Shell lines that recreate the file in ~/Inbox inside the
    /// guest. Base64 in 512-char chunks over serial; the guest
    /// only needs coreutils/busybox base64, present in Alpine.
    func guestTransferLines(for item: Item) -> [String]? {
        // Capped read: metadata size can lie (file grew, symlink),
        // so never allocate the whole file before checking length.
        guard item.size <= Self.serialLimit,
              !item.name.contains("\n"), !item.name.contains("\r"),
              let handle = try? FileHandle(forReadingFrom: item.url),
              let data = try? handle.read(
                  upToCount: Int(Self.serialLimit) + 1),
              Int64(data.count) <= Self.serialLimit else { return nil }
        let b64 = data.base64EncodedString()
        let safeName = item.name.replacingOccurrences(of: "'", with: "_")
        var lines = ["mkdir -p ~/Inbox && cat > ~/Inbox/'\(safeName)'.b64 <<'ALPINE_EOF'"]
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let end = b64.index(idx, offsetBy: 512, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<end]))
            idx = end
        }
        lines.append("ALPINE_EOF")
        lines.append("base64 -d ~/Inbox/'\(safeName)'.b64 > ~/Inbox/'\(safeName)' && rm ~/Inbox/'\(safeName)'.b64 && ls -l ~/Inbox/'\(safeName)'")
        return lines
    }
}
