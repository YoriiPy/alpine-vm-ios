import CryptoKit
import Foundation
import Combine

/// STEAL (JetBrains Local History): per-file revisions outside git,
/// so "I broke one config" is fixed in seconds instead of rolling
/// back a whole disk snapshot. Host-side first step: every file in
/// the Inbox is revisioned when it appears/changes, before deletion
/// and before a restore, so a restore is itself undoable. Revisions
/// live in Application Support (not Documents) to keep the Files
/// app clean, are deduplicated by content hash, capped per file,
/// and skip large files — history must never become the disk hog.
@MainActor
final class LocalHistoryStore: ObservableObject {
    struct Revision: Identifiable {
        let id: String          // stored file path
        let originalName: String
        let date: Date
        let size: Int64
        var url: URL { URL(fileURLWithPath: id) }
        nonisolated init(id: String, originalName: String,
                         date: Date, size: Int64) {
            self.id = id
            self.originalName = originalName
            self.date = date
            self.size = size
        }
        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
    }

    static let maxRevisionsPerFile = 20
    static let maxFileSize: Int64 = 10 * 1024 * 1024
    /// Total budget across *all* files. Per-file caps alone
    /// (20 × 10 MB) still allowed unbounded growth via many
    /// distinct file names; oldest revisions are trimmed
    /// once the whole store passes this.
    static let maxTotalBytes: Int64 = 100 * 1024 * 1024

    @Published private(set) var revisions: [Revision] = []

    nonisolated private var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory,
                                 in: .userDomainMask)[0]
            .appendingPathComponent("LocalHistory", isDirectory: true)
    }

    init() { reload() }

    /// Directory key: hash of the file name, so any name is a safe
    /// path component and same-named files share one history.
    nonisolated private func directory(for name: String) -> URL {
        let digest = SHA256.hash(data: Data(name.utf8))
        let key = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key, isDirectory: true)
    }

    /// Record the current content of `url` as a revision unless the
    /// newest revision already holds identical bytes.
    func record(_ url: URL) {
        // Reading/comparing up to 10 MB per inbox file on the
        // main actor froze Inbox opening. Work in background,
        // publish via reload() afterwards.
        Task.detached(priority: .utility) { [weak self] in
            self?.recordSync(url)
            await MainActor.run { self?.reload() }
        }
    }

    /// Synchronous record for callers that are about to destroy
    /// the file (delete/restore): the async record() could read
    /// it after removal and the promised undo would not exist.
    /// True only when an undo revision really holds these bytes
    /// (already-identical newest counts); >10 MB or a failed
    /// write is an honest false, never a silent skip.
    @discardableResult
    func recordNow(_ url: URL) -> Bool { recordSync(url) }

    @discardableResult
    nonisolated private func recordSync(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64,
              size <= Self.maxFileSize,
              let data = try? Data(contentsOf: url) else { return false }
        let dir = directory(for: url.lastPathComponent)
        do {
            try fm.createDirectory(at: dir,
                                   withIntermediateDirectories: true)
        } catch { return false }
        let existing = storedRevisions(in: dir, name: url.lastPathComponent)
        if let newest = existing.first,
           let old = try? Data(contentsOf: newest.url), old == data {
            return true // unchanged; undo revision already holds it
        }
        // Epoch millis + original name keeps restore trivial and
        // sorting lexicographic; name may contain "__", parse once.
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let dest = dir.appendingPathComponent("\(stamp)__\(url.lastPathComponent)")
        do { try data.write(to: dest, options: .atomic) }
        catch { return false }
        let written = (try? fm.attributesOfItem(atPath: dest.path))?[.size]
            as? Int64 ?? -1
        guard written == Int64(data.count) else {
            try? fm.removeItem(at: dest)
            return false
        }
        prune(dir: dir, name: url.lastPathComponent)
        enforceBudget(protecting: dest)
        return true
    }

    func reload() {
        let rootURL = root
        Task.detached(priority: .utility) { [weak self] in
            // Enforce the total budget on load too, so a store
            // that grew past it before this cap existed (or via
            // many names between records) is trimmed, not just
            // reported.
            self?.enforceBudget(protecting: nil)
            let fm = FileManager.default
            try? fm.createDirectory(at: rootURL,
                                    withIntermediateDirectories: true)
            let dirs = (try? fm.contentsOfDirectory(
                at: rootURL, includingPropertiesForKeys: nil)) ?? []
            let found: [Revision] = dirs.flatMap { dir -> [Revision] in
                let files = (try? fm.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
                return files.compactMap { self?.parse($0) }
            }.sorted { $0.date > $1.date }
            await MainActor.run { self?.revisions = found }
        }
    }

    /// Restore a revision into `folder`, first recording whatever
    /// currently sits there so the restore can be undone.
    ///
    /// Atomicity: the revision is copied to a temp file in the
    /// same folder and swapped in with replaceItemAt. The old
    /// code removed the original first and copied second, so a
    /// failed copy lost both; it also recorded the original
    /// via async record(), which could read it after deletion.
    /// Order here matters: copy to temp *before* recording the
    /// current file, because recording enforces the total
    /// budget and could trim the very revision being restored.
    enum RestoreOutcome {
        /// undoSaved: the replaced file is itself in history.
        /// hadCurrent false = nothing was replaced.
        case restored(undoSaved: Bool, hadCurrent: Bool)
        case failed(String)
    }

    @discardableResult
    func restore(_ revision: Revision, into folder: URL) -> RestoreOutcome {
        let fm = FileManager.default
        let dest = folder.appendingPathComponent(revision.originalName)
        guard fm.fileExists(atPath: revision.url.path) else {
            return .failed("версия уже удалена из истории")
        }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let tmp = folder.appendingPathComponent(
            ".linovavm-restore-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmp) }
        do {
            try fm.copyItem(at: revision.url, to: tmp)
            let copied = (try? fm.attributesOfItem(atPath: tmp.path))?[.size]
                as? Int64 ?? -1
            let source = (try? fm.attributesOfItem(
                atPath: revision.url.path))?[.size] as? Int64 ?? -2
            guard copied == source else {
                return .failed("копия версии не совпала по размеру")
            }
            // Synchronous undo snapshot of the current file
            // (record() is detached/async — too late here).
            // Its result is reported: a >10 MB or unwritable
            // current file has NO undo, and the UI must say so
            // instead of promising one.
            let hadCurrent = fm.fileExists(atPath: dest.path)
            let undoSaved = hadCurrent ? recordSync(dest) : false
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: tmp,
                                         backupItemName: nil, options: [])
            } else {
                try fm.moveItem(at: tmp, to: dest)
            }
            reload()
            return .restored(undoSaved: undoSaved,
                             hadCurrent: hadCurrent)
        } catch {
            // Copy/swap failed: dest was never removed, the
            // original is still exactly where it was.
            return .failed("не удалось заменить файл, оригинал на месте")
        }
    }

    /// True only when the revision file is really gone.
    @discardableResult
    func delete(_ revision: Revision) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: revision.url)
        let gone = !fm.fileExists(atPath: revision.url.path)
        reload()
        return gone
    }

    // MARK: - Internals

    nonisolated private func parse(_ url: URL) -> Revision? {
        let name = url.lastPathComponent
        guard let sep = name.range(of: "__"),
              let stamp = Int64(name[..<sep.lowerBound]) else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Revision(id: url.path,
                        originalName: String(name[sep.upperBound...]),
                        date: Date(timeIntervalSince1970: Double(stamp) / 1000),
                        size: Int64(size))
    }

    nonisolated private func storedRevisions(in dir: URL, name: String) -> [Revision] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.compactMap { parse($0) }
            .filter { $0.originalName == name }
            .sorted { $0.date > $1.date }
    }

    nonisolated private func prune(dir: URL, name: String) {
        let all = storedRevisions(in: dir, name: name)
        for extra in all.dropFirst(Self.maxRevisionsPerFile) {
            try? FileManager.default.removeItem(at: extra.url)
        }
    }

    /// Trim oldest revisions until the whole store fits
    /// maxTotalBytes. Two passes: first revisions that are
    /// not the newest for their file (losing them keeps one
    /// undo step per file), then — only if many distinct
    /// files still overflow — the oldest newest-per-file.
    /// `protecting` (the revision just recorded) is never
    /// deleted by the pass that created it.
    nonisolated private func enforceBudget(protecting: URL?) {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        let all: [Revision] = dirs.flatMap { dir -> [Revision] in
            let files = (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return files.compactMap { parse($0) }
        }
        var total = all.reduce(Int64(0)) { $0 + $1.size }
        guard total > Self.maxTotalBytes else { return }
        // Newest revision id per (directory, original name).
        var newest: [String: Revision] = [:]
        for rev in all {
            let key = rev.url.deletingLastPathComponent().path
                + "/" + rev.originalName
            if let cur = newest[key], cur.date >= rev.date { continue }
            newest[key] = rev
        }
        let newestIDs = Set(newest.values.map(\.id))
        let oldestFirst = all.sorted { $0.date < $1.date }
        let passes = [
            oldestFirst.filter { !newestIDs.contains($0.id) },
            oldestFirst.filter { newestIDs.contains($0.id) },
        ]
        for candidates in passes {
            for rev in candidates {
                if total <= Self.maxTotalBytes { return }
                if let protecting, rev.url.path == protecting.path {
                    continue
                }
                if (try? fm.removeItem(at: rev.url)) != nil {
                    total -= rev.size
                }
            }
        }
    }
}
