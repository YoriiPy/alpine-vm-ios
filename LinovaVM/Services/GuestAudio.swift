import Foundation
import Darwin
import AVFoundation

/// Guest sound output, high quality and honest about the path.
///
/// Why this shape (researched 2026-12-11):
/// - QEMU's CoreAudio audiodev is macOS-only (AudioDevice APIs do
///   not exist on iOS), so `--enable-coreaudio` cannot build here.
/// - UTM's route is SPICE audio (audiodev=spice + spice-server +
///   spice-client): heavy, and we cut SPICE for size/VNC.
/// - QEMU's `wav` audiodev is always compiled in (no external
///   dependency), rate-controls itself to real time, and writes
///   plain PCM. Pointing it at a FIFO turns it into a lossless
///   PCM stream: virtio-sound (guest) -> QEMU mixing engine ->
///   wav/FIFO -> AVAudioEngine (host). No codec, no resampling
///   in the guest: fixed 48 kHz stereo s16le end to end, which
///   is the iPhone's native output rate.
///
/// Latency budget: stdio buffering in QEMU (~40 ms) + jitter
/// buffer here (6 x 20 ms before first play) + IO buffer 10 ms
/// ≈ 170 ms. Good for music/video/games; not a musical
/// instrument. If the queue grows past 480 ms (host stall),
/// chunks are dropped instead of letting delay accumulate.
final class GuestAudio {
    var onStatus: ((String) -> Void)?

    static let sampleRate = 48000
    static let channels = 2
    /// 20 ms of stereo s16le.
    private static let chunkFrames = 960
    private static let chunkBytes = chunkFrames * channels * 2
    private static let prebufferChunks = 6
    private static let maxQueuedChunks = 24

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var reader: Thread?
    private var stopFlag = false
    private let lock = NSLock()
    private var queuedChunks = 0
    private var started = false
    private var droppedChunks = 0
    private var fifoPath = ""

    /// Create the FIFO and start reading. Must run BEFORE
    /// qemu_init: QEMU fopen()s the wav path, and opening a FIFO
    /// for writing blocks until a reader exists.
    @discardableResult
    func start(fifoPath: String) -> Bool {
        self.fifoPath = fifoPath
        stopFlag = false
        unlink(fifoPath)
        guard mkfifo(fifoPath, 0o600) == 0 else {
            onStatus?("Звук: не удалось создать FIFO (\(String(cString: strerror(errno)))) — гость запустится без звука")
            return false
        }
        configureSession()
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: AVAudioChannelCount(Self.channels),
            interleaved: false)!
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            onStatus?("Звук: AVAudioEngine не запустился (\(error.localizedDescription))")
            return false
        }
        let t = Thread { [weak self] in self?.readLoop() }
        t.name = "guest-audio"
        t.qualityOfService = .userInitiated
        reader = t
        t.start()
        onStatus?("Звук гостя: 48 кГц стерео, жду поток из Linux (нужен пакет alsa-utils/pipewire в госте)")
        return true
    }

    func stop() {
        stopFlag = true
        player.stop()
        engine.stop()
        if !fifoPath.isEmpty { unlink(fifoPath) }
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        // Playback: sound even with the silent switch, background
        // mode `audio` is already declared for the media library.
        try? session.setCategory(.playback, mode: .default,
                                 options: [.mixWithOthers])
        try? session.setPreferredSampleRate(Double(Self.sampleRate))
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setActive(true)
    }

    private func readLoop() {
        // O_NONBLOCK: opening a FIFO read-only would otherwise
        // block until QEMU opens the write end.
        let fd = open(fifoPath, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else {
            onStatus?("Звук: FIFO не открылась для чтения")
            return
        }
        defer { close(fd) }
        var pending: [UInt8] = []
        pending.reserveCapacity(Self.chunkBytes * 2)
        var headerSkipped = 0
        var announced = false
        var buf = [UInt8](repeating: 0, count: 16384)
        while !stopFlag {
            let n = read(fd, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                // EAGAIN: no writer yet, or writer idle.
                Thread.sleep(forTimeInterval: 0.005)
                continue
            }
            if n == 0 {
                // No writer (QEMU not opened yet, or guest audio
                // closed). Keep waiting; stop() ends the loop.
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            var slice = Array(buf[0..<n])
            // QEMU writes a 44-byte WAV header first; the stream
            // after it is raw s16le PCM. On fini it fseek()s back
            // to patch sizes — that fails harmlessly on a FIFO.
            if headerSkipped < 44 {
                let skip = min(44 - headerSkipped, slice.count)
                headerSkipped += skip
                slice.removeFirst(skip)
                if slice.isEmpty { continue }
            }
            if !announced {
                announced = true
                onStatus?("Звук гостя играет: 48 кГц стерео PCM без сжатия")
            }
            pending.append(contentsOf: slice)
            while pending.count >= Self.chunkBytes {
                let chunk = Array(pending[0..<Self.chunkBytes])
                pending.removeFirst(Self.chunkBytes)
                schedule(chunk)
            }
        }
    }

    private func schedule(_ chunk: [UInt8]) {
        lock.lock()
        if queuedChunks >= Self.maxQueuedChunks {
            droppedChunks += 1
            lock.unlock()
            return
        }
        queuedChunks += 1
        let shouldStart = !started && queuedChunks >= Self.prebufferChunks
        if shouldStart { started = true }
        lock.unlock()

        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: AVAudioChannelCount(Self.channels),
            interleaved: false)!
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(Self.chunkFrames)),
              let channels = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(Self.chunkFrames)
        // Deinterleave s16le -> float32, exact scale, no gain.
        chunk.withUnsafeBufferPointer { raw in
            let samples = raw.baseAddress!.withMemoryRebound(
                to: Int16.self, capacity: Self.chunkFrames * 2) { $0 }
            for frame in 0..<Self.chunkFrames {
                channels[0][frame] = Float(samples[frame * 2]) / 32768.0
                channels[1][frame] = Float(samples[frame * 2 + 1]) / 32768.0
            }
        }
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.queuedChunks = max(0, self.queuedChunks - 1)
            self.lock.unlock()
        }
        if shouldStart { player.play() }
    }
}
