import Foundation

/// Downloads the official Alpine Linux aarch64 netboot kernel,
/// initramfs and modloop, and stores them in Documents (visible in
/// the Files app). All three are required:
/// - vmlinuz-virt + initramfs-virt: direct kernel boot, diskless mode.
/// - modloop-virt: the full kernel module set as a squashfs image,
///   attached read-only as /dev/vdb. The initramfs carries only a
///   boot subset (no ext4, no sound, ...); the running system mounts
///   modloop to get the rest.
actor ImageStore {
    static let alpineVersion = "3.21"
    private static let base =
        "https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/netboot"
    static let kernelURL = URL(string: "\(base)/vmlinuz-virt")!
    static let initrdURL = URL(string: "\(base)/initramfs-virt")!
    static let modloopURL = URL(string: "\(base)/modloop-virt")!

    private let fm = FileManager.default

    var documents: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    var kernelPath: URL { documents.appendingPathComponent("vmlinuz-virt") }
    var initrdPath: URL { documents.appendingPathComponent("initramfs-virt") }
    var modloopPath: URL { documents.appendingPathComponent("modloop-virt") }
    var diskPath: URL { documents.appendingPathComponent("alpine-disk.img") }
    var sharedFolder: URL { documents.appendingPathComponent("Shared", isDirectory: true) }
    var snapshotsFolder: URL { documents.appendingPathComponent("Snapshots", isDirectory: true) }
    var serialSocket: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("alpine-serial.sock")
    }
    var qmpSocket: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("alpine-qmp.sock")
    }

    var isImageReady: Bool {
        fm.fileExists(atPath: kernelPath.path)
            && fm.fileExists(atPath: initrdPath.path)
            && fm.fileExists(atPath: modloopPath.path)
    }

    func downloadImages(progress: @escaping @Sendable (Double) -> Void) async throws {
        // Weights roughly by size: kernel ~9.7 MB, initrd ~8.7 MB,
        // modloop ~16.4 MB.
        try await download(Self.kernelURL, to: kernelPath) { progress($0 * 0.28) }
        try await download(Self.initrdURL, to: initrdPath) { progress(0.28 + $0 * 0.25) }
        try await download(Self.modloopURL, to: modloopPath) { progress(0.53 + $0 * 0.47) }
        progress(1)
    }

    func deleteAll() throws {
        for url in [kernelPath, initrdPath, modloopPath, diskPath]
        where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    /// Download with real progress. The previous byte-by-byte
    /// AsyncBytes loop appended ~35M single bytes to Data, which is
    /// needlessly slow and memory-hungry on a phone.
    private func download(_ url: URL, to dest: URL,
                          progress: @escaping @Sendable (Double) -> Void) async throws {
        let downloader = FileDownloader(progress: progress)
        let tmp = try await downloader.download(url)
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.moveItem(at: tmp, to: dest)
        progress(1)
    }
}

private final class FileDownloader: NSObject, URLSessionDownloadDelegate {
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?

    init(progress: @escaping @Sendable (Double) -> Void) {
        self.progress = progress
    }

    func download(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { cont in
            continuation = cont
            let session = URLSession(configuration: .default,
                                     delegate: self, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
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
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
        session.finishTasksAndInvalidate()
    }
}
