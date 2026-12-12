import SwiftUI
import AVKit
import AVFoundation
import UniformTypeIdentifiers
import UIKit

/// STEAL (Infuse/VLC): host media library. Video and music that
/// arrive through the Inbox (or the Media folder, visible in the
/// Files app) play natively on iOS with hardware decoding, PiP
/// and background audio — instead of software-rendering every
/// frame inside the emulated guest, which would burn JIT cycles
/// and heat for zero benefit. The guest stores and produces
/// files; the host plays them. Continue-watching positions and
/// playback speed are remembered per file.
@MainActor
final class MediaStore: ObservableObject {
    struct Item: Identifiable {
        var id: String { url.path }
        let url: URL
        let size: Int64
        let isVideo: Bool
        var name: String { url.deletingPathExtension().lastPathComponent }
        nonisolated init(url: URL, size: Int64, isVideo: Bool) {
            self.url = url
            self.size = size
            self.isVideo = isVideo
        }
        var sizeText: String {
            ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var isLoading = false
    /// Scan generation: overlapping reloads (open + delete +
    /// import) used to publish out of order, resurrecting a
    /// just-deleted file as a tappable dead row.
    private var scanGeneration = 0
    private let positionsKey = "mediaPositions"
    private(set) var positions: [String: Double] = [:]

    private static let videoExts: Set<String> = ["mp4", "mov", "m4v"]
    private static let audioExts: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "aiff"]

    var mediaFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Media", isDirectory: true)
    }
    private var inboxFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    init() {
        positions = UserDefaults.standard.dictionary(forKey: positionsKey)
            as? [String: Double] ?? [:]
    }

    func reload() {
        // Scan off the main actor: recursive enumerator over
        // Media+Inbox froze the UI on open (and ran twice:
        // init + onAppear). Publish only the result, and only
        // from the newest scan.
        let folders = [mediaFolder, inboxFolder]
        scanGeneration += 1
        let generation = scanGeneration
        isLoading = true
        Task.detached(priority: .utility) { [weak self] in
            let found = Self.scan(folders: folders)
            await MainActor.run {
                guard let self,
                      self.scanGeneration == generation else { return }
                self.items = found.map {
                    Item(url: $0.url, size: $0.size, isVideo: $0.isVideo)
                }
                self.isLoading = false
            }
        }
    }

    nonisolated private static func scan(folders: [URL])
        -> [(url: URL, size: Int64, isVideo: Bool)] {
        let fm = FileManager.default
        if let first = folders.first {
            try? fm.createDirectory(at: first,
                                    withIntermediateDirectories: true)
        }
        var found: [(url: URL, size: Int64, isVideo: Bool)] = []
        for folder in folders {
            guard let walker = fm.enumerator(
                at: folder,
                includingPropertiesForKeys: [.fileSizeKey,
                                             .isRegularFileKey],
                options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walker {
                if found.count >= 5_000 { break }
                // A folder named movie.mp4 is not media; listing
                // it made swipe-delete recursive.
                guard (try? url.resourceValues(
                    forKeys: [.isRegularFileKey]).isRegularFile)
                    == true else { continue }
                let ext = url.pathExtension.lowercased()
                let isVideo = videoExts.contains(ext)
                guard isVideo || audioExts.contains(ext) else { continue }
                let size = (try? url.resourceValues(
                    forKeys: [.fileSizeKey]).fileSize) ?? 0
                found.append((url: url, size: Int64(size),
                              isVideo: isVideo))
            }
        }
        return found.sorted {
            $0.url.deletingPathExtension().lastPathComponent
                .localizedStandardCompare(
                    $1.url.deletingPathExtension().lastPathComponent)
                == .orderedAscending
        }
    }

    func importFile(from src: URL) {
        // Copy off the main actor: a multi-GB video import used
        // to freeze the whole UI until copyItem returned.
        let folder = mediaFolder
        Task.detached(priority: .utility) { [weak self] in
            let fm = FileManager.default
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            try? fm.createDirectory(at: folder,
                                    withIntermediateDirectories: true)
            var dest = folder.appendingPathComponent(src.lastPathComponent)
            var n = 1
            while fm.fileExists(atPath: dest.path) {
                let base = src.deletingPathExtension().lastPathComponent
                let ext = src.pathExtension
                dest = folder.appendingPathComponent(
                    ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            // Refuse imports that fill the disk under the guest
            // disk/snapshots; copy via a temp file so a failed
            // copy never leaves a truncated "valid" media file.
            let srcSize = (try? src.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0
            let free = (try? folder.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage) ?? 0
            if srcSize > 0, free > 0,
               Int64(srcSize) > free - 512_000_000 {
                await MainActor.run { self?.reload() }
                return
            }
            let tmp = folder.appendingPathComponent(
                ".import-\(UUID().uuidString)")
            if (try? fm.copyItem(at: src, to: tmp)) != nil {
                if (try? fm.moveItem(at: tmp, to: dest)) == nil {
                    try? fm.removeItem(at: tmp)
                }
            }
            await MainActor.run { self?.reload() }
        }
    }

    func delete(_ item: Item) {
        try? FileManager.default.removeItem(at: item.url)
        positions[item.url.path] = nil
        savePositions()
        reload()
    }

    func position(for item: Item) -> Double {
        positions[item.url.path] ?? 0
    }

    func savePosition(_ seconds: Double, for url: URL, duration: Double) {
        // Finished (or barely started) = no resume point.
        if seconds < 5 || (duration > 0 && seconds > duration - 10) {
            positions[url.path] = nil
        } else {
            positions[url.path] = seconds
        }
        savePositions()
    }

    private func savePositions() {
        UserDefaults.standard.set(positions, forKey: positionsKey)
    }
}

/// Player model: one AVPlayer, resume position, per-session speed,
/// position saved every 5 s and on stop. Audio session is
/// .playback so PiP/background audio keep working with the
/// `audio` background mode declared in project.yml.
@MainActor
final class MediaPlayerModel: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var current: MediaStore.Item?
    @Published var speed: Float = 1.0
    private var timeObserver: Any?
    private weak var store: MediaStore?

    func play(_ item: MediaStore.Item, store: MediaStore) {
        stop(save: true)
        self.store = store
        current = item
        try? AVAudioSession.sharedInstance().setCategory(
            .playback, mode: item.isVideo ? .moviePlayback : .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        let avPlayer = AVPlayer(url: item.url)
        player = avPlayer
        let resume = store.position(for: item)
        if resume > 5 {
            avPlayer.seek(to: CMTime(seconds: resume, preferredTimescale: 600))
        }
        avPlayer.rate = speed
        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 5, preferredTimescale: 600),
            queue: .main) { [weak self] time in
            Task { @MainActor in self?.save(at: time.seconds) }
        }
    }

    func setSpeed(_ value: Float) {
        speed = value
        if let player, player.timeControlStatus == .playing {
            player.rate = value
        }
    }

    func stop(save shouldSave: Bool) {
        if let player {
            if shouldSave { save(at: player.currentTime().seconds) }
            if let timeObserver {
                player.removeTimeObserver(timeObserver)
                self.timeObserver = nil
            }
            player.pause()
            // Release the .playback session, or other apps
            // stay ducked/paused after our player is gone.
            try? AVAudioSession.sharedInstance().setActive(
                false, options: .notifyOthersOnDeactivation)
        }
        player = nil
        current = nil
    }

    private func save(at seconds: Double) {
        guard let current, let store, let player else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        store.savePosition(seconds, for: current.url,
                           duration: duration.isFinite ? duration : 0)
    }
}

/// AVPlayerViewController gives native controls, PiP and
/// auto-PiP when leaving the app — no custom player chrome.
struct PlayerControllerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}

struct MediaLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = MediaStore()
    @StateObject private var model = MediaPlayerModel()
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            Group {
                if let player = model.player, let current = model.current {
                    playerPane(player: player, current: current)
                } else if store.items.isEmpty && store.isLoading {
                    // First scan is async: "Пока пусто" used to
                    // flash (and stick in the user's mind) even
                    // with a full library.
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Сканирую медиатеку…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if store.items.isEmpty {
                    emptyState
                } else {
                    list
                }
            }
            .navigationTitle("Медиатека")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Готово") {
                        model.stop(save: true)
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Импорт", systemImage: "plus.circle.fill")
                    }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.movie, .video, .audio],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    urls.forEach { store.importFile(from: $0) }
                }
            }
            .onAppear { store.reload() }
            .onDisappear {
                // Swipe-dismiss bypassed the Done button: the
                // resume position was never saved and playback
                // state was left to deallocation timing.
                model.stop(save: true)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Пока пусто")
                .font(.headline)
            Text("Импортируй видео или музыку кнопкой «+», положи файлы в папку Media через «Файлы» — или пришли их в Инбокс. Играет сам iPhone с аппаратным декодированием, Linux не греется.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }

    private var list: some View {
        List {
            ForEach(store.items) { item in
                Button {
                    model.play(item, store: store)
                } label: {
                    MediaRow(item: item, resume: store.position(for: item))
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button(role: .destructive) {
                        store.delete(item)
                    } label: {
                        Label("Удалить", systemImage: "trash")
                    }
                }
            }
        }
    }

    private func playerPane(player: AVPlayer,
                            current: MediaStore.Item) -> some View {
        VStack(spacing: 0) {
            PlayerControllerView(player: player)
                .frame(maxHeight: .infinity)
                .background(Color.black)
            HStack(spacing: 8) {
                Button {
                    model.stop(save: true)
                    store.reload()
                } label: {
                    Label("К списку", systemImage: "chevron.left.circle.fill")
                }
                .buttonStyle(.bordered)
                Spacer()
                ForEach([Float(0.5), 1.0, 1.5, 2.0], id: \.self) { value in
                    Button(value == 1.0 ? "1×" : "\(value)×") {
                        model.setSpeed(value)
                    }
                    .font(.footnote.monospaced())
                    .buttonStyle(.bordered)
                    .tint(model.speed == value ? .accentColor : .secondary)
                }
            }
            .padding(10)
            Text(current.name)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.bottom, 8)
        }
    }
}

private struct MediaRow: View {
    let item: MediaStore.Item
    let resume: Double
    @State private var thumbnail: UIImage?
    @State private var durationText = ""

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: item.isVideo ? "film" : "music.note")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 72, height: 44)
            .background(Color.secondary.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .lineLimit(2)
                Text(detailText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if resume > 5 {
                    Text("Продолжить с \(timeText(resume))")
                        .font(.footnote)
                        .foregroundStyle(.tint)
                }
            }
            Spacer()
            Image(systemName: "play.circle.fill")
                .font(.title2)
                .foregroundStyle(.tint)
        }
        .task(id: item.id) { await loadMeta() }
    }

    private var detailText: String {
        durationText.isEmpty ? item.sizeText : "\(durationText) · \(item.sizeText)"
    }

    private func timeText(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func loadMeta() async {
        // Row views are reused for other items: never keep the
        // previous file's thumbnail/duration (or block its load).
        // .task(id:) cancels this on reuse, but a cancelled
        // await still returns a value — without the checks a
        // slow thumbnail for the old file landed on the new
        // row and stuck there (its own load saw thumbnail set).
        thumbnail = nil
        durationText = ""
        let wantedID = item.id
        let asset = AVURLAsset(url: item.url)
        if let duration = try? await asset.load(.duration),
           duration.seconds.isFinite, duration.seconds > 0,
           !Task.isCancelled, item.id == wantedID {
            durationText = timeText(duration.seconds)
        }
        guard item.isVideo, thumbnail == nil,
              !Task.isCancelled else { return }
        let url = item.url
        let loaded = await Task.detached(priority: .utility) { () -> UIImage? in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 216, height: 132)
            let time = CMTime(seconds: 1, preferredTimescale: 600)
            guard let cg = try? generator.copyCGImage(at: time, actualTime: nil)
            else { return nil }
            return UIImage(cgImage: cg)
        }.value
        guard !Task.isCancelled, item.id == wantedID else { return }
        thumbnail = loaded
    }
}
