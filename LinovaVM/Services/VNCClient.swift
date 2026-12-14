import Foundation
import CoreGraphics
import UIKit
import Combine

/// Minimal RFB (VNC) client for QEMU's built-in VNC server on
/// localhost. Raw + CopyRect encodings: over loopback bandwidth is
/// free, but CPU copies are not, so window moves/scrolls arrive as
/// CopyRect (a local memcpy) instead of full pixel rects.
/// Presentation is Metal (MetalDisplayView): the pixel buffer is
/// uploaded into a reused texture, no CGImage/Data copy per frame
/// and no SwiftUI redraw. Frame pacing: 60 fps with JIT, 30
/// without (auto), explicit cap from settings. Coalescing waits
/// only the remainder of the frame interval, so it adds no
/// visible input latency beyond one frame.
final class VNCClient: ObservableObject {
    @Published var connected = false
    /// Bumped on every presented frame; the Metal view uploads
    /// only when this changes. Not @Published on purpose: a
    /// SwiftUI redraw per frame is exactly what we removed.
    private(set) var frameVersion = 0
    /// Called (any thread) when a new frame is ready to present.
    var onFrameReady: (() -> Void)?
    /// Called once per connection on the first presented frame
    /// (boot-progress milestone; onFrameReady belongs to Metal).
    var onFirstFrame: (() -> Void)?
    private var firstFramePending = true
    /// One-shot: the next publish that actually has pixels.
    /// The XFCE install listener arms this after SETUP_DONE,
    /// because the boot frame has usually already been consumed.
    private var nextPresentedHandler: (() -> Void)?
    /// Guest framebuffer size, for gesture mapping/screenshot.
    private(set) var guestWidth = 0
    private(set) var guestHeight = 0
    /// 0 = auto. Set from settings before connect.
    var fpsLimit = 0
    /// Idle saver (see VMController): presentation throttled while
    /// nobody interacts with the guest.
    var idleThrottled = false
    /// Wide settings: clipboard sync iOS ↔ guest (both ways).
    /// Off = cut-text is consumed but never applied/sent,
    /// and any pending desired text is dropped so turning
    /// sync back on cannot deliver a stale paste.
    var clipboardEnabled = true {
        didSet {
            guard !clipboardEnabled else { return }
            inputLock.lock()
            desiredClipboard = nil
            sentClipboard = nil
            inputLock.unlock()
        }
    }

    /// Stability caps for guest-controlled sizes. RFB rect and
    /// DesktopSize fields are 16-bit: a broken/hostile guest can
    /// claim 65535x65535 and a naive client allocates ~17 GB of
    /// scratch and dies. Anything beyond a generous 4K-class
    /// framebuffer is a protocol error: drop the connection and
    /// let the VMController watchdog reconnect cleanly.
    private static let maxDimension = 8192
    private static let maxPixels = 4_096_000  // 2560x1600: pixels+scratch stay ~32 MB beside guest RAM (jetsam guard)
    private static func validSize(_ w: Int, _ h: Int) -> Bool {
        w > 0 && h > 0 && w <= maxDimension && h <= maxDimension
            && w * h <= maxPixels
    }

    private var fd: Int32 = -1
    /// Socket still in RFB handshake (guarded by fdLock).
    /// It is NOT published as `fd` until the handshake
    /// completes: input/refresh/clipboard writers snapshot
    /// `fd`, and with the socket published pre-handshake a
    /// tap or requestFullRefresh during a reconnect wrote
    /// PointerEvent bytes where QEMU expected the security
    /// choice / ClientInit — handshake desynced, watchdog
    /// reconnected, a user tapping the frozen screen could
    /// loop it forever, each cycle delaying first frame.
    /// disconnect() shutdowns this fd too, to wake the
    /// handshake thread blocked in read().
    private var handshakeFD: Int32 = -1
    /// Connection generation: connect()/disconnect() bump it, so
    /// a previous connection thread can never close, read from
    /// or publish state for the socket that replaced it (the
    /// watchdog reconnect used to race the old thread's final
    /// disconnect() closing the *new* fd).
    private var generation = 0
    private let fdLock = NSLock()
    private let publishLock = NSLock()
    private var thread: Thread?
    /// Attempt bookkeeping for the VMController watchdog
    /// (guarded by fdLock), from LinovaVM_fixed.zip: the
    /// watchdog must never restart a connect/handshake that
    /// is still making progress — connect() tears the live
    /// attempt down, and a TCI guest keeps QEMU's main loop
    /// busy so the RFB greeting can take far longer than
    /// the old 5 s tick (stuck at 42%). Spaced reconnects
    /// (1.5.42) plus this in-flight guard close both sides.
    private var attemptInFlight = false
    /// Frame-stall clock for the VMController watchdog
    /// (guarded by fdLock): linkUp from handshake-ok until
    /// disconnect/finish, lastUpdateAt on every
    /// FramebufferUpdate. QEMU's VNC surface-switch race
    /// (virtio-gpu SET_SCANOUT -> vnc_abort_display_jobs,
    /// present since QEMU 4.0, fixed upstream only for
    /// 11.2) can leave a *connected* client frozen
    /// forever: dirty bits dropped, or job_update never
    /// cleared so even forced updates are refused. The
    /// watchdog used to reconnect only when disconnected,
    /// so that freeze was invisible to it — boot reached
    /// the kernel, no frame ever came, nothing acted.
    private var linkUp = false
    private var linkUpAt = Date.distantPast
    private var lastUpdateAt: Date?
    private var attemptStartedAt = Date.distantPast
    private var attemptStage = ""
    private var attemptFailure = ""
    /// A healthy attempt gets this long (connect retries
    /// 20 s + handshake timeout 20 s) before it counts
    /// as stuck and the watchdog may replace it.
    private static let attemptBudget: TimeInterval = 45
    private static let handshakeTimeoutSec = 20
    private var width = 0
    private var height = 0
    private var pixels: [UInt8] = []   // BGRA
    private var scratch: [UInt8] = []  // reused rect receive buffer
    private var lastPublish = Date.distantPast
    private var frameDirty = false
    /// Coalesced updates accumulate whether any of them
    /// carried real pixels: a DesktopSize-only update
    /// (virtio-gpu SET_SCANOUT) followed by a pixel update
    /// inside one publish interval must still count as
    /// the first frame, and the reverse order must not
    /// lose it either. Guarded by publishLock.
    private var frameDirtyPresentedPixels = false
    /// A delayed coalesce closure is outstanding. Tracked
    /// separately from frameDirty: if minPublishInterval
    /// grows between scheduling and firing (FPS cap /
    /// idle saver / JIT loss), the fired closure re-enters
    /// the coalesce branch with frameDirty already true
    /// and must reschedule, or the frame strands on a
    /// static desktop until the next guest update.
    private var coalesceScheduled = false
    /// Union of rects changed since the last texture upload
    /// (BOOST: dirty-rect upload). A cursor move or a typed
    /// character dirties a few KB, not the whole 3.7 MB frame;
    /// the Metal side uploads only this region.
    private var dirty = CoreDirty(x0: 0, y0: 0, x1: 0, y1: 0, valid: 0)
    private var needsFullUpload = true
    /// Dirty-tile mask (BOOST tile upload): 64x64 tiles, one bit
    /// each. The union rect alone uploads the whole frame when
    /// changes are diagonal (cursor + clock); tiles upload only
    /// the changed corners. Core merges tiles into rectangles and
    /// picks union/tiles/full by byte cost per frame.
    private var tileMask: [UInt64] = []
    private var tilesX = 0
    private var tilesY = 0
    /// Reused rectangle buffer for the upload plan (no per-frame
    /// allocation; 512 rects cover any real framebuffer).
    private var uploadRects = [CoreRect](
        repeating: CoreRect(x: 0, y: 0, w: 0, h: 0), count: 512)
    /// Lock-free input queue (BOOST): UI thread pushes pointer/
    /// key events into a C++ SPSC ring, the send queue drains
    /// them coalesced into one write. Replaces NSLock + 4 ms
    /// DispatchWorkItem coalescing: UI never waits on the socket
    /// path, drag moves collapse at the consumer, and one ordered
    /// channel guarantees press/release order. Producer side is
    /// the UI thread only (gamepad skins included); a future
    /// Bluetooth controller must hop to main before pushing.
    private let inputQueue = core_input_create(1024)
    /// Producer-only: decides whether a full-queue pointer event
    /// is a droppable move (buttons unchanged) or a click that
    /// must fall back to a direct send.
    private var lastPointerButtons: UInt8 = 0
    /// Input gate (VMController.guestAcceptsCommands): while the
    /// guest is QMP-paused (manual/background/memory/tunnel) or
    /// shutting down, QEMU does not drop VNC input — it queues
    /// it in the input devices and replays it on resume, out of
    /// context (taps typed over a frozen screen, a password
    /// entered during a dead tunnel, gamepad holds). The serial
    /// command doors already refuse; input now does too.
    /// Closing the gate first releases every held key/button, so
    /// a press that began before the pause cannot stick in the
    /// guest when its physical release lands during the pause.
    /// inputLock makes check-and-push atomic vs gate closing:
    /// no down can slip in after the releases were collected.
    private let inputLock = NSLock()
    private var inputGateOpen = false
    /// Desired vs sent held state. Producers (pad skin,
    /// gamepad, key row) count their own holds and never
    /// re-send a down, so a down dropped by the gate, a
    /// handshake in flight or a reconnect (QEMU lifts every
    /// key on VNC disconnect) used to lose the hold for
    /// good: the UI said held, the guest disagreed, and
    /// repeating the same state healed nothing. Desired is
    /// refcounted per keysym (two producers, one keysym:
    /// the first up must not lift the second's hold) and
    /// recorded regardless of gate/fd; heldKeys/
    /// heldPointerButtons are only what this session has
    /// actually sent. Gate-open and handshake replay the
    /// difference. A tap fully inside a pause (down+up)
    /// nets to zero and replays nothing, as before.
    private var desiredHeldKeys: [UInt32: Int] = [:]
    private var desiredPointerButtons: UInt8 = 0
    private var heldKeys: Set<UInt32> = []
    private var heldPointerButtons: UInt8 = 0
    private var lastPointerPos = (x: 0, y: 0)
    /// Clipboard desired vs sent, same disease as held
    /// input: sendClipboard used to drop silently when the
    /// gate was closed (pause) or fd was unpublished
    /// (handshake/reconnect), and the async recheck dropped
    /// it again — the user tapped "Вставить из буфера",
    /// nothing recorded the intent, paste in the guest
    /// quietly used whatever was there before. Desired is
    /// recorded regardless of gate/fd and delivered on
    /// gate-open/handshake; sent is only what this session
    /// actually wrote and dies with it, so a reconnect
    /// re-asserts. A guest ServerCutText is the newest
    /// writer: it moves desired too, or the reconnect
    /// replay would push stale iOS text over the guest's
    /// fresher copy. Guarded by inputLock.
    private var desiredClipboard: String?
    private var sentClipboard: String?

    private func currentFD() -> Int32 {
        fdLock.lock()
        defer { fdLock.unlock() }
        return fd
    }

    private func sendKeyMsg(_ keysym: UInt32, down: Bool) {
        var msg = [UInt8](repeating: 0, count: 8)
        _ = msg.withUnsafeMutableBufferPointer {
            core_key_msg($0.baseAddress, keysym, down ? 1 : 0)
        }
        send(&msg)
    }

    /// Re-assert desired held state the guest does not have
    /// yet (gate reopened, fresh handshake). Idempotent:
    /// sent state is marked under inputLock before sending,
    /// and send() FIFO keeps releases queued earlier ahead
    /// of these downs.
    private func replayDesiredInput() {
        // Clipboard has its own gate/fd guards; deliver it
        // on the same two doors (gate-open, handshake).
        deliverDesiredClipboard()
        let socketFD = currentFD()
        inputLock.lock()
        guard inputGateOpen, socketFD >= 0 else {
            inputLock.unlock(); return
        }
        var downs: [UInt32] = []
        for (keysym, count) in desiredHeldKeys
        where count > 0 && !heldKeys.contains(keysym) {
            heldKeys.insert(keysym)
            downs.append(keysym)
        }
        var pointerReplay: (x: Int, y: Int, buttons: UInt8)?
        if desiredPointerButtons != heldPointerButtons {
            heldPointerButtons = desiredPointerButtons
            lastPointerButtons = desiredPointerButtons
            pointerReplay = (lastPointerPos.x, lastPointerPos.y,
                             desiredPointerButtons)
        }
        inputLock.unlock()
        for keysym in downs { sendKeyMsg(keysym, down: true) }
        if let replay = pointerReplay {
            sendPointerDirect(x: replay.x, y: replay.y,
                              buttons: replay.buttons)
        }
    }

    func setInputGate(open: Bool) {
        inputLock.lock()
        let wasOpen = inputGateOpen
        inputGateOpen = open
        var releases: [UInt32] = []
        var releasePointer = false
        var pos = lastPointerPos
        if wasOpen && !open {
            releases = Array(heldKeys)
            releasePointer = heldPointerButtons != 0
            pos = lastPointerPos
            heldKeys.removeAll()
            heldPointerButtons = 0
            lastPointerButtons = 0
        }
        inputLock.unlock()
        // send() hops to sendQueue FIFO: drains scheduled by
        // pre-pause pushes run first, releases land after them.
        // Desired state survives the close: a hold still held
        // at resume is re-pressed by replayDesiredInput, a
        // release during the pause zeroes it first.
        for keysym in releases { sendKeyMsg(keysym, down: false) }
        if releasePointer {
            sendPointerDirect(x: pos.x, y: pos.y, buttons: 0)
        }
        if open { replayDesiredInput() }
    }
    /// Drain scratch, touched only on sendQueue (1024 events x
    /// 8-byte key message worst case).
    private var inputDrainBuf = [UInt8](repeating: 0, count: 8192)
    /// Measured presentation rate (BOOST: honest FPS for the
    /// governor/HUD instead of a guessed number).
    private var fpsMeter = core_fps_make()
    /// Predictive pacing (BOOST): delay the next update request
    /// so the frame arrives at the publish slot instead of being
    /// encoded/blitted early and coalesced away. Touched only by
    /// the message-loop thread; lastPublishNs is written under
    /// publishLock in publishFrame and read under it here.
    private var pacer = core_pacer_make()
    private var lastPublishNs: UInt64 = 0
    private(set) var measuredFPS: Double = 0
    private let lock = NSLock()
    private let sendLock = NSLock()
    /// Input sends run here, never on the caller's (main) thread:
    /// a blocking write to a stalled QEMU must not freeze UI.
    private let sendQueue = DispatchQueue(label: "linovavm.vnc-send", qos: .userInteractive)
    /// Display ceiling cached once: a manual 240 FPS cap on a
    /// 60 Hz panel made VNC receive+blit 4x the frames Metal
    /// could ever show.
    private let displayMaxFPS = max(UIScreen.main.maximumFramesPerSecond, 1)
    private var minPublishInterval: TimeInterval {
        let fps = fpsLimit > 0 ? fpsLimit : (JITManager.isAvailable ? 60 : 30)
        return 1.0 / Double(max(min(fps, displayMaxFPS), 1))
    }

    func connect(port: Int) {
        guard (1...65535).contains(port) else { return }
        disconnect()
        publishLock.lock()
        firstFramePending = true
        publishLock.unlock()
        fdLock.lock()
        generation += 1
        let gen = generation
        attemptInFlight = true
        attemptStartedAt = Date()
        attemptStage = "подключаюсь к порту \(port)"
        attemptFailure = ""
        fdLock.unlock()
        let t = Thread { [weak self] in self?.run(port: port, generation: gen) }
        t.name = "vnc-client"
        // BOOST: the frame path competes with the QEMU threads
        // for cores; userInteractive keeps it on performance
        // cores instead of efficiency cores.
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    func disconnect() {
        fdLock.lock()
        generation += 1
        attemptInFlight = false
        linkUp = false
        lastUpdateAt = nil
        let old = fd
        fd = -1
        let oldHandshake = handshakeFD
        handshakeFD = -1
        fdLock.unlock()
        inputLock.lock()
        // Sent state dies with the session (QEMU lifts keys
        // on disconnect); desired survives so the next
        // handshake replays holds the producer still holds.
        heldKeys.removeAll()
        heldPointerButtons = 0
        lastPointerButtons = 0
        sentClipboard = nil
        inputLock.unlock()
        publishLock.lock()
        frameDirty = false
        frameDirtyPresentedPixels = false
        publishLock.unlock()
        // shutdown only: the owning run thread wakes from read()
        // and closes its own socket. Closing here would let the
        // fd number be reused while that thread still holds it.
        if old >= 0 { shutdown(old, Int32(SHUT_RDWR)) }
        if oldHandshake >= 0 {
            shutdown(oldHandshake, Int32(SHUT_RDWR))
        }
        // Drop queued input so it cannot replay on reconnect;
        // ordered on sendQueue ahead of any later drain.
        sendQueue.async { [weak self] in
            guard let self else { return }
            var buf = [UInt8](repeating: 0, count: 8192)
            while core_input_pending(self.inputQueue) > 0 {
                _ = buf.withUnsafeMutableBufferPointer {
                    core_input_drain_msgs(self.inputQueue,
                                          $0.baseAddress,
                                          Int32($0.count), 1024, nil)
                }
            }
        }
        // Guarded publish: disconnect() runs on every connect()
        // too, and an unguarded @Published write redraws every
        // observer even when the value did not change.
        DispatchQueue.main.async { [weak self] in
            if self?.connected == true { self?.connected = false }
        }
    }

    private func isCurrent(_ gen: Int) -> Bool {
        fdLock.lock()
        defer { fdLock.unlock() }
        return generation == gen
    }

    /// True while a connect/handshake is still making
    /// progress; older than `attemptBudget` = stuck.
    var isAttemptInFlight: Bool {
        fdLock.lock()
        defer { fdLock.unlock() }
        return attemptInFlight
            && Date().timeIntervalSince(attemptStartedAt)
                < Self.attemptBudget
    }

    /// Seconds since the link came up / last
    /// FramebufferUpdate, nil when not connected. Before
    /// the first frame this is the freeze detector: a
    /// healthy QEMU answers the initial non-incremental
    /// request promptly, a surface-switch-frozen one
    /// never answers at all.
    var frameStallSeconds: TimeInterval? {
        fdLock.lock()
        defer { fdLock.unlock() }
        guard linkUp else { return nil }
        return Date().timeIntervalSince(
            max(linkUpAt, lastUpdateAt ?? linkUpAt))
    }

    /// Non-incremental update request on the live link:
    /// cures the lost-dirty-bits variant of the QEMU
    /// surface-switch race without a reconnect. The
    /// stuck-job_update variant refuses even this — the
    /// watchdog escalates to a reconnect next interval.
    /// Sent via the input path (sendQueue + sendLock), so
    /// it can never interleave bytes with input or with
    /// the message loop's own update requests.
    func requestFullRefresh() {
        lock.lock()
        let w = width
        let h = height
        lock.unlock()
        guard w > 0, h > 0 else { return }
        var msg: [UInt8] = [3, 0, 0, 0, 0, 0,
                            UInt8((w >> 8) & 0xff),
                            UInt8(w & 0xff),
                            UInt8((h >> 8) & 0xff),
                            UInt8(h & 0xff)]
        send(&msg)
    }

    /// Fire `handler` on the next presented pixel update.
    /// Replaces any previous one-shot. Not cleared by
    /// reconnect: the desktop frame may arrive on the new link.
    func armNextPresentedFrame(_ handler: @escaping () -> Void) {
        publishLock.lock()
        nextPresentedHandler = handler
        publishLock.unlock()
    }

    func cancelNextPresentedFrame() {
        publishLock.lock()
        nextPresentedHandler = nil
        publishLock.unlock()
    }

    /// Human phase / last failure for the boot screen and
    /// journal: which RFB step is waiting or failed.
    var attemptSummary: String {
        fdLock.lock()
        defer { fdLock.unlock() }
        return attemptFailure.isEmpty
            ? attemptStage : attemptFailure
    }

    private func setStage(_ gen: Int, _ text: String) {
        fdLock.lock()
        if generation == gen { attemptStage = text }
        fdLock.unlock()
    }

    private func failAttempt(_ gen: Int, _ text: String) {
        fdLock.lock()
        if generation == gen {
            attemptFailure = text
            attemptInFlight = false
        }
        fdLock.unlock()
        Stability.journal("vnc attempt failed: \(text)")
    }

    private func setReceiveTimeout(_ socketFD: Int32,
                                   seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &tv,
                   socklen_t(MemoryLayout<timeval>.size))
    }

    /// Live FPS that decays when frames stop arriving (the stored
    /// measuredFPS is only recomputed on publish, so a hung guest
    /// kept reporting its last healthy rate forever).
    func currentMeasuredFPS() -> Double {
        publishLock.lock()
        defer { publishLock.unlock() }
        return core_fps_value(&fpsMeter, core_now_ns())
    }

    // MARK: - Input

    func pointer(x: Int, y: Int, buttons: UInt8) {
        let socketFD = currentFD()
        inputLock.lock()
        // Desired mask/pos always recorded: a release during
        // pause/handshake must cancel the replay, a hold
        // through it must be re-asserted after.
        desiredPointerButtons = buttons
        lastPointerPos = (x, y)
        let droppableMove = buttons == lastPointerButtons
        guard inputGateOpen, socketFD >= 0 else {
            inputLock.unlock(); return
        }
        lastPointerButtons = buttons
        heldPointerButtons = buttons
        // Lock held across push/enqueue: a gate close racing
        // between check and push would collect releases first
        // and this down would land after its own up — stuck.
        defer { inputLock.unlock() }
        let ev = CoreInputEvent(type: 1, buttons: buttons,
                                reserved: 0, x: Int32(x),
                                y: Int32(y), keysym: 0)
        if core_input_push(inputQueue, ev) == 1 {
            scheduleInputDrainIfNeeded()
        } else if !droppableMove {
            // Queue full (consumer stalled past 1024 events):
            // a click must never vanish — direct send, order
            // vs queued moves is the lesser evil vs stuck button.
            sendPointerDirect(x: x, y: y, buttons: buttons)
        }
        // Droppable move on a full queue: next move replaces it.
    }

    func key(_ keysym: UInt32, down: Bool) {
        let socketFD = currentFD()
        inputLock.lock()
        if down {
            let count = (desiredHeldKeys[keysym] ?? 0) + 1
            desiredHeldKeys[keysym] = count
            // Only the 0->1 edge reaches the guest, and only
            // when it can: gate closed or handshake pending
            // records desired and replayDesiredInput delivers
            // it later instead of queueing a down drainInput
            // would discard while heldKeys claimed it sent.
            guard count == 1, inputGateOpen, socketFD >= 0 else {
                inputLock.unlock(); return
            }
            heldKeys.insert(keysym)
        } else {
            let count = max(0, (desiredHeldKeys[keysym] ?? 0) - 1)
            desiredHeldKeys[keysym] = count == 0 ? nil : count
            // Up only on the 1->0 edge and only if this
            // session sent the down; fd < 0 means QEMU's
            // disconnect lift already handled the guest side.
            guard count == 0, heldKeys.contains(keysym) else {
                inputLock.unlock(); return
            }
            heldKeys.remove(keysym)
            guard socketFD >= 0 else {
                inputLock.unlock(); return
            }
        }
        defer { inputLock.unlock() }
        let ev = CoreInputEvent(type: down ? 2 : 3, buttons: 0,
                                reserved: 0, x: 0, y: 0,
                                keysym: keysym)
        if core_input_push(inputQueue, ev) == 1 {
            scheduleInputDrainIfNeeded()
        } else {
            var msg = [UInt8](repeating: 0, count: 8)
            _ = msg.withUnsafeMutableBufferPointer {
                core_key_msg($0.baseAddress, keysym, down ? 1 : 0)
            }
            send(&msg)
        }
    }

    /// Schedule a drain only when this push made the queue
    /// non-empty; the drain itself reschedules if events landed
    /// while it was writing, so nothing strands and ordering vs
    /// typeText/clipboard blocks on sendQueue is preserved.
    private func scheduleInputDrainIfNeeded() {
        guard core_input_pending(inputQueue) == 1 else { return }
        sendQueue.async { [weak self] in self?.drainInput() }
    }

    /// sendQueue only: coalesce everything queued into one write.
    private func drainInput() {
        var consumed: Int32 = 0
        let n = inputDrainBuf.withUnsafeMutableBufferPointer { buf in
            core_input_drain_msgs(inputQueue, buf.baseAddress,
                                  Int32(buf.count), 1024, &consumed)
        }
        if n > 0 {
            fdLock.lock()
            let socketFD = fd
            fdLock.unlock()
            if socketFD >= 0 {
                // Write straight from the drain buffer: the
                // Array copy per drain was pure allocator churn
                // at drag rate (send is synchronous here).
                inputDrainBuf.withUnsafeBufferPointer { buf in
                    writeAll(socketFD, buf.baseAddress!, Int(n))
                }
            }
            // fd < 0: disconnected — drained and discarded, so
            // stale input never replays into the next session.
        }
        if core_input_pending(inputQueue) > 0 {
            sendQueue.async { [weak self] in self?.drainInput() }
        }
    }

    private func sendPointerDirect(x: Int, y: Int, buttons: UInt8) {
        var msg = [UInt8](repeating: 0, count: 6)
        _ = msg.withUnsafeMutableBufferPointer {
            core_pointer_msg($0.baseAddress, Int32(x), Int32(y), buttons)
        }
        send(&msg)
    }

    /// Clipboard/type caps: a 100 MB paste or a million-char
    /// typeText must not allocate unbounded buffers (jetsam).
    static let clipboardCap = 1_048_576
    static let typeTextCap = 65_536

    /// iOS clipboard -> guest clipboard (RFB ClientCutText).
    /// Only the pasteboard read stays on the caller (main).
    /// The intent is recorded as desired even while paused
    /// or mid-handshake; deliverDesiredClipboard sends it
    /// when the guest can actually receive it.
    func sendClipboard() {
        guard clipboardEnabled,
              let text = UIPasteboard.general.string else { return }
        inputLock.lock()
        desiredClipboard = text
        inputLock.unlock()
        deliverDesiredClipboard()
    }

    /// Send desired clipboard the guest does not have yet.
    /// Construction runs on sendQueue, in order with every
    /// other send() block: building the up-to-1 MB message
    /// used to copy the whole text twice on main and froze
    /// the UI on a big paste. Sent is claimed under
    /// inputLock before queueing (idempotent replays), and
    /// unclaimed if the async recheck finds the gate shut
    /// or the session replaced, so the next door retries
    /// instead of the paste vanishing.
    private func deliverDesiredClipboard() {
        guard clipboardEnabled else { return }
        let socketFD = currentFD()
        inputLock.lock()
        guard inputGateOpen, socketFD >= 0,
              let text = desiredClipboard,
              text != sentClipboard else {
            inputLock.unlock(); return
        }
        sentClipboard = text
        inputLock.unlock()
        sendQueue.async { [weak self] in
            guard let self else { return }
            var bytes = Array(text.utf8.prefix(Self.clipboardCap))
            if bytes.count == Self.clipboardCap {
                // The cap can split a multi-byte scalar;
                // a truncated tail is invalid UTF-8 for
                // the guest. Drop the partial scalar.
                var i = bytes.count - 1
                var cont = 0
                while i >= 0, cont < 3,
                      (bytes[i] & 0xC0) == 0x80 {
                    i -= 1; cont += 1
                }
                if i >= 0 {
                    let lead = bytes[i]
                    let need = lead < 0x80 ? 1
                        : lead < 0xE0 ? 2
                        : lead < 0xF0 ? 3 : 4
                    if bytes.count - i < need {
                        bytes.removeLast(bytes.count - i)
                    }
                }
            }
            var msg: [UInt8] = [6, 0, 0, 0,
                                UInt8((bytes.count >> 24) & 0xff),
                                UInt8((bytes.count >> 16) & 0xff),
                                UInt8((bytes.count >> 8) & 0xff),
                                UInt8(bytes.count & 0xff)] + bytes
            self.inputLock.lock()
            let gateOpen = self.inputGateOpen
            self.inputLock.unlock()
            self.fdLock.lock()
            let stillCurrent = self.fd == socketFD
            self.fdLock.unlock()
            if gateOpen && stillCurrent {
                self.send(&msg, to: socketFD)
            } else {
                // Unclaim only our own claim: a newer
                // desired may already have replaced it.
                self.inputLock.lock()
                if self.sentClipboard == text {
                    self.sentClipboard = nil
                }
                self.inputLock.unlock()
            }
        }
    }

    func typeText(_ text: String) {
        // One write for the whole string (C++ core builds the
        // down+up pairs), not 2*N socket writes. Built on
        // sendQueue: a 64k-char paste is a 1 MB message and
        // 64k closure calls — that work has no business on
        // the caller's (main) thread.
        guard !text.isEmpty else { return }
        inputLock.lock()
        let gateOpen = inputGateOpen
        inputLock.unlock()
        guard gateOpen else { return }
        fdLock.lock()
        let socketFD = fd
        fdLock.unlock()
        guard socketFD >= 0 else { return }
        sendQueue.async { [weak self] in
            guard let self else { return }
            let keysyms: [UInt32] = text.unicodeScalars
                .prefix(Self.typeTextCap).map {
                $0.value < 0x100 ? $0.value : 0x0100_0000 + $0.value
            }
            guard !keysyms.isEmpty else { return }
            var msg = [UInt8](repeating: 0, count: keysyms.count * 16)
            let nKeys = keysyms.count
            let n = msg.withUnsafeMutableBufferPointer { out in
                keysyms.withUnsafeBufferPointer { ks in
                    core_type_msgs(out.baseAddress, ks.baseAddress,
                                   Int32(nKeys))
                }
            }
            msg.removeLast(msg.count - Int(n))
            self.inputLock.lock()
            let gateOpen = self.inputGateOpen
            self.inputLock.unlock()
            self.fdLock.lock()
            let stillCurrent = self.fd == socketFD
            self.fdLock.unlock()
            if gateOpen && stillCurrent {
                self.send(&msg, to: socketFD)
            }
        }
    }

    // MARK: - Protocol

    private func run(port: Int, generation gen: Int) {
        var socketFD: Int32 = -1
        var lastErrno: Int32 = 0
        // QEMU starts listening during init; retry for a while.
        for _ in 0..<100 {
            guard isCurrent(gen) else { return }
            let s = socket(AF_INET, SOCK_STREAM, 0)
            guard s >= 0 else {
                failAttempt(gen, "socket() errno=\(errno)")
                return
            }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Foundation.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 {
                var one: Int32 = 1
                setsockopt(s, Int32(IPPROTO_TCP), TCP_NODELAY,
                           &one, socklen_t(MemoryLayout<Int32>.size))
                // No SIGPIPE if QEMU drops the link mid-write.
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE,
                           &one, socklen_t(MemoryLayout<Int32>.size))
                // BOOST: a 1 MB receive buffer absorbs a full
                // Raw frame burst (1280x720x4 = 3.7 MB in rects)
                // without stalling QEMU's VNC writer mid-frame.
                var rcvBuf: Int32 = 1 << 20
                setsockopt(s, SOL_SOCKET, SO_RCVBUF,
                           &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
                socketFD = s
                break
            }
            lastErrno = errno
            close(s)
            Thread.sleep(forTimeInterval: 0.2)
        }
        guard socketFD >= 0 else {
            if isCurrent(gen) {
                Stability.journal(
                    "vnc tcp connect exhausted port=\(port)")
            }
            failAttempt(gen, "порт \(port) не принимает "
                + "подключения (errno=\(lastErrno)): "
                + "VNC-сервер QEMU не слушает")
            return
        }
        Stability.journal("vnc tcp connected port=\(port)")
        fdLock.lock()
        if generation == gen { handshakeFD = socketFD }
        fdLock.unlock()
        // Fresh connection: no buffered bytes may leak from
        // the previous session into this handshake.
        resetRecvBuffer()
        setStage(gen, "порт открыт, жду приветствие RFB")
        // A silent server must not hang the attempt
        // forever; lifted once the handshake is done.
        setReceiveTimeout(socketFD,
                          seconds: Self.handshakeTimeoutSec)
        guard isCurrent(gen),
              handshake(socketFD, generation: gen) else {
            if isCurrent(gen) {
                failAttempt(gen,
                    "рукопожатие RFB: \(attemptSummary)")
            }
            finish(socketFD, generation: gen)
            return
        }
        setReceiveTimeout(socketFD, seconds: 0)
        fdLock.lock()
        if generation == gen {
            // Publish for input/refresh only now: writers
            // must never write into a live handshake.
            fd = socketFD
            handshakeFD = -1
            attemptInFlight = false
            attemptStage = "связь с экраном установлена"
            linkUp = true
            linkUpAt = Date()
            lastUpdateAt = nil
        }
        fdLock.unlock()
        Stability.journal(
            "vnc handshake ok \(width)x\(height) "
            + "port=\(port), waiting first frame")
        // Fresh session, guest holds nothing (QEMU lifted
        // keys at disconnect): re-press desired holds.
        replayDesiredInput()
        DispatchQueue.main.async { [weak self] in
            if self?.isCurrent(gen) == true { self?.connected = true }
        }
        requestUpdate(socketFD, incremental: false)
        messageLoop(socketFD, generation: gen)
        finish(socketFD, generation: gen)
    }

    /// Owning thread's cleanup: close our own socket, and only
    /// touch shared state if no newer connection replaced us.
    private func finish(_ socketFD: Int32, generation gen: Int) {
        fdLock.lock()
        let wasCurrent = generation == gen
        if wasCurrent {
            generation += 1
            attemptInFlight = false
            linkUp = false
            lastUpdateAt = nil
            if fd == socketFD { fd = -1 }
            if handshakeFD == socketFD { handshakeFD = -1 }
        }
        fdLock.unlock()
        if wasCurrent {
            inputLock.lock()
            heldKeys.removeAll()
            heldPointerButtons = 0
            lastPointerButtons = 0
            sentClipboard = nil
            inputLock.unlock()
        }
        shutdown(socketFD, Int32(SHUT_RDWR))
        close(socketFD)
        if wasCurrent {
            DispatchQueue.main.async { [weak self] in
                if self?.connected == true {
                    self?.connected = false
                }
            }
        }
    }

    private func handshake(_ socketFD: Int32,
                           generation gen: Int) -> Bool {
        // Server version "RFB 003.008\n"
        guard let version = recvExact(socketFD, generation: gen, 12),
              String(bytes: version, encoding: .ascii)?.hasPrefix("RFB ") == true
        else {
            setStage(gen, "сервер не прислал версию RFB за "
                + "\(Self.handshakeTimeoutSec) с (главный "
                + "цикл QEMU занят или порт чужой)")
            return false
        }
        setStage(gen, "жду типы безопасности")
        var clientVersion = Array("RFB 003.008\n".utf8)
        send(&clientVersion, to: socketFD)
        // Security types
        guard let count = recvExact(socketFD, generation: gen, 1), count[0] > 0,
              let types = recvExact(socketFD, generation: gen, Int(count[0])),
              types.contains(1) else {   // 1 = None
            setStage(gen, "сервер не предложил вход без "
                + "пароля (типы безопасности)")
            return false
        }
        var choice: [UInt8] = [1]
        send(&choice, to: socketFD)
        // Security result (RFB 3.8)
        guard let result = recvExact(socketFD, generation: gen, 4),
              result == [0, 0, 0, 0] else {
            setStage(gen, "сервер отклонил вход (SecurityResult)")
            return false
        }
        setStage(gen, "жду ServerInit")
        // ClientInit: shared
        var shared: [UInt8] = [1]
        send(&shared, to: socketFD)
        // ServerInit: width, height, pixel format (16), name length, name
        guard let initMsg = recvExact(socketFD, generation: gen, 24) else {
            setStage(gen, "сервер не прислал ServerInit")
            return false
        }
        width = Int(initMsg[0]) << 8 | Int(initMsg[1])
        height = Int(initMsg[2]) << 8 | Int(initMsg[3])
        let nameLen = Int(initMsg[20]) << 24 | Int(initMsg[21]) << 16
                    | Int(initMsg[22]) << 8 | Int(initMsg[23])
        if nameLen > 0 {
            guard nameLen <= 65_536,
                  discardExact(socketFD, generation: gen, nameLen) else {
                setStage(gen, "битое имя рабочего стола "
                    + "в ServerInit")
                return false
            }
        }
        guard Self.validSize(width, height) else {
            setStage(gen, "недопустимый размер экрана "
                + "\(width)x\(height)")
            Stability.journal("vnc bad initial size \(width)x\(height)")
            return false
        }
        guard isCurrent(gen) else { return false }
        lock.lock()
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        core_dirty_reset(&dirty)
        resetTilesLocked()
        needsFullUpload = true
        guestWidth = width
        guestHeight = height
        lock.unlock()

        // SetPixelFormat: 32bpp, depth 24, little-endian, true colour,
        // RGB shifts 16/8/0 -> bytes in memory B,G,R,X.
        var spf: [UInt8] = [0, 0, 0, 0,
                            32, 24, 0, 1,
                            0, 255, 0, 255, 0, 255,
                            16, 8, 0, 0, 0, 0]
        send(&spf, to: socketFD)
        // SetEncodings: CopyRect first (cheapest for moves/scrolls),
        // Raw, + DesktopSize pseudo-encoding (-223) so a guest
        // resolution change resizes our framebuffer instead of
        // corrupting it.
        var enc: [UInt8] = [2, 0, 0, 3,
                            0, 0, 0, 1,          // CopyRect
                            0, 0, 0, 0,          // Raw
                            0xff, 0xff, 0xff, 0x21]  // -223 DesktopSize
        send(&enc, to: socketFD)
        return true
    }

    private func requestUpdate(_ socketFD: Int32, incremental: Bool) {
        var msg: [UInt8] = [3, incremental ? 1 : 0,
                            0, 0, 0, 0,
                            UInt8((width >> 8) & 0xff), UInt8(width & 0xff),
                            UInt8((height >> 8) & 0xff), UInt8(height & 0xff)]
        send(&msg, to: socketFD)
    }

    private func messageLoop(_ socketFD: Int32,
                             generation gen: Int) {
        while true {
            // A replaced session stops here instead of
            // blitting its last rects into the new
            // session's framebuffer at old coordinates.
            guard isCurrent(gen) else { return }
            guard recvSmall(socketFD, generation: gen, 1) else { return }
            switch smallBuf[0] {
            case 0: // FramebufferUpdate
                // Only an update carrying real pixels proves
                // the screen is alive. A 0-rect update or a
                // DesktopSize-only update (the virtio-gpu
                // SET_SCANOUT surface switch itself) used to
                // count as the first frame: waitingFirstFrame
                // cleared, the watchdog stall ladder disarmed
                // forever, and a frozen black screen was
                // never refreshed or reconnected.
                // Transfer sample starts at the header: idle time
                // waiting for the guest to dirty a rect is not
                // transfer time and must not inflate the EMA.
                let recvStartNs = core_now_ns()
                guard recvSmall(socketFD, generation: gen, 3) else { return }
                let rects = Int(smallBuf[1]) << 8 | Int(smallBuf[2])
                var presentedPixels = false
                for _ in 0..<rects {
                    guard recvSmall(socketFD, generation: gen, 12) else { return }
                    let x = Int(smallBuf[0]) << 8 | Int(smallBuf[1])
                    let y = Int(smallBuf[2]) << 8 | Int(smallBuf[3])
                    let w = Int(smallBuf[4]) << 8 | Int(smallBuf[5])
                    let h = Int(smallBuf[6]) << 8 | Int(smallBuf[7])
                    let encoding = Int32(bitPattern:
                        UInt32(smallBuf[8]) << 24
                        | UInt32(smallBuf[9]) << 16
                        | UInt32(smallBuf[10]) << 8
                        | UInt32(smallBuf[11]))
                    if encoding == -223 {
                        // DesktopSize: rect w/h is the new size, no data.
                        guard Self.validSize(w, h) else {
                            Stability.journal("vnc bad DesktopSize \(w)x\(h)")
                            return
                        }
                        lock.lock()
                        width = w
                        height = h
                        guestWidth = w
                        guestHeight = h
                        pixels = [UInt8](repeating: 0, count: w * h * 4)
                        core_dirty_reset(&dirty)
                        resetTilesLocked()
                        needsFullUpload = true
                        lock.unlock()
                        requestUpdate(socketFD, incremental: false)
                        continue
                    }
                    if encoding == 1 {
                        // CopyRect: 4-byte source position, then a
                        // local framebuffer copy. No pixel transfer.
                        guard recvSmall(socketFD, generation: gen, 4) else { return }
                        let sx = Int(smallBuf[0]) << 8 | Int(smallBuf[1])
                        let sy = Int(smallBuf[2]) << 8 | Int(smallBuf[3])
                        copyRect(sx: sx, sy: sy, dx: x, dy: y, w: w, h: h)
                        if w > 0, h > 0, x < width, y < height {
                            presentedPixels = true
                        }
                        continue
                    }
                    guard encoding == 0 else { return }  // Raw
                    // Guest-controlled rect size: cap before any
                    // allocation (see maxDimension). A rect fully
                    // off-screen is consumed and dropped in chunks
                    // so the protocol stays in sync without a
                    // framebuffer-sized scratch allocation.
                    guard Self.validSize(w, h) else {
                        Stability.journal("vnc bad raw rect \(w)x\(h)")
                        return
                    }
                    if x >= width || y >= height {
                        guard discardExact(socketFD, generation: gen, w * h * 4) else { return }
                        continue
                    }
                    // Reuse one scratch buffer: allocating a fresh
                    // [UInt8] per rect churned the allocator at
                    // frame rate.
                    let needed = w * h * 4
                    if scratch.count < needed {
                        scratch = [UInt8](repeating: 0, count: needed)
                    }
                    guard recvInto(socketFD, generation: gen, &scratch, count: needed) else { return }
                    blit(scratch, x: x, y: y, w: w, h: h)
                    presentedPixels = true
                }
                let arrivalNs = core_now_ns()
                core_pacer_observe(&pacer,
                                   arrivalNs &- recvStartNs,
                                   arrivalNs)
                if presentedPixels {
                    fdLock.lock()
                    lastUpdateAt = Date()
                    fdLock.unlock()
                } else if rects > 0 {
                    Stability.journal(
                        "vnc update without pixels rects=\(rects)"
                        + " (DesktopSize/off-screen; not a frame)")
                }
                publishFrame(generation: gen,
                             presentedPixels: presentedPixels)
                // Predictive pacing: if the guest outruns the
                // presentation cap, hold the request so the next
                // frame lands on the publish slot (core caps the
                // hold at 40 ms; 0 = old immediate behaviour).
                // Sleeping on this dedicated thread is safe: the
                // only server messages that can wait are bell /
                // cut-text, and disconnect shutdown still wakes
                // the following recv.
                publishLock.lock()
                let lastPub = lastPublishNs
                publishLock.unlock()
                let delayNs = core_pacer_delay_ns(
                    &pacer, core_now_ns(), lastPub,
                    UInt64(minPublishInterval * 1_000_000_000))
                if delayNs > 0 {
                    Thread.sleep(forTimeInterval:
                        Double(delayNs) / 1_000_000_000)
                }
                requestUpdate(socketFD, incremental: true)
            case 1: // SetColourMapEntries — skip
                guard recvSmall(socketFD, generation: gen, 5) else { return }
                let count = Int(smallBuf[3]) << 8 | Int(smallBuf[4])
                // Discard in chunks: recvExact allocated up to
                // 384 KB for bytes nobody ever reads.
                guard discardExact(socketFD, generation: gen, count * 6) else { return }
            case 2: // Bell — ignore
                break
            case 3: // ServerCutText — guest clipboard -> iOS clipboard
                guard recvSmall(socketFD, generation: gen, 7) else { return }
                let len = Int(smallBuf[3]) << 24 | Int(smallBuf[4]) << 16
                        | Int(smallBuf[5]) << 8 | Int(smallBuf[6])
                if len > 1_048_576 {
                    // Clipboard bomb guard: consume in chunks,
                    // never allocate the claimed length.
                    guard len <= 67_108_864, discardExact(socketFD, generation: gen, len) else { return }
                } else if len > 0 {
                    guard let data = recvExact(socketFD, generation: gen, len) else { return }
                    if clipboardEnabled,
                       let text = String(bytes: data, encoding: .utf8) {
                        inputLock.lock()
                        // Echo of our own ClientCutText:
                        // the pasteboard already holds it,
                        // rewriting only bumps changeCount.
                        let echo = text == sentClipboard
                            || text == desiredClipboard
                        // Guest is the newest writer:
                        // desired follows it, or a
                        // reconnect replay would push
                        // stale iOS text over this copy.
                        desiredClipboard = text
                        sentClipboard = text
                        inputLock.unlock()
                        if !echo {
                            DispatchQueue.main.async {
                                UIPasteboard.general.string = text
                            }
                        }
                    }
                }
            default:
                return
            }
        }
    }

    /// Caller must hold `lock`. Union in C++ core: no Swift
    /// tuple traffic per rect.
    private func markDirty(x: Int, y: Int, w: Int, h: Int) {
        core_dirty_add(&dirty, Int32(width), Int32(height),
                       Int32(x), Int32(y), Int32(w), Int32(h))
        if tilesX > 0 {
            tileMask.withUnsafeMutableBufferPointer { mask in
                _ = core_dirty_tiles(mask.baseAddress, Int32(tilesX),
                                     Int32(width), Int32(height),
                                     Int32(x), Int32(y),
                                     Int32(w), Int32(h))
            }
        }
    }

    /// Caller must hold `lock`. Sizes the tile mask to the current
    /// framebuffer and clears it.
    private func resetTilesLocked() {
        tilesX = (width + 63) / 64
        tilesY = (height + 63) / 64
        tileMask = [UInt64](repeating: 0,
                            count: max(1, (tilesX * tilesY + 63) / 64))
    }

    /// The Metal side recreated its texture (new view / resize):
    /// the next upload must be the full frame, not a dirty region
    /// on top of uninitialised texture memory.
    func requestFullUpload() {
        lock.lock()
        needsFullUpload = true
        lock.unlock()
    }

    private func blit(_ data: [UInt8], x: Int, y: Int, w: Int, h: Int) {
        lock.lock()
        defer { lock.unlock() }
        markDirty(x: x, y: y, w: w, h: h)
        pixels.withUnsafeMutableBufferPointer { dst in
            data.withUnsafeBufferPointer { src in
                core_blit(dst.baseAddress, Int32(width), Int32(height),
                          src.baseAddress, Int32(x), Int32(y),
                          Int32(w), Int32(h))
            }
        }
    }

    private func copyRect(sx: Int, sy: Int, dx: Int, dy: Int, w: Int, h: Int) {
        lock.lock()
        defer { lock.unlock() }
        markDirty(x: dx, y: dy, w: w, h: h)
        pixels.withUnsafeMutableBufferPointer { buf in
            core_copy_rect(buf.baseAddress, Int32(width), Int32(height),
                           Int32(sx), Int32(sy), Int32(dx), Int32(dy),
                           Int32(w), Int32(h))
        }
    }

    private func publishFrame(generation gen: Int,
                              presentedPixels: Bool) {
        // Frame pacing, RetroArch-style: present at most at the
        // cap, but wait only the *remainder* of the interval so
        // coalescing never adds a full frame of input latency.
        // The guest still gets its incremental-update request
        // every time, so no pixels are lost. Called from the
        // message-loop thread and the delayed-coalesce queue, so
        // the pacing state is locked; the callback fires outside.
        publishLock.lock()
        // A delayed coalesce from a dead session must not
        // consume the new session's firstFramePending or
        // publish its (empty) framebuffer as a frame.
        // firstFramePending is reset under publishLock in
        // connect(), after disconnect() bumps generation,
        // so this check cannot race the reset.
        guard isCurrent(gen) else {
            publishLock.unlock()
            return
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastPublish)
        if elapsed < minPublishInterval {
            frameDirtyPresentedPixels =
                frameDirtyPresentedPixels || presentedPixels
            frameDirty = true
            if !coalesceScheduled {
                coalesceScheduled = true
                let wait = minPublishInterval - elapsed
                DispatchQueue.global(qos: .userInteractive)
                    .asyncAfter(deadline: .now() + wait) { [weak self] in
                        guard let self else { return }
                        self.publishLock.lock()
                        let dirty = self.frameDirty
                        self.coalesceScheduled = false
                        self.publishLock.unlock()
                        if dirty {
                            self.publishFrame(
                                generation: gen,
                                presentedPixels: false)
                        }
                    }
            }
            publishLock.unlock()
            return
        }
        let presented = presentedPixels
            || frameDirtyPresentedPixels
        lastPublish = now
        frameDirty = false
        frameDirtyPresentedPixels = false
        let nowNs = core_now_ns()
        lastPublishNs = nowNs
        core_fps_push(&fpsMeter, nowNs)
        measuredFPS = core_fps_value(&fpsMeter, nowNs)
        frameVersion &+= 1
        let first = firstFramePending && presented
        if presented { firstFramePending = false }
        let desktop = presented ? nextPresentedHandler : nil
        if presented { nextPresentedHandler = nil }
        publishLock.unlock()
        if first {
            Stability.journal("vnc first frame received")
            onFirstFrame?()
        }
        desktop?()
        onFrameReady?()
    }

    /// Zero-copy access to the pixel buffer for the Metal upload.

    /// Upload-plan variant (BOOST): hands the Metal side the
    /// cheapest set of rectangles covering everything changed
    /// since the last upload — the exact union rect for a local
    /// change, merged 64x64 dirty tiles for diagonal changes
    /// (cursor + clock: ~36 KB instead of the 3.6 MB union), or
    /// the full frame when that is cheapest / forced. The core
    /// picks by byte cost, charging each extra texture.replace
    /// call a fixed overhead. Clears dirty state only when the
    /// closure reports success.
    func withUploadRegions(
        _ body: (UnsafePointer<UInt8>, Int, Int,
                 UnsafeBufferPointer<CoreRect>, Int) -> Bool
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard width > 0, height > 0, !pixels.isEmpty else { return false }
        var rectCount = 0
        if needsFullUpload {
            uploadRects[0] = CoreRect(x: 0, y: 0,
                                      w: Int32(width), h: Int32(height))
            rectCount = 1
        } else if dirty.valid != 0 {
            let union = CoreRect(x: dirty.x0, y: dirty.y0,
                                 w: dirty.x1 - dirty.x0,
                                 h: dirty.y1 - dirty.y0)
            let unionPx = Int64(union.w) * Int64(union.h)
            var runs = -1
            var tilePx: Int64 = 0
            if tilesX > 0 {
                runs = Int(tileMask.withUnsafeBufferPointer { mask in
                    uploadRects.withUnsafeMutableBufferPointer { out in
                        core_dirty_runs(mask.baseAddress, Int32(tilesX),
                                        Int32(tilesY), Int32(width),
                                        Int32(height), out.baseAddress,
                                        Int32(out.count))
                    }
                })
                if runs > 0 {
                    for i in 0..<runs {
                        tilePx += Int64(uploadRects[i].w)
                            * Int64(uploadRects[i].h)
                    }
                }
            }
            let plan = core_choose_upload(
                unionPx, runs > 0 ? tilePx : 0, Int32(max(runs, 0)),
                Int64(width) * Int64(height))
            switch plan {
            case 2:
                rectCount = runs
            case 3:
                uploadRects[0] = CoreRect(x: 0, y: 0, w: Int32(width),
                                          h: Int32(height))
                rectCount = 1
            default:
                uploadRects[0] = union
                rectCount = 1
            }
        }
        if rectCount == 0 { return true }
        let ok = pixels.withUnsafeBufferPointer { buf in
            uploadRects.withUnsafeBufferPointer { rects in
                body(buf.baseAddress!, width, height,
                     UnsafeBufferPointer(start: rects.baseAddress,
                                         count: rectCount),
                     width * 4)
            }
        }
        if ok {
            core_dirty_reset(&dirty)
            for i in tileMask.indices { tileMask[i] = 0 }
            needsFullUpload = false
        }
        return ok
    }

    /// Screenshot without touching the caller's thread: the
    /// framebuffer copy (up to ~16 MB at the size cap) plus
    /// CGImage construction run on a background queue, the
    /// result lands on main. DisplayView.saveScreenshot uses
    /// this and renders its CIFilter on a background queue.
    func makeImageAsync(_ completion: @escaping (CGImage?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = self?.makeImage()
            DispatchQueue.main.async { completion(image) }
        }
    }

    /// CGImage only on demand (screenshot), never per frame.
    /// Thread-safe (pixel copy under lock); callers on main
    /// should prefer makeImageAsync.
    func makeImage() -> CGImage? {
        lock.lock()
        let w = width, h = height
        // Guard before touching the buffer: before connect pixels
        // is empty and baseAddress is nil (simulation/static find).
        guard w > 0, h > 0, pixels.count >= w * h * 4 else {
            lock.unlock()
            return nil
        }
        let data = Data(pixels)
        lock.unlock()
        guard w > 0, h > 0,
              let provider = CGDataProvider(data: data as CFData)
        else { return nil }
        return CGImage(
            width: w, height: h,
            bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue:
                CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: - Socket helpers

    /// Input path: snapshot the current socket under fdLock.
    private func send(_ bytes: inout [UInt8]) {
        fdLock.lock()
        let socketFD = fd
        let gen = generation
        fdLock.unlock()
        guard socketFD >= 0 else { return }
        var copy = bytes
        sendQueue.async { [weak self] in
            guard let self else { return }
            // The queue can lag past a disconnect/reconnect:
            // the old fd number may already belong to the
            // new session, and a stale key-down replayed
            // into it sticks a modifier. Drop unless this
            // exact session still owns the socket. (Check
            // then write: holding fdLock across a blocking
            // write would freeze disconnect/watchdog.)
            self.fdLock.lock()
            let stillCurrent = self.generation == gen
                && self.fd == socketFD
            self.fdLock.unlock()
            if stillCurrent { self.send(&copy, to: socketFD) }
        }
    }

    private func send(_ bytes: inout [UInt8], to socketFD: Int32) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { buf in
            writeAll(socketFD, buf.baseAddress!, buf.count)
        }
    }

    private func writeAll(_ socketFD: Int32,
                          _ base: UnsafePointer<UInt8>,
                          _ count: Int) {
        sendLock.lock()
        defer { sendLock.unlock() }
        var sent = 0
        while sent < count {
            let n = write(socketFD, base + sent, count - sent)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return }
            sent += n
        }
    }

    // Buffered receive: protocol headers are 1-12 bytes and a
    // frame can carry hundreds of rects; one read() syscall +
    // one [UInt8] allocation per header was 10-50x the needed
    // protocol overhead on text/terminal frames. Small reads
    // are served from a 64 KB buffer refilled with one read;
    // large payloads drain the buffer first, then read direct
    // into the caller's scratch (no extra copy). Recursive
    // lock: discardExact -> recvInto nesting, and a reconnect
    // thread can never interleave buffer state with the old
    // thread's final reads.
    private let recvLock = NSRecursiveLock()
    private var inBuf = [UInt8](repeating: 0, count: 65_536)
    private var inPos = 0
    private var inLen = 0
    /// Reused protocol-header buffer (message-loop thread
    /// only): recvExact allocated a fresh [UInt8] for every
    /// 1/3/4/12-byte header — hundreds of allocations per
    /// text frame. Callers read the fields out of smallBuf
    /// before the next recvSmall overwrites them.
    private var smallBuf = [UInt8](repeating: 0, count: 64)

    private func recvSmall(_ socketFD: Int32, generation gen: Int,
                           _ count: Int) -> Bool {
        guard count > 0, count <= smallBuf.count else { return false }
        recvLock.lock()
        defer { recvLock.unlock() }
        // Shared recv state, per-session caller: a thread
        // from a dead session (it was in pacer-sleep/blit
        // when disconnect shutdown its socket, so nothing
        // woke it) must not consume the new session's
        // buffered bytes or refill from a reused fd number.
        // Checked INSIDE recvLock, where buffer state lives.
        guard isCurrent(gen) else { return false }
        while inLen - inPos < count {
            guard refillRecvBuffer(socketFD, generation: gen) else { return false }
        }
        smallBuf.withUnsafeMutableBufferPointer { dst in
            inBuf.withUnsafeBufferPointer { src in
                memcpy(dst.baseAddress!, src.baseAddress! + inPos,
                       count)
            }
        }
        inPos += count
        if inPos == inLen { inPos = 0; inLen = 0 }
        return true
    }

    private func resetRecvBuffer() {
        recvLock.lock()
        inPos = 0
        inLen = 0
        recvLock.unlock()
    }

    /// Caller holds recvLock. One read into the free tail;
    /// false on dead socket.
    private func refillRecvBuffer(_ socketFD: Int32,
                                  generation gen: Int) -> Bool {
        if inPos > 0 {
            let left = inLen - inPos
            if left > 0 {
                inBuf.withUnsafeMutableBufferPointer { buf in
                    memmove(buf.baseAddress!,
                            buf.baseAddress! + inPos, left)
                }
            }
            inLen = left
            inPos = 0
        }
        guard inLen < inBuf.count else { return true }
        // Capacity must be read before the borrow. inBuf.count
        // inside the closure is a second access while the buffer
        // is exclusively held: Swift traps "Fatal access conflict"
        // in handshake, after qemu_init has already returned 0.
        let space = inBuf.count - inLen
        while true {
            let n = inBuf.withUnsafeMutableBufferPointer { buf in
                read(socketFD, buf.baseAddress! + inLen, space)
            }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            inLen += n
            return true
        }
    }

    private func recvInto(_ socketFD: Int32, generation gen: Int,
                          _ buffer: inout [UInt8],
                          count: Int) -> Bool {
        guard count >= 0, buffer.count >= count else { return false }
        recvLock.lock()
        defer { recvLock.unlock() }
        guard isCurrent(gen) else { return false }
        var got = 0
        // Drain buffered bytes first: they precede anything
        // still in the socket.
        let buffered = min(count, inLen - inPos)
        if buffered > 0 {
            buffer.withUnsafeMutableBufferPointer { dst in
                inBuf.withUnsafeBufferPointer { src in
                    memcpy(dst.baseAddress!,
                           src.baseAddress! + inPos, buffered)
                }
            }
            inPos += buffered
            got += buffered
            if inPos == inLen { inPos = 0; inLen = 0 }
        }
        while got < count {
            let n = buffer.withUnsafeMutableBufferPointer {
                read(socketFD, $0.baseAddress! + got, count - got)
            }
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return false }
            got += n
        }
        return true
    }

    /// Consume and drop `count` bytes in fixed chunks: protocol
    /// stays in sync, allocation stays O(1) whatever the guest
    /// claimed. Returns false on a dead socket.
    private func discardExact(_ socketFD: Int32, generation gen: Int,
                              _ count: Int) -> Bool {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var left = count
        while left > 0 {
            let n = min(left, chunk.count)
            guard recvInto(socketFD, generation: gen, &chunk, count: n) else { return false }
            left -= n
        }
        return true
    }

    private func recvExact(_ socketFD: Int32, generation gen: Int,
                           _ count: Int) -> [UInt8]? {
        guard count >= 0, count <= 67_108_864 else { return nil }
        if count > 8192 {
            var out = [UInt8](repeating: 0, count: count)
            return recvInto(socketFD, generation: gen, &out, count: count) ? out : nil
        }
        recvLock.lock()
        defer { recvLock.unlock() }
        guard isCurrent(gen) else { return nil }
        while inLen - inPos < count {
            guard refillRecvBuffer(socketFD, generation: gen) else { return nil }
        }
        let out = Array(inBuf[inPos..<(inPos + count)])
        inPos += count
        if inPos == inLen { inPos = 0; inLen = 0 }
        return out
    }
}
