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
///
/// Desired vs actual (1.5.69): `desiredPlaying` is the intent
/// (guest started with sound, not stopped); the engine, the
/// session route and the FIFO reader are the actual state and
/// all three can die under a live guest — headphones/Bluetooth
/// unplugged (route change stops the engine), a call/Siri
/// interruption, a media-services reset (every AVAudio object
/// is invalid afterwards), an engine configuration change
/// (hardware sample rate moved), or the reader hitting EOF /
/// a read error. Before, only interruption-ended was observed
/// (the comment even promised route change), `engine` was a
/// `let` that could never be rebuilt after a reset, a failed
/// restart was swallowed by `try?`, and a dead reader broke
/// its loop silently: sound was gone until app restart while
/// every status line still claimed it was playing, and PCM
/// backed up into the FIFO against QEMU's wav writer. Now
/// every death is journalled and recovery is bounded: session
/// re-assert + engine restart, full engine/node rebuild when
/// restart fails or media services reset, FIFO reopen for the
/// reader; after the budget, one honest "Без звука." and no
/// retry storm — the next external event starts a new episode.
/// Guest pause needs none of this: QEMU stops producing PCM,
/// the ring drains to silence, the engine keeps running.
final class GuestAudio {
    var onStatus: ((String) -> Void)?

    static let sampleRate = 48000
    static let channels = 2
    /// Ring storage 16384 frames (341 ms) absorbs bursts; the
    /// adaptive target (1200 frames = 25 ms floor) is the actual
    /// latency, resync in core caps fill at target + 10 ms.
    private static let ringCapacityFrames = 16384
    private static let targetFloorFrames = 1200
    /// Recovery budget per episode (engine and reader alike):
    /// enough for a route settling / Bluetooth renegotiating,
    /// bounded so a permanently broken route cannot spin.
    private static let maxRecoveryAttempts = 5
    private static let maxReaderReopens = 10

    /// Var, not let: after a media-services reset the old
    /// engine (and its node) are dead objects; recovery
    /// rebuilds both around the same ring, so the reader
    /// thread and buffered PCM survive the rebuild.
    private var engine = AVAudioEngine()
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
    /// Intent, separate from actual engine/reader state.
    /// Set only after a successful start, cleared first thing
    /// in stop(): every recovery path is gated on it, so a
    /// route change after poweroff can never resurrect sound
    /// (or fight the media library for the session).
    private var desiredPlaying = false
    /// Monotonic reader generation. stop() and every start()
    /// advance it, permanently invalidating older readers:
    /// previously start() just reset a shared stopFlag, so a
    /// reader that had not exited (or not even started) yet
    /// saw the flag clear again, survived the restart, opened
    /// the *new* FIFO and stole PCM from the new reader into
    /// the old (possibly destroyed) ring. Recovery attempts
    /// capture it too: a pending retry from a stopped session
    /// must not fire into the next one.
    private var generation = 0
    private var fifoPath = ""

    private func isCurrent(_ gen: Int) -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return !stopFlag && gen == generation
    }

    private func isDesired(gen: Int) -> Bool {
        flagLock.lock()
        defer { flagLock.unlock() }
        return desiredPlaying && !stopFlag && gen == generation
    }

    private func currentGeneration() -> Int {
        flagLock.lock()
        defer { flagLock.unlock() }
        return generation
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
            unlink(fifoPath)
            onStatus?("Без звука.")
            return false
        }
        self.ring = ring
        if !configureSession() {
            Stability.journalNow(
                "audio session configure failed at start")
        }
        observeSession()
        guard buildEngine(ring: ring) else {
            // buildEngine already detached its node; the ring
            // is ours to destroy (no reader exists yet).
            core_audio_destroy(ring)
            self.ring = nil
            unlink(fifoPath)
            onStatus?("Без звука.")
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
        flagLock.lock()
        desiredPlaying = true
        flagLock.unlock()
        let session = AVAudioSession.sharedInstance()
        let ioMs = session.ioBufferDuration * 1000
        let outMs = session.outputLatency * 1000
        onStatus?(String(
            format: "Звук гостя: 48 кГц стерео, IO-буфер %.1f мс, выход %.1f мс, жду поток из Linux",
            ioMs, outMs))
        return true
    }

    func stop() {
        // Intent dies first: a recovery attempt already queued
        // on the main queue must find desiredPlaying false
        // (and a bumped generation) and no-op, never restart
        // the engine behind a poweroff.
        flagLock.lock()
        desiredPlaying = false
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

    // MARK: - Engine build / rebuild

    /// Fresh engine + source node around an existing ring.
    /// Used by start() and by recovery (media-services reset
    /// invalidates the old objects; a plain restart cannot).
    /// On failure the half-built node is detached again, so
    /// its render closure never outlives the ring.
    private func buildEngine(ring: OpaquePointer) -> Bool {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: AVAudioChannelCount(Self.channels),
            interleaved: false) else { return false }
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
        let fresh = AVAudioEngine()
        fresh.attach(node)
        fresh.connect(node, to: fresh.mainMixerNode, format: format)
        fresh.prepare()
        // Stop the old engine before the new one renders: the
        // ring is SPSC, two render callbacks would split the
        // PCM between them. In every rebuild case (media
        // reset, failed restart) the old engine is already
        // silent, so this costs no audible gap.
        engine.stop()
        do {
            try fresh.start()
        } catch {
            Stability.journalNow(
                "audio engine start failed: "
                + error.localizedDescription)
            fresh.disconnectNodeOutput(node)
            fresh.detach(node)
            return false
        }
        // Swap the references only once the new engine is
        // actually running: a failed rebuild leaves the old
        // (stopped) engine in place for the next attempt
        // instead of a dangling node/observer pair.
        if let sourceNode {
            engine.disconnectNodeOutput(sourceNode)
            engine.detach(sourceNode)
        }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        engine = fresh
        sourceNode = node
        observeEngineConfiguration()
        return true
    }

    // MARK: - Session observation and bounded recovery

    private var sessionObservers: [NSObjectProtocol] = []
    private var configObserver: NSObjectProtocol?
    /// Main-queue only (observers and retries all land there).
    private var recoveryPending = false
    private var recoveryNeedsRebuild = false
    private var recoveryAttempts = 0
    private var recoveryReason = ""

    /// In LiveContainer the audio session belongs to the host:
    /// a call/Siri/other guest interrupts it, unplugging
    /// headphones or dropping Bluetooth changes the route and
    /// stops the engine, and a media-services reset kills
    /// every AVAudio object — in all cases the engine stays
    /// stopped forever unless someone restarts it. Observe
    /// all of it, not only interruption-ended.
    private func observeSession() {
        if !sessionObservers.isEmpty { return }
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[
                    AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(
                    rawValue: raw)
            else { return }
            switch type {
            case .began:
                // The system already stopped the engine; there
                // is nothing to restart yet, but the journal
                // must not claim sound is playing through a
                // call. Recovery waits for .ended.
                if self.isDesired(gen: self.currentGeneration()) {
                    Stability.journalNow(
                        "audio interruption began, desired kept")
                }
            case .ended:
                let optionsRaw = note.userInfo?[
                    AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let shouldResume = AVAudioSession
                    .InterruptionOptions(rawValue: optionsRaw)
                    .contains(.shouldResume)
                Stability.journalNow(
                    "audio interruption ended shouldResume="
                    + "\(shouldResume)")
                // The guest was explicitly started with sound,
                // so desiredPlaying decides, not shouldResume;
                // the flag is journalled for honesty.
                self.scheduleRecovery(
                    reason: "interruption-ended",
                    forceRebuild: false)
            @unknown default:
                break
            }
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let raw = note.userInfo?[
                AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let reason = AVAudioSession.RouteChangeReason(
                rawValue: raw)
            // Only route losses/gains and category moves can
            // stop the engine; override/configuration chatter
            // (Bluetooth renegotiation) must not spam retries.
            switch reason {
            case .oldDeviceUnavailable, .newDeviceAvailable,
                 .categoryChange, .noSuitableRouteForCategory:
                Stability.journalNow(
                    "audio route change reason=\(raw) rate="
                    + "\(Int(AVAudioSession.sharedInstance().sampleRate))")
                self.scheduleRecovery(
                    reason: "route-\(raw)", forceRebuild: false)
            default:
                break
            }
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession
                .mediaServicesWereResetNotification,
            object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            // Every AVAudio object is invalid now; restarting
            // the old engine cannot work, rebuild is the only
            // honest attempt.
            Stability.journalNow("audio media services reset")
            self.scheduleRecovery(
                reason: "media-reset", forceRebuild: true)
        })
    }

    /// Hardware format moved under the engine (route sample
    /// rate change): AVAudioEngine stops itself and posts
    /// this. The source node stays 48 kHz — the mixer
    /// resamples to the new route — the engine just needs
    /// restarting (or rebuilding if restart throws).
    private func observeEngineConfiguration() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            Stability.journalNow(
                "audio engine configuration change rate="
                + "\(Int(AVAudioSession.sharedInstance().sampleRate))")
            self.scheduleRecovery(
                reason: "engine-config", forceRebuild: false)
        }
    }

    /// Coalesced, bounded recovery. A burst of notifications
    /// (route + config + interruption for one unplug) is one
    /// episode; a pending rebuild request upgrades the
    /// episode. Attempts back off 0.3/0.6/1.2/2.4 s; after
    /// the budget the failure is stated once and only a new
    /// external event (new episode) retries.
    private func scheduleRecovery(reason: String,
                                  forceRebuild: Bool) {
        let gen = currentGeneration()
        guard isDesired(gen: gen), ring != nil else { return }
        if recoveryPending {
            if forceRebuild { recoveryNeedsRebuild = true }
            return
        }
        recoveryPending = true
        recoveryNeedsRebuild = forceRebuild
        recoveryAttempts = 0
        recoveryReason = reason
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            [weak self] in
            self?.attemptRecovery(gen: gen)
        }
    }

    private func attemptRecovery(gen: Int) {
        guard isDesired(gen: gen), let ring else {
            recoveryPending = false
            return
        }
        let rebuild = recoveryNeedsRebuild
        recoveryNeedsRebuild = false
        var recovered = false
        if configureSession() {
            if rebuild || !engine.isRunning {
                if rebuild {
                    recovered = buildEngine(ring: ring)
                } else {
                    do {
                        try engine.start()
                        recovered = engine.isRunning
                    } catch {
                        Stability.journalNow(
                            "audio engine restart failed: "
                            + error.localizedDescription
                            + ", rebuilding")
                        recovered = buildEngine(ring: ring)
                    }
                }
            } else {
                // Route moved but the engine survived it.
                recovered = true
            }
        }
        if recovered {
            recoveryPending = false
            Stability.journalNow(
                "audio recovered reason=\(recoveryReason) "
                + "attempts=\(recoveryAttempts + 1) rate="
                + "\(Int(AVAudioSession.sharedInstance().sampleRate))")
            if recoveryAttempts > 0 || rebuild {
                onStatus?("Звук гостя снова играет.")
            }
            recoveryAttempts = 0
            return
        }
        recoveryAttempts += 1
        if recoveryAttempts < Self.maxRecoveryAttempts {
            let delay = 0.3 * pow(2.0, Double(recoveryAttempts))
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay) { [weak self] in
                self?.attemptRecovery(gen: gen)
            }
        } else {
            recoveryPending = false
            Stability.journalNow(
                "audio unrecovered reason=\(recoveryReason) "
                + "after \(recoveryAttempts) attempts, desired "
                + "kept for next event")
            onStatus?("Без звука.")
        }
    }

    /// Returns false when the category/activation is refused
    /// (host-owned session in LiveContainer, another app
    /// holding it): recovery counts that as a failed attempt
    /// instead of starting an engine into a dead session and
    /// claiming success.
    @discardableResult
    private func configureSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            // Playback: sound even with the silent switch,
            // background mode `audio` is already declared for
            // the media library.
            try session.setCategory(.playback, mode: .default,
                                    options: [.mixWithOthers])
            try? session.setPreferredSampleRate(
                Double(Self.sampleRate))
            // Ask for 5 ms; the system decides (read back in
            // start()). 3 ms meant ~333 render callbacks/s
            // even in silence.
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
            return true
        } catch {
            Stability.journalNow(
                "audio session configure failed: "
                + error.localizedDescription)
            return false
        }
    }

    // MARK: - FIFO reader with bounded reopen

    private func readLoop(gen: Int, ring: OpaquePointer,
                          path: String, done: DispatchSemaphore) {
        _ = done  // signalled by the thread closure in start()
        // A reader scheduled after a restart must not open the
        // new FIFO at all — that is the PCM-stealing path.
        guard isCurrent(gen) else { return }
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
        // Reader death under a live guest (EOF after streaming,
        // read/poll error) used to break this loop silently:
        // status still claimed sound, PCM backed up into the
        // FIFO against QEMU's writer. Reopen bounded times —
        // the same QEMU writer continues mid-stream, so the
        // WAV header is NOT skipped again — and state the
        // failure once if the budget runs out. EOF at guest
        // shutdown also lands here, but stop() bumps the
        // generation and every wait below re-checks it, so
        // the reopen loop never outlives the session.
        var reopens = 0
        var deathAnnounced = false
        while isCurrent(gen) {
            // O_NONBLOCK: opening a FIFO read-only would
            // otherwise block until QEMU opens the write end.
            let fd = open(path, O_RDONLY | O_NONBLOCK)
            if fd < 0 {
                reopens += 1
                if reopens > Self.maxReaderReopens {
                    if isCurrent(gen) {
                        Stability.journalNow(
                            "audio reader FIFO open failed "
                            + "errno=\(errno), giving up")
                        onStatus?("Без звука.")
                    }
                    return
                }
                Thread.sleep(forTimeInterval: 0.3)
                continue
            }
            var died = false
            var pfd = pollfd(fd: fd, events: Int16(POLLIN),
                             revents: 0)
            while isCurrent(gen) {
                pfd.revents = 0
                let ready = poll(&pfd, 1, 100)  // 100 ms: stop
                // latency cap; data wakes poll instantly, the
                // timeout is only the idle wakeup rate (was
                // 50/s on a P-core thread)
                if ready < 0 {
                    if errno == EINTR { continue }
                    died = true
                    break
                }
                // Adaptive target decays toward the 25 ms floor
                // once a second while no underrun is happening
                // (core checks); writer thread only, never
                // render.
                if Date().timeIntervalSince(lastDecay) >= 1 {
                    lastDecay = Date()
                    core_audio_decay(ring, 240,
                                     Self.targetFloorFrames)
                }
                if ready == 0 { continue }
                if pfd.revents & Int16(POLLERR | POLLNVAL) != 0 {
                    died = true
                    break
                }
                let n = read(fd, staging + leftover, 16384)
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    died = true
                    break
                }
                if n == 0 {
                    // Writer closed after streaming: POLLHUP
                    // would spin this loop until stop(). Before
                    // the first bytes it just means QEMU has
                    // not opened yet.
                    if announced { died = true; break }
                    // POLLHUP before QEMU opens: poll returns
                    // instantly, do not spin a core at 100%.
                    Thread.sleep(forTimeInterval: 0.02)
                    continue
                }
                var offset = 0
                var total = leftover + n
                // QEMU writes a 44-byte WAV header first; after
                // it the stream is raw s16le PCM. On fini it
                // fseek()s back to patch sizes — that fails
                // harmlessly on a FIFO.
                if headerSkipped < 44 {
                    let skip = min(44 - headerSkipped, total)
                    headerSkipped += skip
                    offset += skip
                    total -= skip
                    if total == 0 { leftover = 0; continue }
                }
                // Restarted while poll/read was in flight: drop
                // this chunk instead of writing into the old
                // ring or overwriting the new reader's status
                // line.
                guard isCurrent(gen) else { break }
                if !announced {
                    announced = true
                    onStatus?("Звук гостя играет: 48 кГц стерео PCM без сжатия, цель буфера 25 мс")
                } else if deathAnnounced {
                    deathAnnounced = false
                    onStatus?("Звук гостя снова играет.")
                }
                // Data flowing again: the reopen budget is per
                // death episode, not per session.
                reopens = 0
                let frames = total / 4
                if frames > 0 {
                    (staging + offset).withMemoryRebound(
                        to: Int16.self,
                        capacity: frames * 2) { samples in
                        _ = core_audio_write(ring, samples, frames)
                    }
                }
                leftover = total - frames * 4
                if leftover > 0 {
                    memmove(staging,
                            staging + offset + frames * 4, leftover)
                }
            }
            close(fd)
            guard died, isCurrent(gen) else { return }
            reopens += 1
            leftover = 0
            if reopens > Self.maxReaderReopens {
                Stability.journalNow(
                    "audio reader died, reopen budget exhausted")
                onStatus?("Без звука.")
                return
            }
            Stability.journalNow(
                "audio reader died, reopen \(reopens)/"
                + "\(Self.maxReaderReopens)")
            if !deathAnnounced {
                deathAnnounced = true
                onStatus?("Звук: поток из Linux оборвался, переподключаю.")
            }
            // Short, generation-checked pause: a guest that
            // just powered off must not keep this thread (and
            // stop()'s wait) busy reopening a dead FIFO.
            Thread.sleep(forTimeInterval: 0.3)
        }
    }
}
