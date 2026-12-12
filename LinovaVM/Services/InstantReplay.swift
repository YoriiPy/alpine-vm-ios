import Foundation
import Photos
import ReplayKit

/// STEAL (NVIDIA ShadowPlay): Instant Replay without our own
/// encoder. Since iOS 15 ReplayKit itself keeps a rolling
/// 15-second clip buffer of the app screen + app audio
/// (startClipBuffering); saving is one exportClip call.
/// Hardware encoding by the system, zero load on the guest,
/// zero encoder bytes in the IPA.
///
/// Honest limits, shown in the UI: the buffer holds at most
/// 15 s, there is no past before the buffer was switched on,
/// backgrounding stops it (the next foreground start begins
/// empty), and the clip is the whole app screen including
/// overlays — a clean guest-only frame would need our own
/// VideoToolbox ring (wave 2, only if 15 s proves too short).
/// Microphone stays off: clip = screen + guest sound, never
/// the user's voice.
@MainActor
final class InstantReplay: ObservableObject {
    /// True while the system rolling buffer is actually running.
    @Published private(set) var isBuffering = false
    /// True between exportClip and the Photos save finishing.
    @Published private(set) var isExporting = false
    /// Last user-visible status/error line for Quick Menu.
    @Published private(set) var statusText = ""
    /// Bumped on start/export failure so the view can flip the
    /// persisted toggle off instead of showing "on" over a
    /// dead buffer. Background stops do not bump it.
    @Published private(set) var failureCount = 0

    private let recorder = RPScreenRecorder.shared()

    var isAvailable: Bool { recorder.isAvailable }

    /// Export length is clamped to what the system buffer holds.
    static func clampedSeconds(_ seconds: Int) -> Int {
        min(15, max(1, seconds))
    }

    func start() {
        guard !isBuffering else { return }
        guard recorder.isAvailable else {
            fail("Instant Replay недоступен на этом устройстве")
            return
        }
        recorder.isMicrophoneEnabled = false
        recorder.startClipBuffering { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.isBuffering = false
                    self.fail("Буфер клипа не запустился: "
                              + error.localizedDescription)
                } else {
                    self.isBuffering = true
                    self.statusText =
                        "🔴 Буфер клипа пишется (последние 15 с)"
                }
            }
        }
    }

    /// Stops the buffer. The toggle stays as the user left it:
    /// backgrounding / VM stop call this, and the view restarts
    /// the buffer when the guest is live in the foreground again.
    func stop() {
        guard isBuffering else { return }
        isBuffering = false
        statusText = ""
        recorder.stopClipBuffering { _ in }
    }

    /// Exports the last `seconds` to Documents/Clips and copies
    /// it into Photos (same add-only permission as screenshots).
    /// The file stays in Clips even if Photos refuses.
    func saveClip(seconds: Int) {
        guard isBuffering, !isExporting else {
            if !isBuffering {
                statusText = "Буфер клипа не включён — прошлого нет"
            }
            return
        }
        let length = Self.clampedSeconds(seconds)
        let clips = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clips", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: clips, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let url = clips.appendingPathComponent(
            "LinovaVM-clip-\(stamp).mov")
        isExporting = true
        statusText = "Сохраняю клип \(length) с…"
        recorder.exportClip(to: url, duration: TimeInterval(length)) {
            [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.isExporting = false
                    self.fail("Клип не сохранился: "
                              + error.localizedDescription)
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest
                        .creationRequestForAssetFromVideo(atFileURL: url)
                }) { [weak self] saved, _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.isExporting = false
                        self.statusText = saved
                            ? "🎬 Клип \(length) с сохранён в Фото"
                            : "🎬 Клип сохранён в Файлы → LinovaVM → Clips"
                    }
                }
            }
        }
    }

    private func fail(_ text: String) {
        statusText = "⚠️ " + text
        failureCount += 1
    }
}
