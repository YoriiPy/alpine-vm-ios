import Foundation

/// Gamepad skins (Delta/PPSSPP/Winlator .icp, STEAL theme 1):
/// a skin is a JSON input profile for the guest, not a picture.
/// Elements carry normalized positions and 1...4 X11 keysyms
/// (combo), sent over the existing VNC input queue — no new
/// transport, zero cost to the guest. The guest is a real Linux,
/// so a stuck key is real pain: PadOverlayView reference-counts
/// every held keysym and releases all of them on skin switch,
/// disconnect and backgrounding.
enum PadMode: String, Codable {
    /// Down while the finger is down, up on release.
    case momentary
    /// Delta Hold Button: tap latches the keys down, tap again
    /// releases. Released with everything else on pause/switch.
    case hold
    /// While held, repeat down/up at `turboHz` (host timer).
    case turbo
}

struct PadElement: Codable, Identifiable, Equatable {
    var id: String
    /// Normalized center, 0...1 of the overlay area (Winlator).
    var x: Double
    var y: Double
    /// Button diameter multiplier, clamped 0.6...1.6.
    var scale: Double = 1
    var label: String
    /// 1...4 keysyms pressed together (PPSSPP combo).
    var bindings: [UInt32]
    var mode: PadMode = .momentary
    /// Turbo repeat rate, clamped 5...30 Hz.
    var turboHz: Int = 12

    mutating func sanitize() {
        x = min(max(x, 0.03), 0.97)
        y = min(max(y, 0.05), 0.95)
        scale = min(max(scale, 0.6), 1.6)
        label = String(label.prefix(4))
        bindings = Array(bindings.prefix(4)).filter { $0 != 0 }
        turboHz = min(max(turboHz, 5), 30)
    }

    var isValid: Bool { !bindings.isEmpty && !label.isEmpty }
}

struct PadSkin: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// Overlay opacity, clamped 0.2...1.
    var opacity: Double = 0.85
    var elements: [PadElement]

    mutating func sanitize() {
        opacity = min(max(opacity, 0.2), 1)
        name = String(name.prefix(40))
        elements = elements.prefix(24).map { el in
            var e = el
            e.sanitize()
            return e
        }.filter { $0.isValid }
    }

    var isValid: Bool { !id.isEmpty && !elements.isEmpty }

    static func builtin(id: String) -> PadSkin {
        builtins.first { $0.id == id } ?? builtins[0]
    }

    // X11 keysyms: letters are their ASCII codes, arrows and
    // modifiers live in the 0xff00 block (same dictionary the
    // VNC keyboard row already sends).
    private static func el(_ id: String, _ x: Double, _ y: Double,
                           _ label: String, _ keys: [UInt32],
                           scale: Double = 1,
                           mode: PadMode = .momentary,
                           turboHz: Int = 12) -> PadElement {
        PadElement(id: id, x: x, y: y, scale: scale, label: label,
                   bindings: keys, mode: mode, turboHz: turboHz)
    }

    static let builtins: [PadSkin] = [
        // The previous fixed WASD pad, now just one skin of four.
        PadSkin(id: "wasd", name: "WASD + стрелки", elements: [
            el("w", 0.13, 0.62, "W", [0x77]),
            el("a", 0.05, 0.80, "A", [0x61]),
            el("s", 0.13, 0.80, "S", [0x73]),
            el("d", 0.21, 0.80, "D", [0x64]),
            el("up", 0.87, 0.55, "↑", [0xff52]),
            el("left", 0.79, 0.72, "←", [0xff51]),
            el("down", 0.87, 0.72, "↓", [0xff54]),
            el("right", 0.95, 0.72, "→", [0xff53]),
            el("e", 0.79, 0.90, "E", [0x65]),
            el("space", 0.92, 0.90, "␣", [0x20], scale: 1.3),
        ]),
        // D-pad left, face buttons right; run is a Delta-style
        // hold latch, jump turbo for bunny-hop friendly games.
        PadSkin(id: "platformer", name: "Платформер", elements: [
            el("up", 0.13, 0.58, "↑", [0xff52]),
            el("left", 0.05, 0.76, "←", [0xff51]),
            el("down", 0.13, 0.76, "↓", [0xff54]),
            el("right", 0.21, 0.76, "→", [0xff53]),
            el("a", 0.93, 0.78, "A", [0x20], scale: 1.3),
            el("b", 0.83, 0.90, "B", [0xffe3]),          // Ctrl
            el("x", 0.83, 0.64, "X", [0x65]),            // E
            el("y", 0.93, 0.52, "Y", [0x71]),            // Q
            el("run", 0.70, 0.90, "🏃", [0xffe1], mode: .hold), // Shift latch
            el("turbo", 0.70, 0.64, "⚡", [0x7a], mode: .turbo), // Z repeat
        ]),
        // Big gas/brake, steering d-pad, handbrake is a combo.
        PadSkin(id: "racing", name: "Гонки", elements: [
            el("left", 0.07, 0.78, "◀", [0xff51], scale: 1.4),
            el("right", 0.22, 0.78, "▶", [0xff53], scale: 1.4),
            el("gas", 0.92, 0.66, "ГАЗ", [0xff52], scale: 1.6),
            el("brake", 0.92, 0.90, "ТОРМ", [0xff54], scale: 1.4),
            el("hand", 0.76, 0.90, "🅿", [0x20, 0xff54]), // Space+Down
            el("nitro", 0.76, 0.66, "🔥", [0xffe1], mode: .hold),
            el("cam", 0.50, 0.92, "📷", [0x63]),          // C
        ]),
        // Strategy/desktop games: few big keys, mouse stays the
        // normal touch pointer in the middle of the screen.
        PadSkin(id: "strategy", name: "Стратегия", elements: [
            el("esc", 0.07, 0.60, "Esc", [0xff1b], scale: 1.2),
            el("space", 0.07, 0.82, "␣", [0x20], scale: 1.4),
            el("enter", 0.93, 0.82, "⏎", [0xff0d], scale: 1.4),
            el("tab", 0.93, 0.60, "Tab", [0xff09], scale: 1.2),
            el("f5", 0.50, 0.92, "F5", [0xffc2]),
            el("del", 0.50, 0.70, "Del", [0xffff]),
        ]),
    ]
}
