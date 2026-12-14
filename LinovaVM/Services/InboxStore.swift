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

    enum ImportOutcome {
        case imported(String)
        case refused(String)
    }

    /// Every refusal is named: the old void version silently
    /// dropped folders, oversize-vs-free-space and failed
    /// copies, so a picked file simply never appeared.
    @discardableResult
    func importFile(from src: URL) -> ImportOutcome {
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
              let srcSize = values?.fileSize else {
            return .refused("«\(src.lastPathComponent)» — не обычный файл, импорт пропущен.")
        }
        try? fm.createDirectory(at: folder,
                                withIntermediateDirectories: true)
        let free = (try? folder.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage) ?? 0
        // Keep a reserve: filling exactly to zero breaks the
        // guest disk and snapshots just as surely as overflow.
        let reserve: Int64 = 64 * 1024 * 1024
        guard Int64(srcSize) + reserve <= free else {
            return .refused("«\(src.lastPathComponent)» не влез: свободно меньше, чем файл + 64 МБ запаса.")
        }
        var dest = folder.appendingPathComponent(src.lastPathComponent)
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            let base = src.deletingPathExtension().lastPathComponent
            let ext = src.pathExtension
            dest = folder.appendingPathComponent(
                ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        do { try fm.copyItem(at: src, to: dest) } catch {
            try? fm.removeItem(at: dest) // no truncated import
            reload()
            return .refused("«\(src.lastPathComponent)» не скопировался в инбокс.")
        }
        let landed = (try? fm.attributesOfItem(atPath: dest.path))?[.size]
            as? Int64 ?? -1
        guard landed == Int64(srcSize) else {
            try? fm.removeItem(at: dest)
            reload()
            return .refused("«\(src.lastPathComponent)» скопировался не полностью и убран.")
        }
        reload()
        return .imported(dest.lastPathComponent)
    }

    /// Synchronous history record BEFORE removal (the async
    /// record() raced removeItem and could read a deleted
    /// file, so "deletion is undoable" was a coin flip).
    /// Returns the user-facing verdict.
    @discardableResult
    func delete(_ item: Item) -> String {
        let undoSaved = history.recordNow(item.url)
        let fm = FileManager.default
        try? fm.removeItem(at: item.url)
        let gone = !fm.fileExists(atPath: item.url.path)
        reload()
        if !gone { return "«\(item.name)» не удалился, файл на месте." }
        return undoSaved
            ? "«\(item.name)» удалён, версия есть в истории файлов."
            : "«\(item.name)» удалён БЕЗ версии в истории (файл больше 10 МБ или запись не удалась) — откатить нельзя."
    }

    @discardableResult
    func restore(_ revision: LocalHistoryStore.Revision)
        -> LocalHistoryStore.RestoreOutcome {
        let outcome = history.restore(revision, into: folder)
        reload()
        return outcome
    }

    /// Guest folder inbox transfers land in. The serial
    /// shell is root, so this is the old ~/Inbox, spelled
    /// absolute so quoting never eats the tilde.
    static let guestDir = "/root/Inbox"

    /// Capped read for a guest transfer (GuestFiles.transfer
    /// does the sending and the guest-side verification).
    /// Metadata size can lie (file grew, symlink), so never
    /// allocate the whole file before checking length.
    func guestTransferData(for item: Item) -> Data? {
        guard item.size <= Self.serialLimit,
              !item.name.contains("\n"), !item.name.contains("\r"),
              let handle = try? FileHandle(forReadingFrom: item.url),
              let data = try? handle.read(
                  upToCount: Int(Self.serialLimit) + 1),
              Int64(data.count) <= Self.serialLimit else { return nil }
        return data
    }
}
