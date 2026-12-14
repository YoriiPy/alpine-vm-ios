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
    /// Posted by VMController the moment the engine dies
    /// unexpectedly, BEFORE the VNC disconnect that would
    /// otherwise stop the buffer and erase the past.
    static let guestCrashNotification =
        Notification.Name("LinovaVMGuestCrashed")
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
    /// Desired state, separate from the actual buffer:
    /// start/stopClipBuffering complete asynchronously, so
    /// isBuffering alone cannot answer "should it run".
    /// Without this, stop() during a pending start was a
    /// no-op and the completion resurrected recording in
    /// the background / after the toggle went off, a
    /// second start() during the pending first errored
    /// and flipped the toggle off over a live buffer, and
    /// re-enabling during an export was forgotten when
    /// the deferred stop fired at export completion.
    private var desiredBuffering = false
    private var startPending = false
    private var stopPending = false

    var isAvailable: Bool { recorder.isAvailable }

    init() {
        // COMBO (ShadowPlay x CrashDoctor): auto-clip the
        // seconds before a guest crash, next to the crash
        // journal. Opt-in, off by default, and only while
        // the user already runs the rolling buffer — this
        // never starts recording on its own.
        NotificationCenter.default.addObserver(
            forName: Self.guestCrashNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.autoClipOnCrash() }
        }
    }

    private func autoClipOnCrash() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "instantReplayEnabled"),
              defaults.bool(forKey: "instantReplayAutoClip"),
              isBuffering, !isExporting else { return }
        let seconds = defaults.integer(
            forKey: "instantReplaySeconds")
        saveClip(seconds: seconds == 0 ? 15 : seconds,
                 auto: true)
    }

    /// Export length is clamped to what the system buffer holds.
    static func clampedSeconds(_ seconds: Int) -> Int {
        min(15, max(1, seconds))
    }

    func start() {
        desiredBuffering = true
        guard !isBuffering, !startPending, !stopPending
        else { return }
        guard recorder.isAvailable else {
            desiredBuffering = false
            fail("Instant Replay недоступен на этом устройстве")
            return
        }
        recorder.isMicrophoneEnabled = false
        startPending = true
        recorder.startClipBuffering { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.startPending = false
                if let error {
                    self.isBuffering = false
                    // A late error after the user already
                    // turned it off is not a failure to
                    // report or a toggle to flip.
                    if self.desiredBuffering {
                        self.desiredBuffering = false
                        self.fail("Буфер клипа не запустился: "
                                  + error.localizedDescription)
                    }
                } else if self.desiredBuffering {
                    self.isBuffering = true
                    self.statusText =
                        "🔴 Буфер клипа пишется (последние 15 с)"
                } else {
                    // Turned off while the start was in
                    // flight: stop the buffer that just
                    // came up instead of recording on.
                    self.stopBufferNow()
                }
            }
        }
    }

    /// Stops the buffer. The toggle stays as the user left it:
    /// backgrounding / VM stop call this, and the view restarts
    /// the buffer when the guest is live in the foreground again.
    /// Only the desired state flips here; a pending start or
    /// a running export defers the real stop to its own
    /// completion, which re-reads desiredBuffering — so a
    /// re-enable in between cancels the deferred stop.
    func stop() {
        desiredBuffering = false
        guard !startPending, !isExporting else { return }
        if isBuffering { stopBufferNow() }
    }

    private func stopBufferNow() {
        isBuffering = false
        statusText = ""
        stopPending = true
        recorder.stopClipBuffering { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.stopPending = false
                // start() arrived while the stop was in
                // flight: it only set the desired state.
                if self.desiredBuffering, !self.isExporting {
                    self.start()
                }
            }
        }
    }

    /// Export finished (success or failure): honour a stop
    /// that arrived while the clip was being written, unless
    /// the user turned the buffer back on in the meantime.
    private func finishExport() {
        isExporting = false
        if !desiredBuffering, isBuffering {
            stopBufferNow()
        }
    }

    /// Exports the last `seconds` to Documents/Clips and copies
    /// it into Photos (same add-only permission as screenshots).
    /// The file stays in Clips even if Photos refuses.
    /// `auto` = crash auto-clip: named as such, and a failed
    /// export does not flip the user's replay toggle off —
    /// the buffer may be fine, only this export died.
    func saveClip(seconds: Int, auto: Bool = false) {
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
        do {
            try FileManager.default.createDirectory(
                at: clips, withIntermediateDirectories: true)
        } catch {
            statusText = "⚠️ Клип не сохранился: "
                + error.localizedDescription
            if !auto { failureCount += 1 }
            return
        }
        // Second-resolution stamps collided for two clips
        // in one second (manual + crash auto-clip): the
        // second export overwrote or errored over the
        // first. The suffix keeps every clip its own file.
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let url = clips.appendingPathComponent(auto
            ? "LinovaVM-crash-\(stamp)-\(suffix).mov"
            : "LinovaVM-clip-\(stamp)-\(suffix).mov")
        isExporting = true
        statusText = auto
            ? "💥 Авария гостя — сохраняю авто-клип \(length) с…"
            : "Сохраняю клип \(length) с…"
        recorder.exportClip(to: url, duration: TimeInterval(length)) {
            [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.finishExport()
                    if auto {
                        self.statusText = "⚠️ Авто-клип аварии "
                            + "не сохранился: "
                            + error.localizedDescription
                    } else {
                        self.fail("Клип не сохранился: "
                                  + error.localizedDescription)
                    }
                    return
                }
                // exportClip reporting no error is not proof
                // a clip exists: a missing/empty file must
                // not be announced as saved to Clips/Photos.
                let clipBytes = (try? FileManager.default
                    .attributesOfItem(atPath: url.path)[.size]
                    as? NSNumber)?.int64Value ?? 0
                guard clipBytes > 0 else {
                    try? FileManager.default.removeItem(at: url)
                    self.finishExport()
                    if auto {
                        self.statusText = "⚠️ Авто-клип аварии "
                            + "не сохранился: файл пуст"
                    } else {
                        self.fail("Клип не сохранился: файл пуст")
                    }
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest
                        .creationRequestForAssetFromVideo(atFileURL: url)
                }) { [weak self] saved, _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.finishExport()
                        if auto {
                            self.statusText = saved
                                ? "💥 Авто-клип аварии \(length) с — в Фото"
                                : "💥 Авто-клип аварии — в Файлы → LinovaVM → Clips"
                        } else {
                            self.statusText = saved
                                ? "🎬 Клип \(length) с сохранён в Фото"
                                : "🎬 Клип сохранён в Файлы → LinovaVM → Clips"
                        }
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
