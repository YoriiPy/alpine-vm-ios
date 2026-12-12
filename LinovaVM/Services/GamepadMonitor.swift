import Foundation
import GameController

/// Physical gamepad (Bluetooth/USB) for the guest. Connect and
/// disconnect are published so the UI can celebrate with the
/// neon ring; input goes to the guest as X11 keysyms over the
/// same VNC queue as the touch pad. Held keysyms are
/// reference-counted (dpad and right stick share arrows) and
/// released on disconnect — a stuck key in real Linux is pain.
@MainActor
final class GamepadMonitor: ObservableObject {
    @Published private(set) var connectedName: String?
    /// Bumped on every connect; the view animates on change.
    @Published private(set) var connectEvent = 0
    @Published private(set) var disconnectEvent = 0

    private var onKey: ((UInt32, Bool) -> Void)?
    private var noteInput: (() -> Void)?
    private var heldCounts: [UInt32: Int] = [:]
    private var stickKeys: [String: Set<UInt32>] = [:]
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
            Task { @MainActor in self?.attach(controller) }
        })
        observers.append(center.addObserver(
            forName: .GCControllerDidDisconnect, object: nil,
            queue: .main) { [weak self] _ in
            Task { @MainActor in self?.detach() }
        })
        GCController.startWirelessControllerDiscovery()
        if let controller = GCController.controllers().first {
            attach(controller)
        }
    }

    private func attach(_ controller: GCController) {
        connectedName = controller.vendorName ?? "Джойстик"
        connectEvent += 1
        // Neon cyan lightbar where the pad has one (DualSense).
        controller.light?.color = GCColor(red: 0, green: 0.9, blue: 1)
        guard let pad = controller.extendedGamepad else { return }
        bind(pad.buttonA, 0x20)        // Space
        bind(pad.buttonB, 0xff1b)      // Escape
        bind(pad.buttonX, 0x78)        // x
        bind(pad.buttonY, 0x79)        // y
        bind(pad.leftShoulder, 0x71)   // q
        bind(pad.rightShoulder, 0x65)  // e
        bind(pad.leftTrigger, 0xffe1)  // Shift_L
        bind(pad.rightTrigger, 0xffe3) // Control_L
        bind(pad.dpad.up, 0xff52)
        bind(pad.dpad.down, 0xff54)
        bind(pad.dpad.left, 0xff51)
        bind(pad.dpad.right, 0xff53)
        bind(pad.buttonMenu, 0xff0d)   // Return
        if let options = pad.buttonOptions { bind(options, 0xff09) }
        pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
            Task { @MainActor in
                self?.stick("left", x: x, y: y,
                            up: 0x77, down: 0x73,
                            left: 0x61, right: 0x64) // WASD
            }
        }
        pad.rightThumbstick.valueChangedHandler = { [weak self] _, x, y in
            Task { @MainActor in
                self?.stick("right", x: x, y: y,
                            up: 0xff52, down: 0xff54,
                            left: 0xff51, right: 0xff53)
            }
        }
    }

    private func detach() {
        releaseAll()
        connectedName = nil
        disconnectEvent += 1
    }

    private func bind(_ button: GCControllerButtonInput,
                      _ keysym: UInt32) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            Task { @MainActor in
                if pressed { self?.press(keysym) }
                else { self?.release(keysym) }
            }
        }
    }

    private func stick(_ id: String, x: Float, y: Float,
                       up: UInt32, down: UInt32,
                       left: UInt32, right: UInt32) {
        var want: Set<UInt32> = []
        if y > 0.5 { want.insert(up) }
        if y < -0.5 { want.insert(down) }
        if x < -0.5 { want.insert(left) }
        if x > 0.5 { want.insert(right) }
        let had = stickKeys[id] ?? []
        // Bluetooth sticks report tens-hundreds of samples/s;
        // held-at-edge jitter usually changes nothing.
        guard want != had else { return }
        for keysym in want.subtracting(had) { press(keysym) }
        for keysym in had.subtracting(want) { release(keysym) }
        stickKeys[id] = want
    }

    private func press(_ keysym: UInt32) {
        let count = (heldCounts[keysym] ?? 0) + 1
        heldCounts[keysym] = count
        if count == 1 { onKey?(keysym, true) }
        noteInput?()
    }

    private func release(_ keysym: UInt32) {
        guard let count = heldCounts[keysym], count > 0 else { return }
        if count == 1 {
            heldCounts[keysym] = nil
            onKey?(keysym, false)
        } else {
            heldCounts[keysym] = count - 1
        }
    }

    private func releaseAll() {
        for keysym in heldCounts.keys { onKey?(keysym, false) }
        heldCounts.removeAll()
        stickKeys.removeAll()
    }
}
