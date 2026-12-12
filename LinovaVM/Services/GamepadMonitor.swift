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
    /// Right stick as a mouse: normalized velocity (-1...1 per
    /// axis, magnitude <= 1). Radial dead zone is rescaled away
    /// (just past the zone = slow creep, not a jump), then a
    /// 1.6-power curve: fine aim near center, full speed at the
    /// rim. Y is flipped to screen coordinates (stick up =
    /// cursor up). Pure, mirror-tested.
    static func mouseVelocity(x: Float, y: Float,
                              deadZone: Float)
        -> (x: Float, y: Float) {
        let m = (x * x + y * y).squareRoot()
        guard m > deadZone, m > 0 else { return (0, 0) }
        let scaled = min((m - deadZone)
                         / max(1 - deadZone, 0.01), 1)
        let curved = powf(scaled, 1.6)
        return (x / m * curved, -y / m * curved)
    }
}

/// Remappable physical-pad buttons (Delta "press a button"
/// pattern, here a picker): button id -> guest keysym,
/// stored as JSON in UserDefaults; only differences from the
/// defaults are kept. The mapping is read at press time and
/// the pressed keysym is remembered per pad+button, so a
/// remap made in Settings while a button is held still
/// releases exactly what was pressed — no stranded key, no
/// reconnect needed. R3 is excluded on purpose: it is the
/// mouse click / Super_L mode switch, not a plain key.
/// Pure sanitize/conflicts are mirror-tested.
enum PadButtonRemap {
    struct Entry: Identifiable {
        var id: String
        var label: String
        var defaultKeysym: UInt32
    }
    static let storageKey = "padButtonRemap"
    static let entries: [Entry] = [
        Entry(id: "a", label: "A / ✕", defaultKeysym: 0x20),
        Entry(id: "b", label: "B / ○", defaultKeysym: 0xff1b),
        Entry(id: "x", label: "X / □", defaultKeysym: 0x78),
        Entry(id: "y", label: "Y / △", defaultKeysym: 0x79),
        Entry(id: "lb", label: "LB / L1", defaultKeysym: 0x71),
        Entry(id: "rb", label: "RB / R1", defaultKeysym: 0x65),
        Entry(id: "lt", label: "LT / L2", defaultKeysym: 0xffe1),
        Entry(id: "rt", label: "RT / R2", defaultKeysym: 0xffe3),
        Entry(id: "l3", label: "L3 (клик левого стика)",
              defaultKeysym: 0xffe9),
        Entry(id: "dpadUp", label: "Крестовина ↑",
              defaultKeysym: 0xff52),
        Entry(id: "dpadDown", label: "Крестовина ↓",
              defaultKeysym: 0xff54),
        Entry(id: "dpadLeft", label: "Крестовина ←",
              defaultKeysym: 0xff51),
        Entry(id: "dpadRight", label: "Крестовина →",
              defaultKeysym: 0xff53),
        Entry(id: "menu", label: "Menu / Start",
              defaultKeysym: 0xff0d),
        Entry(id: "options", label: "Options / Select",
              defaultKeysym: 0xff09),
    ]
    /// Same white list as the skin editor picker (printable
    /// ASCII, arrows/nav, service, F1-F12, modifiers): a
    /// hostile or stale stored value can never turn a button
    /// into a dead or exotic keysym.
    static func isAllowed(_ keysym: UInt32) -> Bool {
        if (0x20...0x7e).contains(keysym) { return true }
        if (0xffbe...0xffc9).contains(keysym) { return true }
        return [0xff08, 0xff09, 0xff0d, 0xff1b, 0xff50,
                0xff51, 0xff52, 0xff53, 0xff54, 0xff55,
                0xff56, 0xff57, 0xffe1, 0xffe3, 0xffe9,
                0xffeb, 0xffff].contains(keysym)
    }
    static func sanitize(_ raw: [String: UInt32])
        -> [String: UInt32] {
        var out: [String: UInt32] = [:]
        for entry in entries {
            guard let keysym = raw[entry.id],
                  isAllowed(keysym),
                  keysym != entry.defaultKeysym else { continue }
            out[entry.id] = keysym
        }
        return out
    }
    static func load() -> [String: UInt32] {
        guard let data = UserDefaults.standard
                .data(forKey: storageKey),
              let raw = try? JSONDecoder()
                .decode([String: UInt32].self, from: data)
        else { return [:] }
        return sanitize(raw)
    }
    static func keysym(for id: String,
                       in map: [String: UInt32]? = nil)
        -> UInt32 {
        let fallback = entries.first { $0.id == id }?
            .defaultKeysym ?? 0x20
        return (map ?? load())[id] ?? fallback
    }
    /// nil keysym (or the default) clears the override.
    static func set(_ id: String, keysym: UInt32?) {
        var map = load()
        if let keysym { map[id] = keysym } else { map[id] = nil }
        save(sanitize(map))
    }
    static func resetAll() { save([:]) }
    private static func save(_ map: [String: UInt32]) {
        if map.isEmpty {
            UserDefaults.standard.removeObject(forKey: storageKey)
        } else if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
    /// Keysyms bound to 2+ buttons (legal — refcounting
    /// handles it — but the user should see it, Delta warns).
    static func conflicts(in map: [String: UInt32])
        -> Set<UInt32> {
        var seen: Set<UInt32> = []
        var dup: Set<UInt32> = []
        for entry in entries {
            let keysym = keysym(for: entry.id, in: map)
            if !seen.insert(keysym).inserted {
                dup.insert(keysym)
            }
        }
        return dup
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
    /// Right stick drives the guest mouse (R3 = left click)
    /// instead of arrow keys; dpad keeps the arrows either way.
    static let rightStickMouseKey = "padRightStickMouse"
    static let mouseSpeedKey = "padMouseSpeed"
    static let defaultMouseSpeed: Float = 900

    private var onKey: ((UInt32, Bool) -> Void)?
    /// Guest-pixel delta per mouse tick (60 Hz while deflected).
    private var onMouseMove: ((Float, Float) -> Void)?
    /// Mouse button (RFB mask bit) down/up from R3.
    private var onMouseButton: ((UInt8, Bool) -> Void)?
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
        private var mouseMode = true
        private var mouseSpeed: Float =
            GamepadMonitor.defaultMouseSpeed
        /// Live right-stick mouse velocities per pad key.
        private var mouseVectors: [String: (x: Float, y: Float)]
            = [:]
        func setDeadZone(_ value: Float) {
            lock.lock()
            deadZone = min(max(value, 0), 0.4)
            lock.unlock()
        }
        func setMouseConfig(mode: Bool, speed: Float) {
            lock.lock()
            mouseMode = mode
            mouseSpeed = min(max(speed, 300), 1800)
            if !mode { mouseVectors.removeAll() }
            lock.unlock()
        }
        func isMouseMode() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return mouseMode
        }
        /// Store one right-stick sample as mouse velocity;
        /// true when any pad is deflected (loop should run).
        func setMouseVector(_ key: String, x: Float,
                            y: Float) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let v = StickMath.mouseVelocity(
                x: x, y: y, deadZone: deadZone)
            if v.x == 0 && v.y == 0 {
                mouseVectors[key] = nil
            } else {
                mouseVectors[key] = v
            }
            return !mouseVectors.isEmpty
        }
        /// Summed guest-pixel delta for one tick; nil when
        /// every stick is centered (loop stops, zero idle cost).
        func mouseDelta(dt: Float) -> (x: Float, y: Float)? {
            lock.lock()
            defer { lock.unlock() }
            guard !mouseVectors.isEmpty else { return nil }
            var dx: Float = 0, dy: Float = 0
            for v in mouseVectors.values {
                dx += v.x; dy += v.y
            }
            // Two pads at full tilt must not double the speed.
            let m = (dx * dx + dy * dy).squareRoot()
            if m > 1 { dx /= m; dy /= m }
            return (dx * mouseSpeed * dt,
                    dy * mouseSpeed * dt)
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
            mouseVectors = mouseVectors.filter {
                !$0.key.hasPrefix(prefix)
            }
            lock.unlock()
        }
    }
    private nonisolated let stickCache = StickCache()
    private var observers: [NSObjectProtocol] = []
    private var started = false
    private var mouseMode = true
    private var mouseLoop: Task<Void, Never>?
    /// R3 held per pad, with the mode it pressed in: a mode
    /// flip mid-hold must release what was actually pressed
    /// (mouse button vs Super_L), never strand either.
    private var r3Held: [ObjectIdentifier: Bool] = [:]
    private var mouseButtonPads: Set<ObjectIdentifier> = []
    /// Keysym actually pressed per "padID-btn-id": the
    /// remap is read at press time, the release replays
    /// this value even if Settings changed it mid-hold.
    private var pressedKeysym: [String: UInt32] = [:]

    func start(onKey: @escaping (UInt32, Bool) -> Void,
               onMouseMove: @escaping (Float, Float) -> Void,
               onMouseButton: @escaping (UInt8, Bool) -> Void,
               noteInput: @escaping () -> Void) {
        self.onKey = onKey
        self.onMouseMove = onMouseMove
        self.onMouseButton = onMouseButton
        self.noteInput = noteInput
        guard !started else { return }
        started = true
        refreshPadSettings()
        let center = NotificationCenter.default
        // Settings slider writes UserDefaults; pick it up live,
        // no reconnect needed for a worn stick.
        observers.append(center.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.refreshPadSettings()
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

    private func refreshPadSettings() {
        let defaults = UserDefaults.standard
        let stored = defaults
            .object(forKey: Self.deadZoneKey) as? Double
        stickCache.setDeadZone(
            stored.map(Float.init) ?? Self.defaultDeadZone)
        let mode = defaults
            .object(forKey: Self.rightStickMouseKey) as? Bool
            ?? true
        let speed = defaults
            .object(forKey: Self.mouseSpeedKey) as? Double
        stickCache.setMouseConfig(
            mode: mode,
            speed: speed.map(Float.init)
                ?? Self.defaultMouseSpeed)
        guard mode != mouseMode else { return }
        mouseMode = mode
        // Mode flip with the stick deflected / R3 held: release
        // the old mode's input so nothing strands in the guest.
        for id in padOrder {
            applyStick(id, key: "\(id)-right", want: [])
            if let wasMouse = r3Held[id] {
                r3Held[id] = nil
                if wasMouse { setMouseButton(id, down: false) }
                else { release(id, 0xffeb) }
            }
        }
    }

    /// 60 Hz integration while any right stick is deflected;
    /// the task ends itself on the first centered tick, so a
    /// resting pad costs nothing. Deltas go through the same
    /// lock-free VNC queue as touch (moves coalesce there).
    private func startMouseLoopIfNeeded() {
        guard mouseLoop == nil else { return }
        mouseLoop = Task { @MainActor [weak self] in
            while let self,
                  let d = self.stickCache
                      .mouseDelta(dt: 1.0 / 60.0) {
                self.onMouseMove?(d.x, d.y)
                self.noteInput?()
                try? await Task.sleep(
                    nanoseconds: 16_666_667)
                if Task.isCancelled { break }
            }
            self?.mouseLoop = nil
        }
    }

    private func setMouseButton(_ id: ObjectIdentifier,
                                down: Bool) {
        if down {
            guard mouseButtonPads.insert(id).inserted
            else { return }
            if mouseButtonPads.count == 1 {
                onMouseButton?(1, true)
            }
            noteInput?()
        } else {
            guard mouseButtonPads.remove(id) != nil
            else { return }
            if mouseButtonPads.isEmpty {
                onMouseButton?(1, false)
            }
        }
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
        bind(id, pad.buttonA, "a")
        bind(id, pad.buttonB, "b")
        bind(id, pad.buttonX, "x")
        bind(id, pad.buttonY, "y")
        bind(id, pad.leftShoulder, "lb")
        bind(id, pad.rightShoulder, "rb")
        bindTrigger(id, pad.leftTrigger, side: "lt")
        bindTrigger(id, pad.rightTrigger, side: "rt")
        if let click = pad.leftThumbstickButton {
            bind(id, click, "l3")
        }
        if let click = pad.rightThumbstickButton {
            bindR3(id, click)
        }
        bind(id, pad.dpad.up, "dpadUp")
        bind(id, pad.dpad.down, "dpadDown")
        bind(id, pad.dpad.left, "dpadLeft")
        bind(id, pad.dpad.right, "dpadRight")
        bind(id, pad.buttonMenu, "menu")
        if let options = pad.buttonOptions {
            bind(id, options, "options")
        }
        bindStick(id, pad.leftThumbstick, side: "left",
                  up: 0x77, down: 0x73,
                  left: 0x61, right: 0x64) // WASD
        bindRightStick(id, pad.rightThumbstick)
    }

    /// R3: left mouse click in mouse mode (hold = drag),
    /// Super_L in arrows mode. The mode is read at press time
    /// and remembered, so the release always matches.
    private func bindR3(_ id: ObjectIdentifier,
                        _ button: GCControllerButtonInput) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.padNames[id] != nil
                    else { return }
                    if pressed {
                        guard self.r3Held[id] == nil else { return }
                        self.r3Held[id] = self.mouseMode
                        if self.mouseMode {
                            self.setMouseButton(id, down: true)
                        } else {
                            self.press(id, 0xffeb)  // Super_L
                        }
                    } else if let wasMouse = self.r3Held[id] {
                        self.r3Held[id] = nil
                        if wasMouse {
                            self.setMouseButton(id, down: false)
                        } else {
                            self.release(id, 0xffeb)
                        }
                    }
                }
            }
        }
    }

    /// Right stick: mouse velocity in mouse mode, arrow keys
    /// otherwise. Mode is read handler-side from the cache;
    /// a flip clears the other mode's state in
    /// refreshPadSettings, so no sample can strand input.
    private func bindRightStick(
        _ id: ObjectIdentifier,
        _ stick: GCControllerDirectionPad) {
        let key = "\(id)-right"
        stick.valueChangedHandler = { [weak self] _, x, y in
            guard let self else { return }
            if self.stickCache.isMouseMode() {
                guard self.stickCache.setMouseVector(
                    key, x: x, y: y) else { return }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.startMouseLoopIfNeeded()
                    }
                }
            } else {
                guard let want = self.stickCache.quantize(
                    key, x: x, y: y, up: 0xff52, down: 0xff54,
                    left: 0xff51, right: 0xff53)
                else { return }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.applyStick(id, key: key, want: want)
                    }
                }
            }
        }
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
                      _ buttonID: String) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    if pressed {
                        self?.pressButton(id, buttonID)
                    } else {
                        self?.releaseButton(id, buttonID)
                    }
                }
            }
        }
    }

    private func pressButton(_ id: ObjectIdentifier,
                             _ buttonID: String) {
        let key = "\(id)-btn-\(buttonID)"
        guard pressedKeysym[key] == nil else { return }
        let keysym = PadButtonRemap.keysym(for: buttonID)
        pressedKeysym[key] = keysym
        press(id, keysym)
    }

    private func releaseButton(_ id: ObjectIdentifier,
                               _ buttonID: String) {
        let key = "\(id)-btn-\(buttonID)"
        guard let keysym = pressedKeysym.removeValue(
            forKey: key) else { return }
        release(id, keysym)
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
                             side: String) {
        let key = "\(id)-\(side)"
        button.valueChangedHandler = { [weak self] _, value, _ in
            guard let self,
                  let pressed = self.stickCache
                      .triggerChanged(key, value: value)
            else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    if pressed {
                        self?.pressButton(id, side)
                    } else {
                        self?.releaseButton(id, side)
                    }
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
        // R3 in mouse mode is not a keysym: release the guest
        // mouse button too, or the desktop drags forever.
        if r3Held[id] == true { setMouseButton(id, down: false) }
        r3Held[id] = nil
        let prefix = "\(id)-"
        pressedKeysym = pressedKeysym.filter {
            !$0.key.hasPrefix(prefix)
        }
        stickKeys = stickKeys.filter { !$0.key.hasPrefix(prefix) }
        stickCache.forget(prefix: prefix)
    }
}
