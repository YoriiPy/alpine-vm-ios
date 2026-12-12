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
/// Pure stick math (mirror-tested): scaled radial dead zone,
/// not per-axis — an axial zone is square, so a gentle diagonal
/// (0.15, 0.15) at dz 0.2 reads as nothing and cardinals snap.
/// Direction sectors carry hysteresis (add above sin 22.5°,
/// drop below ~15°) so a diagonal does not chatter W / W+A.
enum StickMath {
    static func keys(x: Float, y: Float, deadZone: Float,
                     previous: Set<UInt32>,
                     up: UInt32, down: UInt32,
                     left: UInt32, right: UInt32) -> Set<UInt32> {
        let m = (x * x + y * y).squareRoot()
        guard m >= deadZone, m > 0 else { return [] }
        let ux = x / m, uy = y / m
        var out: Set<UInt32> = []
        for (key, c) in [(right, ux), (left, -ux),
                         (up, uy), (down, -uy)] {
            let threshold: Float = previous.contains(key)
                ? 0.26 : 0.38
            if c > threshold { out.insert(key) }
        }
        return out
    }
    /// Analog trigger as a key: press above 0.3, release below
    /// 0.2 — the gap stops chatter at a half-held trigger.
    static func triggerPressed(value: Float,
                               was: Bool) -> Bool {
        was ? value >= 0.2 : value > 0.3
    }
}

@MainActor
final class GamepadMonitor: ObservableObject {
    @Published private(set) var connectedName: String?
    /// Bumped on every connect; the view animates on change.
    @Published private(set) var connectEvent = 0
    @Published private(set) var disconnectEvent = 0
    /// True when a pad with an extended profile is live; the
    /// touch skin auto-hides for it (Dolphin pattern).
    @Published private(set) var hasUsablePad = false
    /// Pad without an extended profile (single Joy-Con):
    /// named honestly instead of silently doing nothing.
    @Published private(set) var unsupportedName: String?
    /// "🔋 80%" of the first pad, refreshed on attach and when
    /// Quick Menu opens (GCDeviceBattery has no handler, KVO
    /// only — polling on menu open is the cheap honest read).
    @Published private(set) var batteryText: String?
    static let deadZoneKey = "padDeadZone"
    static let defaultDeadZone: Float = 0.18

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
        private var triggers: [String: Bool] = [:]
        private var deadZone: Float =
            GamepadMonitor.defaultDeadZone
        func setDeadZone(_ value: Float) {
            lock.lock()
            deadZone = min(max(value, 0), 0.4)
            lock.unlock()
        }
        /// Quantize one stick sample under the lock (hysteresis
        /// needs the previous set); returns the new set only
        /// when it changed, nil for a no-op sample.
        func quantize(_ key: String, x: Float, y: Float,
                      up: UInt32, down: UInt32,
                      left: UInt32, right: UInt32)
            -> Set<UInt32>? {
            lock.lock()
            defer { lock.unlock() }
            let want = StickMath.keys(
                x: x, y: y, deadZone: deadZone,
                previous: sets[key] ?? [],
                up: up, down: down, left: left, right: right)
            guard sets[key] != want else { return nil }
            sets[key] = want
            return want
        }
        /// Trigger hysteresis state; true return = changed.
        func triggerChanged(_ key: String,
                            value: Float) -> Bool? {
            lock.lock()
            defer { lock.unlock() }
            let was = triggers[key] ?? false
            let now = StickMath.triggerPressed(value: value,
                                               was: was)
            guard now != was else { return nil }
            triggers[key] = now
            return now
        }
        func forget(prefix: String) {
            lock.lock()
            sets = sets.filter { !$0.key.hasPrefix(prefix) }
            triggers = triggers.filter {
                !$0.key.hasPrefix(prefix)
            }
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
        refreshDeadZone()
        let center = NotificationCenter.default
        // Settings slider writes UserDefaults; pick it up live,
        // no reconnect needed for a worn stick.
        observers.append(center.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.refreshDeadZone()
                }
            }
        })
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

    private func refreshDeadZone() {
        let stored = UserDefaults.standard
            .object(forKey: Self.deadZoneKey) as? Double
        stickCache.setDeadZone(
            stored.map(Float.init) ?? Self.defaultDeadZone)
    }

    /// Re-read the first pad's battery (Quick Menu opening).
    func refreshBattery() {
        batteryText = Self.batteryText(
            of: GCController.controllers().first)
    }

    private static func batteryText(
        of controller: GCController?) -> String? {
        guard let battery = controller?.battery,
              battery.batteryState != .unknown else { return nil }
        let pct = Int((battery.batteryLevel * 100).rounded())
        return battery.batteryState == .charging
            || battery.batteryState == .full
            ? "🔋 \(pct)% ⚡" : "🔋 \(pct)%"
    }

    private var usablePads: Set<ObjectIdentifier> = []

    private func refreshPublished() {
        connectedName = padOrder.first.flatMap { padNames[$0] }
        hasUsablePad = !usablePads.isEmpty
        unsupportedName = padOrder
            .first { !usablePads.contains($0) }
            .flatMap { padNames[$0] }
    }

    private func attach(_ controller: GCController) {
        let id = ObjectIdentifier(controller)
        guard padNames[id] == nil else { return }
        padOrder.append(id)
        padNames[id] = controller.vendorName ?? "Джойстик"
        if controller.extendedGamepad != nil {
            usablePads.insert(id)
        }
        refreshPublished()
        batteryText = Self.batteryText(
            of: GCController.controllers().first ?? controller)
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
        bindTrigger(id, pad.leftTrigger, side: "lt",
                    0xffe1)  // Shift_L
        bindTrigger(id, pad.rightTrigger, side: "rt",
                    0xffe3) // Control_L
        if let click = pad.leftThumbstickButton {
            bind(id, click, 0xffe9)  // Alt_L
        }
        if let click = pad.rightThumbstickButton {
            bind(id, click, 0xffeb)  // Super_L
        }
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
            usablePads.remove(id)
        } else {
            for id in padOrder { releaseAll(pad: id) }
            padOrder.removeAll()
            padNames.removeAll()
            usablePads.removeAll()
        }
        refreshPublished()
        if padOrder.isEmpty { batteryText = nil }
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
            // Quantize before the hop: Bluetooth sticks report
            // tens-hundreds of samples/s and a held stick
            // usually changes nothing. Only a changed set is
            // enqueued, in handler order (FIFO preserved).
            guard let want = self.stickCache.quantize(
                key, x: x, y: y, up: up, down: down,
                left: left, right: right) else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.applyStick(id, key: key, want: want)
                }
            }
        }
    }

    private func bindTrigger(_ id: ObjectIdentifier,
                             _ button: GCControllerButtonInput,
                             side: String,
                             _ keysym: UInt32) {
        let key = "\(id)-\(side)"
        button.valueChangedHandler = { [weak self] _, value, _ in
            guard let self,
                  let pressed = self.stickCache
                      .triggerChanged(key, value: value)
            else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    if pressed { self?.press(id, keysym) }
                    else { self?.release(id, keysym) }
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
