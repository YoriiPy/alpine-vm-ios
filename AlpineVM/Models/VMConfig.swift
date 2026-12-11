import Foundation

/// One-tap profiles: the app is pre-tuned for Alpine instead of
/// making the user build a VM from parts like general-purpose apps do.
enum Profile: String, CaseIterable, Codable {
    case school = "Школа"
    case dev = "Разработка"
    case server = "Сервер"
    case max = "Максимум"
    case games = "Игры"

    var hint: String {
        switch self {
        case .school: return "XFCE и учёба, быстрый старт"
        case .dev: return "Python, компиляторы, SSH, общая папка"
        case .server: return "Сеть и SSH, диск побольше, без графики"
        case .max: return "Все ресурсы, графика XFCE"
        case .games: return "Лёгкое 3D и эмуляторы: 960×540, при нагреве 854×480, FPS важнее разрешения"
        }
    }
}

struct VMConfig: Codable, Equatable {
    enum CodingKeys: String, CodingKey {
        case profile, cpuCores, memoryMB, diskGB, enableNetwork
        case enableGraphics, vncPort, enableSharedFolder, sshPort, jitCacheMB
        case fpsLimit, integerScaling, ghostMode
    }

    init() {}

    // decodeIfPresent everywhere: adding a field in an app update
    // must not make the saved config undecodable (which would reset
    // the user's profile/resources to defaults).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profile = try c.decodeIfPresent(Profile.self, forKey: .profile) ?? .dev
        cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores) ?? 2
        memoryMB = try c.decodeIfPresent(Int.self, forKey: .memoryMB) ?? 768
        diskGB = try c.decodeIfPresent(Int.self, forKey: .diskGB) ?? 4
        enableNetwork = try c.decodeIfPresent(Bool.self, forKey: .enableNetwork) ?? true
        enableGraphics = try c.decodeIfPresent(Bool.self, forKey: .enableGraphics) ?? true
        vncPort = try c.decodeIfPresent(Int.self, forKey: .vncPort) ?? 5901
        enableSharedFolder = try c.decodeIfPresent(Bool.self, forKey: .enableSharedFolder) ?? true
        sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort) ?? 2222
        jitCacheMB = try c.decodeIfPresent(Int.self, forKey: .jitCacheMB) ?? 256
        fpsLimit = try c.decodeIfPresent(Int.self, forKey: .fpsLimit) ?? 0
        integerScaling = try c.decodeIfPresent(Bool.self, forKey: .integerScaling) ?? false
        ghostMode = try c.decodeIfPresent(Bool.self, forKey: .ghostMode) ?? false
    }

    var profile: Profile = .dev
    var cpuCores: Int = 2
    var memoryMB: Int = 768
    var diskGB: Int = 4
    var enableNetwork: Bool = true
    var enableGraphics: Bool = true
    var vncPort: Int = 5901
    var enableSharedFolder: Bool = true
    var sshPort: Int = 2222
    /// Legacy persisted mirror of tbSizeMB (kept for saved configs).
    /// Engine reads effectiveTBSizeMB, never this field directly.
    var jitCacheMB: Int = 256

    /// TCG translation-block code cache (tb-size, MB).
    /// Bigger cache = fewer re-translations of hot guest code
    /// (XFCE/libs), at the cost of host RAM. QEMU's default is
    /// already generous; we pin it per profile so the small
    /// profile stays light on a phone and Max gets room to keep
    /// the whole desktop translated. Values are a mechanism-based
    /// choice, not a measured optimum — see OPTIMIZATION.md.
    var tbSizeMB: Int {
        switch profile {
        case .school: return 128
        case .dev: return 256
        case .server: return 128
        case .max: return 512
        case .games: return 512
        }
    }

    /// 0 = auto (60 with JIT, 30 without), else explicit cap.
    var fpsLimit: Int = 0
    /// RetroArch-style integer scaling: whole-number pixel ratio,
    /// sharper but may leave bigger black bars.
    var integerScaling: Bool = false
    /// STEAL (ghost session): disk is cloned before start and the
    /// user is offered a rollback after shutdown — experiments
    /// without consequences.
    var ghostMode: Bool = false

    var displayWidth: Int { displayOverrideWidth ?? (profile == .games ? 960 : 1280) }
    var displayHeight: Int { displayOverrideHeight ?? (profile == .games ? 540 : 720) }

    /// Thermal launch-plan overrides (DeviceGovernor). Not persisted:
    /// they describe this launch on this device state, not the user's
    /// chosen profile. Cold device = no overrides = full profile.
    var cpuOverride: Int? = nil
    var jitCacheOverrideMB: Int? = nil
    var displayOverrideWidth: Int? = nil
    var displayOverrideHeight: Int? = nil
    var effectiveCores: Int { max(1, min(cpuCores, cpuOverride ?? cpuCores)) }
    var effectiveTBSizeMB: Int { max(64, min(tbSizeMB, jitCacheOverrideMB ?? tbSizeMB)) }

    mutating func apply(_ p: Profile) {
        profile = p
        switch p {
        case .school:
            cpuCores = 2; memoryMB = 512; diskGB = 2; jitCacheMB = 128
            enableNetwork = true; enableGraphics = true; enableSharedFolder = true
        case .dev:
            cpuCores = 2; memoryMB = 768; diskGB = 4; jitCacheMB = 256
            enableNetwork = true; enableGraphics = true; enableSharedFolder = true
        case .server:
            cpuCores = 2; memoryMB = 512; diskGB = 8; jitCacheMB = 128
            enableNetwork = true; enableGraphics = false; enableSharedFolder = false
        case .max:
            cpuCores = 4; memoryMB = 1536; diskGB = 8; jitCacheMB = 512
            enableNetwork = true; enableGraphics = true; enableSharedFolder = true
        case .games:
            cpuCores = 4; memoryMB = 1536; diskGB = 8; jitCacheMB = 512
            enableNetwork = true; enableGraphics = true; enableSharedFolder = true
        }
    }
}

enum VMState: String {
    case stopped = "Остановлена"
    case downloading = "Скачивание Alpine"
    case booting = "Загрузка"
    case running = "Работает"
    case error = "Ошибка"
}

struct Snapshot: Identifiable, Codable {
    var id = UUID()
    var name: String
    var date: Date
    var fileName: String
}


/// One-tap program presets, UserLAnd-style: no manual apk hunting.
enum Preset: String, CaseIterable {
    case xfce = "Рабочий стол XFCE"
    case python = "Python 3"
    case devTools = "Компиляторы и Git"
    case codeServer = "VS Code в браузере"
    case ssh = "SSH-сервер"
    case office = "Офис и PDF"
    case media = "Медиа и картинки"
    case games = "Лёгкие игры"
    case games3D = "Лёгкое 3D (воксель/FPS)"

    var hint: String {
        switch self {
        case .xfce: return "графика и вход"
        case .python: return "python3 + pip"
        case .devTools: return "gcc, make, git"
        case .codeServer: return "code-server"
        case .ssh: return "openssh"
        case .office: return "libreoffice"
        case .media: return "ffmpeg, imagemagick"
        case .games: return "mesa, retroarch, supertuxkart"
        case .games3D: return "llvmpipe, Minetest, SuperTuxKart, диагностика GL"
        }
    }

    /// Diskless boot configures only the main repository; XFCE,
    /// code-server and LibreOffice live in community. Every preset
    /// therefore enables community and refreshes the index first.
    private var prep: String {
        // apk update re-downloads indexes over slirp and burns JIT
        // cycles; only refresh when community was just added.
        "grep -q community /etc/apk/repositories || { echo https://dl-cdn.alpinelinux.org/alpine/v3.21/community >> /etc/apk/repositories; apk update; }; "
    }

    var command: String {
        prep + rawCommand
    }

    /// JIT warm-up: execute the preset's main binaries once, at idle
    /// priority in the background, so TCG translates their hot paths
    /// before the user taps them. Translation is per-process and
    /// cannot be saved between launches (QEMU has no persistent TB
    /// cache), so warming after install/boot is the only pre-warm
    /// that exists. nice -n 19: never steals CPU/heat from the UI.
    var warmupCommand: String {
        let bins: String
        switch self {
        case .xfce: bins = "xfce4-terminal --version; xfwm4 --version; thunar --version"
        case .python: bins = "python3 -c 'import sys,os,json,sqlite3,ssl'"
        case .devTools: bins = "gcc --version; git --version; make --version"
        case .codeServer: bins = "code-server --version"
        case .ssh: bins = "sshd -V 2>&1; ssh -V 2>&1"
        case .office: bins = "libreoffice --version"
        case .media: bins = "ffmpeg -version; convert -version"
        case .games: bins = "retroarch --version; supertuxkart --version"
        case .games3D: bins = "minetest --version; supertuxkart --version"
        }
        return "(nice -n 19 sh -c \"\(bins)\" >/dev/null 2>&1 &)"
    }

    private var rawCommand: String {
        switch self {
        case .xfce:
            return "apk add xfce4 xfce4-terminal lightdm-gtk-greeter dbus && rc-update add dbus && rc-update add lightdm && rc-service dbus start && rc-service lightdm start"
        case .python:
            return "apk add python3 py3-pip"
        case .devTools:
            return "apk add build-base git curl wget nano htop"
        case .codeServer:
            return "apk add code-server && code-server --bind-addr 0.0.0.0:8080 --auth none &"
        case .ssh:
            return "apk add openssh && rc-update add sshd && rc-service sshd start"
        case .office:
            return "apk add libreoffice"
        case .media:
            return "apk add ffmpeg imagemagick"
        case .games:
            return "apk add mesa-dri-gallium mesa-vulkan-swrast retroarch supertuxkart"
        case .games3D:
            // Honest software-3D stack for Alpine aarch64: Mesa
            // llvmpipe (OpenGL) + Lavapipe/swrast (Vulkan), native
            // voxel/FPS-class games, and a launcher that pins the
            // software renderer, 4 llvmpipe threads and no vsync.
            // No Box64/FEX/Wine: Alpine aarch64 has no such packages
            // and Box64 does not support musl hosts (see BOOST.md).
            return "apk add mesa-dri-gallium mesa-vulkan-swrast mesa-utils minetest supertuxkart && printf '%s\\n' '#!/bin/sh' 'export LIBGL_ALWAYS_SOFTWARE=1' 'export GALLIUM_DRIVER=llvmpipe' 'export LP_NUM_THREADS=4' 'export vblank_mode=0' 'exec \"$@\"' > /usr/local/bin/alpine-game3d && chmod +x /usr/local/bin/alpine-game3d && echo 'Запуск: alpine-game3d minetest  |  alpine-game3d supertuxkart' && echo 'Проверка рендера: glxinfo -B | grep -i renderer'"
        }
    }
}


/// STEAL (Wise transparent receipt): what a preset will cost,
/// shown before installing. Sizes/times are honest estimates for
/// Alpine aarch64 packages, labelled as estimates in the UI.
struct PresetReceipt {
    let packages: String
    let sizeMB: Int
    let minutesJIT: Int
    let minutesNoJIT: Int
}

extension Preset {
    var receipt: PresetReceipt {
        switch self {
        case .xfce: return .init(packages: "xfce4, lightdm, dbus и зависимости", sizeMB: 350, minutesJIT: 3, minutesNoJIT: 12)
        case .python: return .init(packages: "python3, py3-pip", sizeMB: 60, minutesJIT: 1, minutesNoJIT: 4)
        case .devTools: return .init(packages: "build-base (gcc, make), git, curl, nano, htop", sizeMB: 250, minutesJIT: 2, minutesNoJIT: 9)
        case .codeServer: return .init(packages: "code-server и зависимости", sizeMB: 300, minutesJIT: 3, minutesNoJIT: 11)
        case .ssh: return .init(packages: "openssh", sizeMB: 15, minutesJIT: 1, minutesNoJIT: 2)
        case .office: return .init(packages: "libreoffice и зависимости", sizeMB: 700, minutesJIT: 6, minutesNoJIT: 25)
        case .media: return .init(packages: "ffmpeg, imagemagick", sizeMB: 180, minutesJIT: 2, minutesNoJIT: 7)
        case .games: return .init(packages: "mesa, retroarch, supertuxkart", sizeMB: 450, minutesJIT: 4, minutesNoJIT: 16)
        case .games3D: return .init(packages: "mesa llvmpipe/Lavapipe, mesa-utils, minetest, supertuxkart", sizeMB: 700, minutesJIT: 6, minutesNoJIT: 24)
        }
    }
}
