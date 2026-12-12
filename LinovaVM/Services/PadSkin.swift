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
        bindings = Array(bindings.prefix(4)).filter { $0 != 0 && $0 < 0x0200_0000 }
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
        name = String(name.trimmingCharacters(in: .whitespaces)
            .prefix(40))
        if name.isEmpty { name = "Свой скин" }
        // Element ids key the overlay's held-key refcounts:
        // duplicates from an imported file would merge two
        // buttons into one latch. Make them unique in place.
        var seen = Set<String>()
        for i in elements.indices {
            if elements[i].id.isEmpty || seen.contains(elements[i].id) {
                elements[i].id = "el\(i)"
            }
            seen.insert(elements[i].id)
        }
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

/// Custom skins: user copies and imported JSON profiles, kept
/// in UserDefaults as one small array (a skin is ~1 KB; the cap
/// below keeps the whole store under ~20 KB). Imported files
/// are untrusted input: size-capped by the caller, decoded,
/// sanitized, and re-id'd under the "custom-" prefix so an
/// import can never shadow a builtin or another custom skin.
/// Builtins stay immutable — "duplicate" is how you edit one,
/// the drag editor is still queued.
enum PadSkinStore {
    private static let key = "customPadSkins"
    static let maxCustom = 16
    /// Import byte cap: 24 elements of JSON fit far below this.
    static let maxImportBytes = 262_144

    /// Decoded-skins cache: resolve/all are called from SwiftUI
    /// body (DisplayView, Settings) — decoding JSON from
    /// UserDefaults on every body evaluation cost up to 60
    /// decodes/s during a drag. Invalidated in save(), the only
    /// write path. Lock: resolve can run off-main (shortcuts).
    private static let cacheLock = NSLock()
    private static var cachedCustom: [PadSkin]?
    private static var cachedAll: [PadSkin]?

    static var custom: [PadSkin] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cachedCustom { return cachedCustom }
        let skins: [PadSkin]
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(
               [PadSkin].self, from: data) {
            skins = decoded.filter { $0.isValid }
        } else {
            skins = []
        }
        cachedCustom = skins
        return skins
    }

    static var all: [PadSkin] {
        cacheLock.lock()
        if let cachedAll {
            cacheLock.unlock()
            return cachedAll
        }
        cacheLock.unlock()
        let merged = PadSkin.builtins + custom
        cacheLock.lock()
        cachedAll = merged
        cacheLock.unlock()
        return merged
    }

    /// Any id (builtin, custom, stale from a deleted skin or an
    /// old shortcut) resolves to a real skin; never crashes.
    static func resolve(id: String) -> PadSkin {
        // Builtin ids (the common case) never touch the store.
        if let builtin = PadSkin.builtins.first(where: { $0.id == id }) {
            return builtin
        }
        return custom.first { $0.id == id } ?? PadSkin.builtins[0]
    }

    static func exists(id: String) -> Bool {
        all.contains { $0.id == id }
    }

    private static func save(_ skins: [PadSkin]) {
        if let data = try? JSONEncoder().encode(
            Array(skins.prefix(maxCustom))) {
            UserDefaults.standard.set(data, forKey: key)
        }
        cacheLock.lock()
        cachedCustom = nil
        cachedAll = nil
        cacheLock.unlock()
    }

    /// Add a skin as a new custom copy with a fresh id.
    /// Returns the stored skin, or nil when full/invalid.
    @discardableResult
    static func add(_ skin: PadSkin) -> PadSkin? {
        var skins = custom
        guard skins.count < maxCustom else { return nil }
        var copy = skin
        copy.sanitize()
        guard copy.isValid else { return nil }
        copy.id = "custom-" + UUID().uuidString.prefix(8).lowercased()
        skins.append(copy)
        save(skins)
        return copy
    }

    /// Import one skin from JSON data (the export format is a
    /// single PadSkin object). Nil on any mismatch — the caller
    /// shows one honest error, never a half-imported skin.
    static func importJSON(_ data: Data) -> PadSkin? {
        guard data.count <= maxImportBytes,
              let skin = try? JSONDecoder().decode(
                  PadSkin.self, from: data) else { return nil }
        return add(skin)
    }

    /// Pretty JSON for sharing; re-importable as-is.
    static func exportJSON(_ skin: PadSkin) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(skin)
    }

    static func delete(id: String) {
        save(custom.filter { $0.id != id })
    }

    /// Replace a custom skin in place (layout editor save).
    /// Builtins and unknown ids are refused: the editor only
    /// ever edits a custom- copy, and a stale editor sheet
    /// must not resurrect a deleted skin. The id is kept, so
    /// shortcuts and the Quick Menu selection keep pointing
    /// at the edited skin. Returns false when refused.
    @discardableResult
    static func update(_ skin: PadSkin) -> Bool {
        var skins = custom
        guard skin.id.hasPrefix("custom-"),
              let i = skins.firstIndex(where: { $0.id == skin.id })
        else { return false }
        var copy = skin
        copy.sanitize()
        guard copy.isValid else { return false }
        copy.id = skin.id
        skins[i] = copy
        save(skins)
        return true
    }
}

/// Layout-editor placement math, kept pure so the mirror
/// model in tests can pin it without a Mac: snap to a 1%
/// grid, magnet to the screen center and neighbour centers
/// within 0.8%, then clamp to the same bounds sanitize()
/// enforces — the editor cannot place a button where the
/// importer would move it. The clamp also keeps centers
/// off the very edge, where iOS edge swipes (home indicator,
/// app switcher) would fight the button (DeltaStyles Flex
/// lesson).
enum PadLayoutMath {
    static let grid = 0.01
    static let magnetRadius = 0.008

    static func clampX(_ v: Double) -> Double {
        min(max(v, 0.03), 0.97)
    }

    static func clampY(_ v: Double) -> Double {
        min(max(v, 0.05), 0.95)
    }

    /// Place one axis: nearest magnet target inside the
    /// radius wins, otherwise the 1% grid.
    static func place(_ v: Double, targets: [Double])
        -> (value: Double, magnet: Bool) {
        var best: Double?
        var bestDistance = magnetRadius
        for target in targets {
            let distance = abs(target - v)
            if distance <= bestDistance {
                best = target
                bestDistance = distance
            }
        }
        if let best { return (best, true) }
        return ((v / grid).rounded() * grid, false)
    }
}
