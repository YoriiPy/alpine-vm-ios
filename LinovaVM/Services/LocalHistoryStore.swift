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

    nonisolated private func recordSync(_ url: URL) {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64,
              size <= Self.maxFileSize,
              let data = try? Data(contentsOf: url) else { return }
        let dir = directory(for: url.lastPathComponent)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let existing = storedRevisions(in: dir, name: url.lastPathComponent)
        if let newest = existing.first,
           let old = try? Data(contentsOf: newest.url), old == data {
            return // unchanged since last revision
        }
        // Epoch millis + original name keeps restore trivial and
        // sorting lexicographic; name may contain "__", parse once.
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let dest = dir.appendingPathComponent("\(stamp)__\(url.lastPathComponent)")
        try? data.write(to: dest, options: .atomic)
        prune(dir: dir, name: url.lastPathComponent)
    }

    func reload() {
        let rootURL = root
        Task.detached(priority: .utility) { [weak self] in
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
    func restore(_ revision: Revision, into folder: URL) {
        let fm = FileManager.default
        let dest = folder.appendingPathComponent(revision.originalName)
        if fm.fileExists(atPath: dest.path) { record(dest) }
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        try? fm.copyItem(at: revision.url, to: dest)
        reload()
    }

    func delete(_ revision: Revision) {
        try? FileManager.default.removeItem(at: revision.url)
        reload()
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
}
