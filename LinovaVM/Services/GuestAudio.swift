import Foundation
import Darwin
import AVFoundation

/// Guest sound output: maximum quality, minimum latency.
///
/// Path (docs/AUDIO.md): virtio-sound (guest) -> QEMU mixing
/// engine -> wav audiodev -> FIFO -> lock-free SPSC ring in the
/// C++ core -> AVAudioSourceNode render callback -> speaker.
/// Fixed 48 kHz stereo s16le end to end (iPhone native rate, no
/// codec, no resampling); conversion to float32 is NEON in core.
///
/// Why not AVAudioPlayerNode (previous version): scheduled-buffer
/// queues hide their latency and needed a 120 ms prebuffer to
/// avoid crackle. The render callback pulls exactly one IO
/// buffer at a time from the ring, so latency is the ring's
/// adaptive target: 25 ms floor, +5 ms per underrun (cap 80 ms),
/// decaying back after stable seconds. No locks or allocations
/// in the render path.
///
/// Latency estimate: guest period (PipeWire quantum 256 ≈ 5 ms,
/// ALSA app-dependent) + QEMU buffer-length 10 ms + timer 1 ms +
/// stdio/FIFO burstiness up to ~20 ms + ring target 25 ms +
/// IO buffer ~3-5 ms ≈ 45-70 ms typical, vs ~170 ms before.
/// Honest floor: QEMU's wav backend stdio buffering cannot be
/// tuned from outside; that is the remaining big term.
final class GuestAudio {
    var onStatus: ((String) -> Void)?

    static let sampleRate = 48000
    static let channels = 2
    /// Ring storage 16384 frames (341 ms) absorbs bursts; the
    /// adaptive target (1200 frames = 25 ms floor) is the actual
    /// latency, resync in core caps fill at target + 10 ms.
    private static let ringCapacityFrames = 16384
    private static let targetFloorFrames = 1200

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var ring: OpaquePointer?
    private var reader: Thread?
    /// Done-signal of the *current* reader only. A semaphore
    /// shared across restarts let a stale reader's signal
    /// satisfy the next stop()'s wait, which then destroyed
    /// the new ring under its live reader.
    private var readerDone: DispatchSemaphore?
    private let flagLock = NSLock()
    private var stopFlag = false
    /// Monotonic reader generation. stop() and every start()
    /// advance it, permanently invalidating older readers:
    /// previously start() just reset a shared stopFlag, so a
    /// reader that had not exited (or not even started) yet
    /// saw the flag clear again, survived the restart, opened
    /// the *new* FIFO and stole PCM from the new reader into
    /// the old (possibly destroyed) ring.
    private var generation = 0
    private var fifoPath = ""

    private func isCurrent(_ gen: Int) -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return !stopFlag && gen == generation
    }

    /// Create the FIFO and start reading. Must run BEFORE
    /// qemu_init: QEMU fopen()s the wav path, and opening a FIFO
    /// for writing blocks until a reader exists.
    @discardableResult
    func start(fifoPath: String) -> Bool {
        // Idempotent: a restart after a JIT-gate refusal used
        // to stack a second reader/node on the same engine.
        stop()
        self.fifoPath = fifoPath
        flagLock.lock()
        generation += 1
        let gen = generation
        stopFlag = false
        flagLock.unlock()
        unlink(fifoPath)
        guard mkfifo(fifoPath, 0o600) == 0 else {
            onStatus?("Без звука.")
            return false
        }
        guard let ring = core_audio_create(
            Self.ringCapacityFrames, Self.targetFloorFrames) else {
            onStatus?("Без звука.")
            return false
        }
        self.ring = ring
        configureSession()
        observeInterruptions()
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: AVAudioChannelCount(Self.channels),
            interleaved: false) else {
            onStatus?("Без звука.")
            core_audio_destroy(ring)
            self.ring = nil
            return false
        }
        // Render callback: realtime thread. Captures only the
        // ring pointer; core_audio_render is lock-free and
        // allocation-free, silence while priming/underrun.
        let node = AVAudioSourceNode(format: format) {
            _, _, frameCount, outputData in
            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?
                      .assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?
                      .assumingMemoryBound(to: Float.self)
            else { return noErr }
            _ = core_audio_render(ring, left, right, Int(frameCount))
            return noErr
        }
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            onStatus?("Звук: AVAudioEngine не запустился (\(error.localizedDescription))")
            // Detach before destroy: the node's render closure
            // captures the ring pointer.
            engine.disconnectNodeOutput(node)
            engine.detach(node)
            sourceNode = nil
            core_audio_destroy(ring)
            self.ring = nil
            return false
        }
        // Path, ring, generation and done-signal are captured
        // by value: a late-scheduled stale reader must never
        // read the *new* fifoPath/ring off self.
        let done = DispatchSemaphore(value: 0)
        let path = fifoPath
        let t = Thread { [weak self] in
            self?.readLoop(gen: gen, ring: ring, path: path, done: done)
            // If self is gone the loop never ran; still signal
            // so a waiting stop() is not stuck for its timeout.
            done.signal()
        }
        t.name = "guest-audio"
        // Highest QoS: this thread feeds a realtime consumer;
        // a late wakeup is an audible underrun.
        t.qualityOfService = .userInteractive
        t.threadPriority = 1.0
        reader = t
        readerDone = done
        t.start()
        let session = AVAudioSession.sharedInstance()
        let ioMs = session.ioBufferDuration * 1000
        let outMs = session.outputLatency * 1000
        onStatus?(String(
            format: "Звук гостя: 48 кГц стерео, IO-буфер %.1f мс, выход %.1f мс, жду поток из Linux",
            ioMs, outMs))
        return true
    }

    func stop() {
        // Invalidate the current generation first: even if the
        // reader outlives the wait below, it can never become
        // current again when a later start() clears stopFlag.
        flagLock.lock()
        stopFlag = true
        generation += 1
        flagLock.unlock()
        engine.stop()  // render callback stops first
        var readerFinished = reader == nil
        if reader != nil {
            readerFinished =
                readerDone?.wait(timeout: .now() + 1) == .success
            reader = nil
            readerDone = nil
        }
        if let ring {
            // Destroying the ring while the reader still writes
            // into it is a use-after-free crash. If the reader
            // did not stop in time, leak the ring on purpose:
            // the engine runs once per process anyway.
            if readerFinished { core_audio_destroy(ring) }
            self.ring = nil
        }
        if let sourceNode {
            engine.disconnectNodeOutput(sourceNode)
            engine.detach(sourceNode)
        }
        sourceNode = nil
        if !fifoPath.isEmpty { unlink(fifoPath) }
    }

    private var interruptionObserver: NSObjectProtocol?
    /// In LiveContainer the audio session belongs to the
    /// host: a call/Siri/other guest interrupts it and
    /// AVAudioEngine stays stopped forever — sound dead
    /// until app restart. Restart on interruption end and
    /// route change while the guest reader is alive.
    private func observeInterruptions() {
        if interruptionObserver != nil { return }
        interruptionObserver = NotificationCenter.default
            .addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil, queue: .main) { [weak self] note in
                guard let self, self.sourceNode != nil,
                      let raw = note.userInfo?[
                        AVAudioSessionInterruptionTypeKey]
                        as? UInt,
                      AVAudioSession.InterruptionType(
                        rawValue: raw) == .ended
                else { return }
                self.configureSession()
                if !self.engine.isRunning {
                    try? self.engine.start()
                }
            }
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        // Playback: sound even with the silent switch, background
        // mode `audio` is already declared for the media library.
        try? session.setCategory(.playback, mode: .default,
                                 options: [.mixWithOthers])
        try? session.setPreferredSampleRate(Double(Self.sampleRate))
        // Ask for 5 ms; the system decides (read back in start()).
        // 3 ms meant ~333 render callbacks/s even in silence.
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)
    }

    private func readLoop(gen: Int, ring: OpaquePointer,
                          path: String, done: DispatchSemaphore) {
        _ = done  // signalled by the thread closure in start()
        // A reader scheduled after a restart must not open the
        // new FIFO at all — that is the PCM-stealing path.
        guard isCurrent(gen) else { return }
        // O_NONBLOCK: opening a FIFO read-only would otherwise
        // block until QEMU opens the write end.
        let fd = open(path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else {
            if isCurrent(gen) {
                onStatus?("Звук: FIFO не открылась для чтения")
            }
            return
        }
        defer { close(fd) }
        // Staging: one read + up to 3 leftover bytes so frames
        // (4 bytes) never split across writes into the ring.
        let stagingCapacity = 16384 + 4
        let staging = UnsafeMutablePointer<UInt8>
            .allocate(capacity: stagingCapacity)
        defer { staging.deallocate() }
        var leftover = 0
        var headerSkipped = 0
        var announced = false
        var lastDecay = Date()
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while isCurrent(gen) {
            pfd.revents = 0
            let ready = poll(&pfd, 1, 100)  // 100 ms: stop latency cap;
            // data wakes poll instantly, the timeout is only the
            // idle wakeup rate (was 50/s on a P-core thread)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            // Adaptive target decays toward the 25 ms floor once
            // a second while no underrun is happening (core
            // checks); writer thread only, never render.
            if Date().timeIntervalSince(lastDecay) >= 1 {
                lastDecay = Date()
                core_audio_decay(ring, 240, Self.targetFloorFrames)
            }
            if ready == 0 { continue }
            let n = read(fd, staging + leftover, 16384)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
            if n == 0 {
                // Writer closed after streaming: POLLHUP would
                // spin this loop until stop(). Before the first
                // bytes it just means QEMU has not opened yet.
                if announced { break }
                // POLLHUP before QEMU opens: poll returns
                // instantly, do not spin a core at 100%.
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }
            var offset = 0
            var total = leftover + n
            // QEMU writes a 44-byte WAV header first; after it the
            // stream is raw s16le PCM. On fini it fseek()s back
            // to patch sizes — that fails harmlessly on a FIFO.
            if headerSkipped < 44 {
                let skip = min(44 - headerSkipped, total)
                headerSkipped += skip
                offset += skip
                total -= skip
                if total == 0 { leftover = 0; continue }
            }
            // Restarted while poll/read was in flight: drop
            // this chunk instead of writing into the old ring
            // or overwriting the new reader's status line.
            guard isCurrent(gen) else { break }
            if !announced {
                announced = true
                onStatus?("Звук гостя играет: 48 кГц стерео PCM без сжатия, цель буфера 25 мс")
            }
            let frames = total / 4
            if frames > 0 {
                (staging + offset).withMemoryRebound(
                    to: Int16.self, capacity: frames * 2) { samples in
                    _ = core_audio_write(ring, samples, frames)
                }
            }
            leftover = total - frames * 4
            if leftover > 0 {
                memmove(staging, staging + offset + frames * 4, leftover)
            }
        }
    }
}
