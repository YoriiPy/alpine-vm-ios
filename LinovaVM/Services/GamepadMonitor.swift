import Foundation
import GameController

/// Physical gamepad (Bluetooth/USB) for the guest. Connect and
/// disconnect are published so the UI can celebrate with the
/// neon ring; input goes to the guest as X11 keysyms over the
/// same VNC queue as the touch pad. Held keysyms are
/// reference-counted per controller (dpad and right stick
/// share arrows; two pads can hold the same key) and released
/// on that controller's disconnect — a stuck key in real
/// Linux is pain.
///
/// Ordering: GameController handlers fire off-main at up to
/// hundreds of samples/s. Every event hops through
/// DispatchQueue.main (serial, FIFO) instead of a fresh
/// Task { @MainActor } per sample: unstructured tasks have no
/// enqueue-order guarantee, so a fast press+release could
/// land in the guest as release+press = stuck key. Stick
/// samples are quantized to a key set in the handler and only
/// enqueued when the set changes, so a held-at-edge stick
/// costs one lock + compare per sample, not a main-actor hop.
@MainActor
final class GamepadMonitor: ObservableObject {
    @Published private(set) var connectedName: String?
    /// Bumped on every connect; the view animates on change.
    @Published private(set) var connectEvent = 0
    @Published private(set) var disconnectEvent = 0

    private var onKey: ((UInt32, Bool) -> Void)?
    private var noteInput: (() -> Void)?
    /// Connected pads in attach order; connectedName is the
    /// first one's name. A second pad is fully live (its own
    /// held-key counts), not a name-stealing replacement.
    private var padOrder: [ObjectIdentifier] = []
    private var padNames: [ObjectIdentifier: String] = [:]
    /// Held counts keyed by controller, then keysym; the guest
    /// sees a press on the global 0->1 and a release on 1->0.
    private var heldByPad: [ObjectIdentifier: [UInt32: Int]] = [:]
    private var globalHeld: [UInt32: Int] = [:]
    /// Stick key sets per "padID-left"/"padID-right" (main side).
    private var stickKeys: [String: Set<UInt32>] = [:]
    /// Handler-side last quantized stick set, same keys.
    /// Lock-box: handlers run off-main, so this state cannot
    /// live on the main actor.
    private final class StickCache {
        private let lock = NSLock()
        private var sets: [String: Set<UInt32>] = [:]
        /// True (and records) when the set changed.
        func recordIfChanged(_ key: String,
                             _ want: Set<UInt32>) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard sets[key] != want else { return false }
            sets[key] = want
            return true
        }
        func forget(prefix: String) {
            lock.lock()
            sets = sets.filter { !$0.key.hasPrefix(prefix) }
            lock.unlock()
        }
    }
    private nonisolated let stickCache = StickCache()
    private var observers: [NSObjectProtocol] = []
    private var started = false

    func start(onKey: @escaping (UInt32, Bool) -> Void,
               noteInput: @escaping () -> Void) {
        self.onKey = onKey
        self.noteInput = noteInput
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .GCControllerDidConnect, object: nil,
            queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController
            else { return }
            // Already on main (queue: .main); async keeps FIFO
            // with input events enqueued just before connect.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.attach(controller) }
            }
        })
        observers.append(center.addObserver(
            forName: .GCControllerDidDisconnect, object: nil,
            queue: .main) { [weak self] note in
            let controller = note.object as? GCController
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.detach(controller) }
            }
        })
        for controller in GCController.controllers() {
            attach(controller)
        }
        if padOrder.isEmpty {
            GCController.startWirelessControllerDiscovery()
        }
    }

    private func attach(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard padNames[id] == nil else { return }
        padOrder.append(id)
        padNames[id] = controller.vendorName ?? "Джойстик"
        connectedName = padOrder.first.flatMap { padNames[$0] }
        connectEvent += 1
        // Wireless discovery is a standing Bluetooth scan;
        // with a pad connected it only drains battery. It
        // restarts when the last pad disconnects, so the
        // reconnect flow is unchanged. (A second *wireless*
        // pad pairs via iOS Settings, which connects it
        // without our discovery.)
        GCController.stopWirelessControllerDiscovery()
        // Neon cyan lightbar where the pad has one (DualSense).
        controller.light?.color = GCColor(red: 0, green: 0.9, blue: 1)
        guard let pad = controller.extendedGamepad else { return }
        bind(id, pad.buttonA, 0x20)        // Space
        bind(id, pad.buttonB, 0xff1b)      // Escape
        bind(id, pad.buttonX, 0x78)        // x
        bind(id, pad.buttonY, 0x79)        // y
        bind(id, pad.leftShoulder, 0x71)   // q
        bind(id, pad.rightShoulder, 0x65)  // e
        bind(id, pad.leftTrigger, 0xffe1)  // Shift_L
        bind(id, pad.rightTrigger, 0xffe3) // Control_L
        bind(id, pad.dpad.up, 0xff52)
        bind(id, pad.dpad.down, 0xff54)
        bind(id, pad.dpad.left, 0xff51)
        bind(id, pad.dpad.right, 0xff53)
        bind(id, pad.buttonMenu, 0xff0d)   // Return
        if let options = pad.buttonOptions { bind(id, options, 0xff09) }
        bindStick(id, pad.leftThumbstick, side: "left",
                  up: 0x77, down: 0x73,
                  left: 0x61, right: 0x64) // WASD
        bindStick(id, pad.rightThumbstick, side: "right",
                  up: 0xff52, down: 0xff54,
                  left: 0xff51, right: 0xff53)
    }

    private func detach(_ controller: GCController?) {
        // Release only this pad's keys: the other pad may be
        // holding the same keysym, and its press must survive.
        // Unknown controller (notification without object):
        // release everything — a stuck key is worse.
        if let controller {
            let id = ObjectIdentifier(controller)
            guard padNames[id] != nil else { return }
            releaseAll(pad: id)
            padOrder.removeAll { $0 == id }
            padNames[id] = nil
        } else {
            for id in padOrder { releaseAll(pad: id) }
            padOrder.removeAll()
            padNames.removeAll()
        }
        connectedName = padOrder.first.flatMap { padNames[$0] }
        disconnectEvent += 1
        if padOrder.isEmpty {
            GCController.startWirelessControllerDiscovery()
        }
    }

    private func bind(_ id: ObjectIdentifier,
                      _ button: GCControllerButtonInput,
                      _ keysym: UInt32) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    if pressed { self?.press(id, keysym) }
                    else { self?.release(id, keysym) }
                }
            }
        }
    }

    private func bindStick(_ id: ObjectIdentifier,
                           _ stick: GCControllerDirectionPad,
                           side: String,
                           up: UInt32, down: UInt32,
                           left: UInt32, right: UInt32) {
        let key = "\(id)-\(side)"
        stick.valueChangedHandler = { [weak self] _, x, y in
            guard let self else { return }
            var want: Set<UInt32> = []
            if y > 0.5 { want.insert(up) }
            if y < -0.5 { want.insert(down) }
            if x < -0.5 { want.insert(left) }
            if x > 0.5 { want.insert(right) }
            // Quantize before the hop: Bluetooth sticks report
            // tens-hundreds of samples/s and a held stick
            // usually changes nothing. Only a changed set is
            // enqueued, in handler order (FIFO preserved).
            guard self.stickCache.recordIfChanged(key, want)
            else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.applyStick(id, key: key, want: want)
                }
            }
        }
    }

    private func applyStick(_ id: ObjectIdentifier, key: String,
                            want: Set<UInt32>) {
        // Pad disconnected between enqueue and execution: its
        // keys were already released; do not re-press them.
        guard padNames[id] != nil else { return }
        let had = stickKeys[key] ?? []
        for keysym in want.subtracting(had) { press(id, keysym) }
        for keysym in had.subtracting(want) { release(id, keysym) }
        stickKeys[key] = want
    }

    private func press(_ id: ObjectIdentifier, _ keysym: UInt32) {
        // A button handler can fire after its pad's disconnect
        // was already enqueued (applyStick guards this; the
        // button path did not): pressing then would strand the
        // key, since detach already ran and will not run again.
        guard padNames[id] != nil else { return }
        var mine = heldByPad[id] ?? [:]
        mine[keysym] = (mine[keysym] ?? 0) + 1
        heldByPad[id] = mine
        let total = (globalHeld[keysym] ?? 0) + 1
        globalHeld[keysym] = total
        if total == 1 { onKey?(keysym, true) }
        noteInput?()
    }

    private func release(_ id: ObjectIdentifier, _ keysym: UInt32) {
        guard var mine = heldByPad[id],
              let count = mine[keysym], count > 0 else { return }
        if count == 1 { mine[keysym] = nil }
        else { mine[keysym] = count - 1 }
        heldByPad[id] = mine
        let total = (globalHeld[keysym] ?? 1) - 1
        if total <= 0 {
            globalHeld[keysym] = nil
            onKey?(keysym, false)
        } else {
            globalHeld[keysym] = total
        }
    }

    private func releaseAll(pad id: ObjectIdentifier) {
        for (keysym, count) in heldByPad[id] ?? [:] {
            let total = (globalHeld[keysym] ?? count) - count
            if total <= 0 {
                globalHeld[keysym] = nil
                onKey?(keysym, false)
            } else {
                globalHeld[keysym] = total
            }
        }
        heldByPad[id] = nil
        let prefix = "\(id)-"
        stickKeys = stickKeys.filter { !$0.key.hasPrefix(prefix) }
        stickCache.forget(prefix: prefix)
    }
}
