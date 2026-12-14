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
/// A–B loop state (STEAL: VLC tap-cycle + mpv ab-loop-count).
/// Pure value type: tap sets A, then B, then clears; a segment
/// shorter than 0.5 s is refused (A stays armed) instead of
/// mpv's silent reorder — on touch UI an honest refusal beats
/// a loop the user did not ask for. `repeats` is mpv semantics:
/// nil = forever, N = N returns to A (segment plays N+1 times);
/// `repeatsLeft` is the live counter, reset to `repeats` on
/// reopen, never persisted mid-count.
struct ABLoop: Codable, Equatable {
    var a: Double?
    var b: Double?
    var repeats: Int?
    var repeatsLeft: Int?
    var updatedAt: Double = 0

    enum TapResult: Equatable {
        case setA, setB, cleared, tooClose
    }

    var isArmed: Bool { a != nil && b != nil }

    mutating func tap(now: Double, duration: Double) -> TapResult {
        guard now.isFinite, now >= 0 else { return .tooClose }
        if a == nil {
            a = now
            b = nil
            repeatsLeft = repeats
            return .setA
        }
        if b == nil {
            // B clamped off the very end: a boundary observer
            // at duration may never fire before DidPlayToEnd.
            let end = duration.isFinite && duration > 0
                ? min(now, max(0, duration - 0.25)) : now
            guard let start = a, end >= start + 0.5 else {
                return .tooClose
            }
            b = end
            repeatsLeft = repeats
            return .setB
        }
        a = nil
        b = nil
        repeatsLeft = repeats
        return .cleared
    }

    /// Boundary hit at B. Returns true when playback must jump
    /// back to A. A manual seek far past B must not loop
    /// (mpv rule): only a hit within ±1 s of B counts. When
    /// repeats run out playback continues past B; points stay
    /// visible and the next tap clears them.
    mutating func boundaryHit(now: Double) -> Bool {
        guard let start = a, let end = b, end >= start + 0.5,
              abs(now - end) <= 1.0 else { return false }
        if let left = repeatsLeft {
            guard left > 0 else { return false }
            repeatsLeft = left - 1
        }
        return true
    }

    /// Hostile/stale storage gate: a file replaced under the
    /// same path must not inherit a loop past its end.
    func validated(duration: Double) -> ABLoop? {
        guard let start = a, start.isFinite, start >= 0 else {
            return nil
        }
        if let end = b {
            guard end.isFinite, end >= start + 0.5 else { return nil }
            if duration.isFinite, duration > 0, end > duration {
                return nil
            }
        }
        var copy = self
        if let r = copy.repeats, !(1...100).contains(r) {
            copy.repeats = nil
        }
        copy.repeatsLeft = copy.repeats
        return copy
    }
}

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
    /// Last import/delete verdict. Imports used to fail in
    /// silence (disk reserve, copy, move) — the list was just
    /// shorter and the user could not tell why.
    @Published private(set) var importStatus = ""
    /// Scan generation: overlapping reloads (open + delete +
    /// import) used to publish out of order, resurrecting a
    /// just-deleted file as a tappable dead row.
    private var scanGeneration = 0
    private let positionsKey = "mediaPositions"
    private let speedsKey = "mediaSpeeds"
    private let loopsKey = "mediaLoops"
    private(set) var positions: [String: Double] = [:]
    private var speeds: [String: Double] = [:]
    private var loops: [String: ABLoop] = [:]
    /// Per-file dictionaries are capped: a library churned for
    /// a year must not grow UserDefaults without bound. Loops
    /// evict oldest-first by updatedAt; positions/speeds are
    /// tiny and simply drop arbitrary entries past the cap.
    private static let perFileCap = 200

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
        speeds = UserDefaults.standard.dictionary(forKey: speedsKey)
            as? [String: Double] ?? [:]
        if let data = UserDefaults.standard.data(forKey: loopsKey),
           let decoded = try? JSONDecoder().decode(
               [String: ABLoop].self, from: data) {
            loops = decoded
        }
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

    /// Drop control characters and path tricks. lastPathComponent
    /// is usually clean; a crafted name with a newline is not.
    nonisolated static func safeMediaName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let cleaned = base.unicodeScalars.filter { scalar in
            scalar.value >= 32 && scalar.value != 127
                && scalar != "/" && scalar != "\\"
        }
        var name = String(String.UnicodeScalarView(cleaned))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name == "." || name == ".." { name = "" }
        if name.isEmpty { name = "import" }
        if name.count > 180 { name = String(name.prefix(180)) }
        return name
    }

    nonisolated static func isInsideLibrary(_ url: URL, roots: [URL]) -> Bool {
        let path = url.standardizedFileURL.path
        return roots.contains { root in
            let base = root.standardizedFileURL.path
            return path == base || path.hasPrefix(base + "/")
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
            let safe = Self.safeMediaName(src.lastPathComponent)
            var dest = folder.appendingPathComponent(safe)
            var n = 1
            let base = (safe as NSString).deletingPathExtension
            let ext = (safe as NSString).pathExtension
            while fm.fileExists(atPath: dest.path), n < 500 {
                dest = folder.appendingPathComponent(
                    ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
                n += 1
            }
            if fm.fileExists(atPath: dest.path) {
                let stamp = UUID().uuidString
                dest = folder.appendingPathComponent(
                    ext.isEmpty ? stamp : "\(stamp).\(ext)")
            }
            // Refuse imports that fill the disk under the guest
            // disk/snapshots; copy via a temp file so a failed
            // copy never leaves a truncated "valid" media file.
            let srcSize = (try? src.resourceValues(
                forKeys: [.fileSizeKey]).fileSize) ?? 0
            let free = (try? folder.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage) ?? 0
            let name = src.lastPathComponent
            if srcSize > 0, free > 0,
               Int64(srcSize) > free - 512_000_000 {
                await MainActor.run {
                    self?.importStatus =
                        "❌ «\(name)» не импортирован: не хватает места (нужен запас 512 МБ под диск Linux)."
                    self?.reload()
                }
                return
            }
            let tmp = folder.appendingPathComponent(
                ".import-\(UUID().uuidString)")
            var verdict: String
            do {
                try fm.copyItem(at: src, to: tmp)
                let landed = (try? fm.attributesOfItem(
                    atPath: tmp.path))?[.size] as? Int64 ?? -1
                if srcSize > 0, landed != Int64(srcSize) {
                    try? fm.removeItem(at: tmp)
                    verdict = "❌ «\(name)» скопировался не полностью и убран."
                } else {
                    try fm.moveItem(at: tmp, to: dest)
                    verdict = "✅ «\(dest.lastPathComponent)» в медиатеке."
                }
            } catch {
                try? fm.removeItem(at: tmp)
                verdict = "❌ «\(name)» не импортирован: ошибка копирования."
            }
            await MainActor.run {
                self?.importStatus = verdict
                self?.reload()
            }
        }
    }

    func noteImportFailure() {
        importStatus = "❌ Импорт не удался: файлы не выбраны."
    }

    func delete(_ item: Item) {
        // Items come from our scan, but a stale row must not
        // delete an arbitrary URL if the model is ever wrong.
        guard Self.isInsideLibrary(item.url, roots: [mediaFolder, inboxFolder])
        else {
            importStatus = "❌ Удаление отклонено: файл вне медиатеки."
            return
        }
        let fm = FileManager.default
        try? fm.removeItem(at: item.url)
        guard !fm.fileExists(atPath: item.url.path) else {
            importStatus = "❌ «\(item.url.lastPathComponent)» не удалился, файл на месте."
            reload()
            return
        }
        importStatus = "«\(item.url.lastPathComponent)» удалён."
        positions[item.url.path] = nil
        speeds[item.url.path] = nil
        loops[item.url.path] = nil
        savePositions()
        saveSpeeds()
        saveLoops()
        reload()
    }

    /// Per-file speed (the file header always promised it;
    /// until now speed was per-session and lost on reopen).
    func speed(for item: Item) -> Float {
        let saved = speeds[item.url.path] ?? 1.0
        return [0.5, 1.0, 1.5, 2.0].contains(saved)
            ? Float(saved) : 1.0
    }

    func saveSpeed(_ value: Float, for url: URL) {
        if value == 1.0 {
            speeds[url.path] = nil
        } else {
            speeds[url.path] = Double(value)
            trim(&speeds)
        }
        saveSpeeds()
    }

    func loop(for item: Item, duration: Double) -> ABLoop? {
        loops[item.url.path]?.validated(duration: duration)
    }

    func saveLoop(_ loop: ABLoop?, for url: URL) {
        if var loop, loop.a != nil {
            loop.updatedAt = Date().timeIntervalSince1970
            loops[url.path] = loop
            while loops.count > Self.perFileCap,
                  let oldest = loops.min(by: {
                      $0.value.updatedAt < $1.value.updatedAt
                  })?.key {
                loops[oldest] = nil
            }
        } else {
            loops[url.path] = nil
        }
        saveLoops()
    }

    private func trim(_ dict: inout [String: Double]) {
        while dict.count > Self.perFileCap,
              let any = dict.keys.first {
            dict[any] = nil
        }
    }

    private func saveSpeeds() {
        UserDefaults.standard.set(speeds, forKey: speedsKey)
    }

    private func saveLoops() {
        if let data = try? JSONEncoder().encode(loops) {
            UserDefaults.standard.set(data, forKey: loopsKey)
        }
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
            trim(&positions)
        }
        savePositions()
    }

    private func savePositions() {
        UserDefaults.standard.set(positions, forKey: positionsKey)
    }
}

/// Player model: one AVPlayer, resume position, per-file speed
/// and A–B loop, position saved every 5 s and on stop. Audio
/// session is .playback so PiP/background audio keep working
/// with the `audio` background mode declared in project.yml.
@MainActor
final class MediaPlayerModel: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published private(set) var current: MediaStore.Item?
    @Published var speed: Float = 1.0
    @Published private(set) var loop = ABLoop()
    /// Transient hint ("B слишком близко к A"), cleared on
    /// the next successful tap.
    @Published private(set) var loopHint: String?
    private var timeObserver: Any?
    private var boundaryObserver: Any?
    private var endObserver: NSObjectProtocol?
    private weak var store: MediaStore?
    /// Guards the seek back to A: boundary hits arriving
    /// while a loop seek is in flight must not stack.
    private var loopSeekInFlight = false

    func play(_ item: MediaStore.Item, store: MediaStore) {
        stop(save: true)
        self.store = store
        current = item
        speed = store.speed(for: item)
        loopHint = nil
        try? AVAudioSession.sharedInstance().setCategory(
            .playback, mode: item.isVideo ? .moviePlayback : .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        let avPlayer = AVPlayer(url: item.url)
        player = avPlayer
        // defaultRate: the native play button in
        // AVPlayerViewController starts at defaultRate, not
        // at a rate set while paused — without this a speed
        // chosen on pause silently reset to 1×.
        avPlayer.defaultRate = speed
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
        // Duration may not be known yet; the loop is loaded
        // unvalidated here and re-validated when B is armed
        // (boundary install checks against the real duration
        // once the item is ready — see refreshBoundary).
        loop = store.loop(for: item, duration: 0) ?? ABLoop()
        refreshBoundary()
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: avPlayer.currentItem, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handlePlayToEnd() }
        }
    }

    func setSpeed(_ value: Float) {
        speed = value
        if let player {
            player.defaultRate = value
            if player.timeControlStatus == .playing {
                player.rate = value
            }
        }
        if let current, let store {
            store.saveSpeed(value, for: current.url)
        }
    }

    // MARK: A–B loop

    func tapLoop() {
        guard let player, let current, let store else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        switch loop.tap(now: player.currentTime().seconds,
                        duration: duration.isFinite ? duration : 0) {
        case .tooClose:
            loopHint = "B слишком близко к A — нужно хотя бы 0,5 с"
            return
        case .setA:
            loopHint = "Точка A поставлена — тапни ещё раз для B"
        case .setB:
            loopHint = nil
        case .cleared:
            loopHint = nil
        }
        store.saveLoop(loop.a == nil ? nil : loop, for: current.url)
        refreshBoundary()
    }

    func setLoopRepeats(_ repeats: Int?) {
        loop.repeats = repeats
        loop.repeatsLeft = repeats
        if let current, let store, loop.a != nil {
            store.saveLoop(loop, for: current.url)
        }
    }

    /// Nudge a point by ±0.5 s (long-press menu). Keeps the
    /// 0.5 s minimum segment and the duration−0.25 clamp.
    func nudgeLoop(isA: Bool, by delta: Double) {
        guard let current, let store else { return }
        let duration = player?.currentItem?.duration.seconds ?? 0
        if isA, let a = loop.a {
            let upper = (loop.b ?? .infinity) - 0.5
            loop.a = min(max(0, a + delta), max(0, upper))
        } else if !isA, let b = loop.b, let a = loop.a {
            let cap = duration.isFinite && duration > 0
                ? duration - 0.25 : .infinity
            loop.b = min(max(a + 0.5, b + delta), max(a + 0.5, cap))
        } else {
            return
        }
        loop.repeatsLeft = loop.repeats
        store.saveLoop(loop, for: current.url)
        refreshBoundary()
    }

    func clearLoop() {
        loop = ABLoop(repeats: loop.repeats)
        loopHint = nil
        if let current, let store {
            store.saveLoop(nil, for: current.url)
        }
        refreshBoundary()
    }

    func seekToLoopA() {
        guard let player, let a = loop.a else { return }
        let wasPlaying = player.timeControlStatus == .playing
        player.seek(to: CMTime(seconds: a, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: CMTime(seconds: 0.08,
                                           preferredTimescale: 600)
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, wasPlaying,
                      self.player?.timeControlStatus != .playing
                else { return }
                self.player?.playImmediately(atRate: self.speed)
            }
        }
    }

    /// (Re)install the boundary observer at B. Zero polling:
    /// the 5 s periodic observer would overshoot B by up to
    /// 5 s. Observer queue is a dedicated serial queue, not
    /// main — with .playback audio the main runloop may sleep
    /// in background/PiP while playback continues.
    private func refreshBoundary() {
        if let player, let boundaryObserver {
            player.removeTimeObserver(boundaryObserver)
        }
        boundaryObserver = nil
        guard let player, loop.isArmed, let b = loop.b else { return }
        // Re-validate against the real duration once known:
        // a stored loop from a replaced file drops here.
        let duration = player.currentItem?.duration.seconds ?? 0
        if duration.isFinite, duration > 0,
           loop.validated(duration: duration) == nil {
            loop = ABLoop(repeats: loop.repeats)
            if let current, let store {
                store.saveLoop(nil, for: current.url)
            }
            return
        }
        boundaryObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: CMTime(
                seconds: b, preferredTimescale: 600))],
            queue: DispatchQueue(label: "linova.abloop")
        ) { [weak self] in
            Task { @MainActor in self?.boundaryFired() }
        }
    }

    private func boundaryFired() {
        guard let player, !loopSeekInFlight,
              player.timeControlStatus == .playing else { return }
        var probe = loop
        guard probe.boundaryHit(
            now: player.currentTime().seconds) else { return }
        loop = probe
        jumpToA(resume: false)
    }

    /// B in the last second: DidPlayToEnd can win the race
    /// against the boundary observer. Same counter rules.
    private func handlePlayToEnd() {
        guard let player, !loopSeekInFlight, loop.isArmed,
              let b = loop.b else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        guard duration.isFinite, b <= duration, duration - b <= 1.0 else { return }
        var probe = loop
        // Pretend the hit landed exactly on B.
        guard probe.boundaryHit(now: b) else { return }
        loop = probe
        jumpToA(resume: true)
    }

    /// resume=false on a boundary hit: seek while playing
    /// keeps playing at the chosen rate, and touching
    /// transport here could override a pause the user hit
    /// during the seek. resume=true only after DidPlayToEnd,
    /// where the system paused at the end of file.
    private func jumpToA(resume: Bool) {
        guard let player, let a = loop.a, let b = loop.b else { return }
        loopSeekInFlight = true
        // Short segments need sample accuracy or the loop
        // audibly drifts; longer ones trade +80 ms for a
        // smooth decode instead of a keyframe hunt.
        let tolerance = b - a < 2
            ? CMTime.zero
            : CMTime(seconds: 0.08, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: a, preferredTimescale: 600),
                    toleranceBefore: .zero,
                    toleranceAfter: tolerance
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.loopSeekInFlight = false
                // play() would reset rate to 1×.
                if resume {
                    self.player?.playImmediately(atRate: self.speed)
                }
            }
        }
    }

    func stop(save shouldSave: Bool) {
        if let player {
            if shouldSave { save(at: player.currentTime().seconds) }
            if let timeObserver {
                player.removeTimeObserver(timeObserver)
                self.timeObserver = nil
            }
            if let boundaryObserver {
                player.removeTimeObserver(boundaryObserver)
                self.boundaryObserver = nil
            }
            player.pause()
            // Release the .playback session, or other apps
            // stay ducked/paused after our player is gone.
            try? AVAudioSession.sharedInstance().setActive(
                false, options: .notifyOthersOnDeactivation)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        loopSeekInFlight = false
        loop = ABLoop()
        loopHint = nil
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
            .safeAreaInset(edge: .bottom) {
                if !store.importStatus.isEmpty {
                    Text(store.importStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.ultraThinMaterial)
                }
            }
            .navigationTitle("Медиатека")
            .sheetChrome()
            .macOpen()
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
                switch result {
                case .success(let urls):
                    urls.forEach { store.importFile(from: $0) }
                case .failure:
                    store.noteImportFailure()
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

    private var loopChipText: String {
        let loop = model.loop
        guard let a = loop.a else {
            return "петля: тап — точка A"
        }
        guard let b = loop.b else {
            return "A \(Self.timeText(a)) → B —"
        }
        let left = loop.repeatsLeft.map { "↻\($0)" } ?? "↻∞"
        return "A \(Self.timeText(a)) → B \(Self.timeText(b)) · \(left)"
    }

    private static func timeText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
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
            .padding(.horizontal, 10)
            .padding(.top, 10)
            HStack(spacing: 8) {
                Button {
                    model.tapLoop()
                    UIImpactFeedbackGenerator(style: .light)
                        .impactOccurred()
                } label: {
                    Label("A–B", systemImage: "repeat")
                }
                .font(.footnote.monospaced())
                .buttonStyle(.bordered)
                .tint(model.loop.isArmed ? .accentColor : .secondary)
                Text(loopChipText)
                    .font(.footnote.monospaced())
                    .foregroundStyle(model.loop.isArmed
                                     ? .primary : .secondary)
                    .lineLimit(1)
                Spacer()
                Menu {
                    Picker("Повторы", selection: Binding(
                        get: { model.loop.repeats },
                        set: { model.setLoopRepeats($0) })) {
                        Text("∞").tag(Int?.none)
                        Text("3").tag(Int?.some(3))
                        Text("5").tag(Int?.some(5))
                        Text("10").tag(Int?.some(10))
                    }
                    Divider()
                    Button("К точке A") { model.seekToLoopA() }
                        .disabled(model.loop.a == nil)
                    Button("A −0,5 с") {
                        model.nudgeLoop(isA: true, by: -0.5)
                    }
                    .disabled(model.loop.a == nil)
                    Button("A +0,5 с") {
                        model.nudgeLoop(isA: true, by: 0.5)
                    }
                    .disabled(model.loop.a == nil)
                    Button("B −0,5 с") {
                        model.nudgeLoop(isA: false, by: -0.5)
                    }
                    .disabled(model.loop.b == nil)
                    Button("B +0,5 с") {
                        model.nudgeLoop(isA: false, by: 0.5)
                    }
                    .disabled(model.loop.b == nil)
                    Divider()
                    Button("Сбросить петлю", role: .destructive) {
                        model.clearLoop()
                    }
                    .disabled(model.loop.a == nil)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .font(.footnote)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            if let hint = model.loopHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
            }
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
