import Foundation

/// COMBO #12: Winlator-style app shortcuts x profiles.
/// One tap launches a guest app with its own FPS cap (applied
/// live) and, when the VM is stopped, its profile for the next
/// start. Named GuestShortcut, not AppShortcut: that name is
/// taken by AppIntents.
struct GuestShortcut: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    /// Single-line guest shell command, run with DISPLAY=:0.
    var command: String
    /// Profile applied when launching while the VM is stopped;
    /// a running guest keeps its resources (they cannot change
    /// live), only the FPS cap below applies immediately.
    var profile: Profile?
    /// 0 = leave the governor/user FPS limit alone.
    var fpsLimit: Int = 0
    /// Gamepad skin (PadSkin id) this shortcut brings with it;
    /// nil leaves the current skin alone. Optional so shortcuts
    /// saved by older builds still decode.
    var skinId: String? = nil

    var isValid: Bool {
        // Control chars (Ctrl-C etc.) would break out of the
        // DISPLAY=:0 wrapper line in serial.
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !command.trimmingCharacters(in: .whitespaces).isEmpty
            && command.unicodeScalars.allSatisfy {
                $0.value >= 0x20 && $0.value != 0x7F
            }
    }

    /// Clamp imported/user values to survivable ranges. The
    /// command stays a single serial line: a newline would let
    /// one shortcut smuggle extra guest commands past review.
    mutating func sanitize() {
        // Strip control/bidi scalars from the name too: they can
        // visually reorder or hide text in lists and journals.
        name = String(String(String.UnicodeScalarView(
            name.unicodeScalars.filter {
                $0.value >= 0x20 && $0.value != 0x7F
                    && !(0x202A...0x202E).contains($0.value)
                    && !(0x2066...0x2069).contains($0.value)
            })).trimmingCharacters(in: .whitespaces).prefix(40))
        command = String(command
            .components(separatedBy: .newlines).first ?? "")
            .trimmingCharacters(in: .whitespaces)
        command = String(String.UnicodeScalarView(
            command.unicodeScalars.filter {
                $0.value >= 0x20 && $0.value != 0x7F
            }))
        command = String(command.prefix(200))
        fpsLimit = min(max(fpsLimit, 0), 240)
        if let id = skinId, !PadSkinStore.exists(id: id) {
            skinId = nil
        }
    }

    static let builtins: [GuestShortcut] = [
        GuestShortcut(name: "Терминал", command: "xfce4-terminal",
                      profile: .balance, fpsLimit: 30),
        GuestShortcut(name: "Файлы", command: "thunar",
                      profile: .balance, fpsLimit: 30),
        GuestShortcut(name: "Firefox", command: "firefox",
                      profile: .speed, fpsLimit: 0),
        GuestShortcut(name: "Школа", command: "mousepad",
                      profile: .school, fpsLimit: 30),
        GuestShortcut(name: "Игры", command: "retroarch",
                      profile: .games, fpsLimit: 0, skinId: "wasd"),
    ]
}
