import Foundation

/// One-tap optimization profiles: the app is pre-tuned for Alpine
/// instead of making the user build a VM from parts like
/// general-purpose apps do. Applying a profile sets every detailed
/// setting below it (cores, RAM, JIT cache, FPS, resolution,
/// governor, thermal limit, auto-pause, snapshots, clipboard,
/// mouse, sound, network); touching any of those afterwards
/// switches the profile to «Своя» automatically (VMController),
/// so the label never lies about what is actually configured.
/// Legacy cases (dev/max) stay decodable for saved configs from
/// older builds; they are not shown in the profile picker.
enum Profile: String, CaseIterable, Codable {
    case speed = "Максимальная скорость"
    case balance = "Баланс"
    case battery = "Экономия батареи"
    case cold = "Холодный"
    case games = "Игры"
    case server = "Сервер"
    case school = "Школа"
    case custom = "Своя"
    // Legacy raw values from v0.1 saved configs — do not rename.
    case dev = "Разработка"
    case max = "Максимум"

    /// Profiles shown in Settings / onboarding / command palette.
    static let optimizationCases: [Profile] = [
        .speed, .balance, .battery, .cold, .games, .server, .school, .custom,
    ]
    static let onboardingCases: [Profile] = [
        .speed, .balance, .battery, .cold, .games, .server, .school,
    ]

    var hint: String {
        switch self {
        case .speed: return "4 ядра, 1,5 ГБ, JIT-кэш 512 МБ, тепло терпим ради FPS"
        case .balance: return "2 ядра, 768 МБ, XFCE и учёба/разработка без перегрева"
        case .battery: return "30 FPS, 854×480, агрессивная экономия"
        case .cold: return "1 ядро, 20 FPS — телефон максимально холодный"
        case .games: return "Лёгкое 3D и эмуляторы: 960×540, FPS важнее разрешения"
        case .server: return "Сеть и SSH, диск побольше, без графики и авто-паузы"
        case .school: return "XFCE и учёба, быстрый старт, лёгкие ресурсы"
        case .custom: return "Твои детальные настройки ниже, сохраняются как профиль"
        case .dev: return "Python, компиляторы, SSH, общая папка"
        case .max: return "Все ресурсы, графика XFCE"
        }
    }

    var icon: String {
        switch self {
        case .speed: return "bolt.fill"
        case .balance: return "scale.3d"
        case .battery: return "battery.75percent"
        case .cold: return "snowflake"
        case .games: return "gamecontroller.fill"
        case .server: return "server.rack"
        case .school: return "graduationcap.fill"
        case .custom: return "slider.horizontal.3"
        case .dev: return "hammer.fill"
        case .max: return "flame.fill"
        }
    }
}

/// Guest 3D renderer. Software is the shipping default and the
/// only path in the minimal engine. Hardware is an experimental
/// spike (see docs/GPU.md): it needs the GPU engine build
/// (scripts/build-engine-gpu.sh, CI engine=gpu) with
/// virglrenderer/ANGLE/MoltenVK; on the minimal engine QEMU will
/// refuse the virtio-gpu-gl device and the guest will not start.
enum GraphicsMode: String, CaseIterable, Codable {
    case software = "Программная"
    /// Stable first hardware step (Grok GPU plan stage 2):
    /// guest OpenGL through VirGL/ANGLE, no Venus capset.
    case virgl = "Аппаратная VirGL (эксперимент)"
    /// Advanced step (stage 4): VirGL plus the Venus Vulkan
    /// capset. More capable, more ways for MoltenVK external
    /// memory to refuse on iOS — opt-in, never the default
    /// hardware choice.
    case venus = "Аппаратная VirGL + Venus (эксперимент)"

    /// Pre-split saved configs stored one hardware case and
    /// Engine always passed venus=true for it, so the honest
    /// migration of that raw value is .venus, not software.
    static var hardwareExperimental: GraphicsMode { .venus }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer()
            .decode(String.self)
        switch raw {
        case GraphicsMode.software.rawValue, "software":
            self = .software
        case GraphicsMode.virgl.rawValue, "virgl":
            self = .virgl
        case GraphicsMode.venus.rawValue, "venus",
             "Аппаратная (эксперимент)":
            self = .venus
        default:
            self = .software
        }
    }

    var isHardware: Bool { self != .software }
    var venusEnabled: Bool { self == .venus }
    /// Stable marker code: rawValue is UI text with spaces and
    /// must never enter the space-separated launch marker.
    var machineCode: String {
        switch self {
        case .software: return "software"
        case .virgl: return "virgl"
        case .venus: return "venus"
        }
    }
    var rendererTitle: String {
        switch self {
        case .software: return "llvmpipe / Lavapipe (CPU)"
        case .virgl: return "VirGL → ANGLE → Metal"
        case .venus: return "VirGL + Venus → MoltenVK → Metal"
        }
    }
}

/// Guest resolution preset. `.auto` keeps the per-profile default
/// (and the behaviour of configs saved before this setting).
enum ResolutionPreset: String, CaseIterable, Codable {
    case auto = "Авто (по профилю)"
    case r1920 = "1920×1080"
    case r1280 = "1280×720"
    case r1152 = "1152×648"
    case r960 = "960×540"
    case r854 = "854×480"
    case r640 = "640×360"

    var size: (w: Int, h: Int)? {
        switch self {
        case .auto: return nil
        case .r1920: return (1920, 1080)
        case .r1280: return (1280, 720)
        case .r1152: return (1152, 648)
        case .r960: return (960, 540)
        case .r854: return (854, 480)
        case .r640: return (640, 360)
        }
    }
}

/// How hard the adaptive governor cuts FPS/launch resources when
/// the phone is hot, on low battery or without JIT.
enum GovernorAggressiveness: String, CaseIterable, Codable {
    case gentle = "Мягкий (скорость важнее)"
    case balanced = "Сбалансированный"
    case aggressive = "Агрессивный (холод и батарея)"
}

/// Thermal ceiling the user tolerates before the governor and the
/// launch plan start shrinking the profile.
enum ThermalLimit: String, CaseIterable, Codable {
    case cool = "Держать холодным"
    case balanced = "Обычный"
    case performance = "Терпеть нагрев ради скорости"
}

enum AutoSnapshotMode: String, CaseIterable, Codable {
    case off = "Выключены"
    case onStart = "Перед запуском"
    case onStop = "После выключения"
    case onStartAndStop = "Перед запуском и после выключения"
}

/// Pointer behaviour on the guest screen (mirrors DisplayView).
enum MouseModeSetting: String, CaseIterable, Codable {
    case touch = "Касание"
    case trackpad = "Трекпад"
}

struct VMConfig: Codable, Equatable {
    enum CodingKeys: String, CodingKey {
        case profile, cpuCores, memoryMB, diskGB, enableNetwork
        case enableGraphics, vncPort, enableSharedFolder, sshPort, jitCacheMB
        case fpsLimit, integerScaling, ghostMode, dynamicResolution, graphicsMode, safeMode
        case resolution, governorAggressiveness, thermalLimit, autoPauseEnabled
        case autoSnapshotMode, autoSnapshotKeep, clipboardSync, mouseMode
        case soundEnabled, sshForwarding, idleSaverEnabled, idleTimeoutSec
        case customProfileName, fullscreenDefault, allowNoJITLaunch, autoModeEnabled
        case fpsPriority, fpsTarget
    }

    init() {}

    // decodeIfPresent everywhere: adding a field in an app update
    // must not make the saved config undecodable (which would reset
    // the user's profile/resources to defaults). Unknown enum raw
    // values from a newer build also fall back instead of throwing.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profile = (try? c.decodeIfPresent(Profile.self, forKey: .profile)) ?? nil ?? .balance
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
        dynamicResolution = try c.decodeIfPresent(Bool.self, forKey: .dynamicResolution) ?? true
        graphicsMode = (try? c.decodeIfPresent(GraphicsMode.self, forKey: .graphicsMode)) ?? nil ?? .software
        safeMode = try c.decodeIfPresent(Bool.self, forKey: .safeMode) ?? false
        resolution = (try? c.decodeIfPresent(ResolutionPreset.self, forKey: .resolution)) ?? nil ?? .auto
        governorAggressiveness = (try? c.decodeIfPresent(GovernorAggressiveness.self, forKey: .governorAggressiveness)) ?? nil ?? .balanced
        thermalLimit = (try? c.decodeIfPresent(ThermalLimit.self, forKey: .thermalLimit)) ?? nil ?? .balanced
        autoPauseEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoPauseEnabled) ?? true
        autoSnapshotMode = (try? c.decodeIfPresent(AutoSnapshotMode.self, forKey: .autoSnapshotMode)) ?? nil ?? .off
        autoSnapshotKeep = try c.decodeIfPresent(Int.self, forKey: .autoSnapshotKeep) ?? 3
        clipboardSync = try c.decodeIfPresent(Bool.self, forKey: .clipboardSync) ?? true
        mouseMode = (try? c.decodeIfPresent(MouseModeSetting.self, forKey: .mouseMode)) ?? nil ?? .touch
        soundEnabled = try c.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? false
        sshForwarding = try c.decodeIfPresent(Bool.self, forKey: .sshForwarding) ?? true
        idleSaverEnabled = try c.decodeIfPresent(Bool.self, forKey: .idleSaverEnabled) ?? true
        idleTimeoutSec = try c.decodeIfPresent(Int.self, forKey: .idleTimeoutSec) ?? 180
        customProfileName = try c.decodeIfPresent(String.self, forKey: .customProfileName) ?? "Своя"
        fullscreenDefault = try c.decodeIfPresent(Bool.self, forKey: .fullscreenDefault) ?? false
        allowNoJITLaunch = try c.decodeIfPresent(Bool.self, forKey: .allowNoJITLaunch) ?? false
        autoModeEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoModeEnabled) ?? true
        fpsPriority = try c.decodeIfPresent(Bool.self, forKey: .fpsPriority) ?? true
        fpsTarget = try c.decodeIfPresent(Int.self, forKey: .fpsTarget) ?? 60
        sanitize()
    }

    var profile: Profile = .balance
    var cpuCores: Int = 2
    var memoryMB: Int = 768
    var diskGB: Int = 4
    var enableNetwork: Bool = true
    var enableGraphics: Bool = true
    var vncPort: Int = 5901
    var enableSharedFolder: Bool = true
    var sshPort: Int = 2222
    /// TCG translation-block code cache (tb-size, MB), user-tunable.
    /// Bigger cache = fewer re-translations of hot guest code
    /// (XFCE/libs), at the cost of host RAM. Profiles pin it
    /// (128 light … 512 speed/games); the detailed setting below
    /// them can move it 64…1024 MB. Mechanism-based choice, not a
    /// measured optimum — see docs/OPTIMIZATION.md.
    var jitCacheMB: Int = 256
    var tbSizeMB: Int { max(64, min(512, jitCacheMB)) }

    /// 0 = auto (governor: 60 with JIT, 30 without), else cap.
    var fpsLimit: Int = 0
    /// RetroArch-style integer scaling: whole-number pixel ratio,
    /// sharper but may leave bigger black bars.
    var integerScaling: Bool = false
    /// STEAL (ghost session): disk is cloned before start and the
    /// user is offered a rollback after shutdown — experiments
    /// without consequences.
    var ghostMode: Bool = false
    /// BOOST dynamic resolution: guest resolution steps down the
    /// ladder when measured FPS sags and back up with headroom
    /// (see DeviceGovernor). Works in any profile now, not only
    /// Games; manual resolution is the ladder ceiling.
    var dynamicResolution: Bool = true
    /// Default software: hardware path is opt-in only, never
    /// silently enabled by a profile (docs/GPU.md combo rules).
    var graphicsMode: GraphicsMode = .software
    /// Stability safe mode: minimal launch (1 core, 512 MB,
    /// software graphics) to recover from a broken profile.
    var safeMode: Bool = false

    // MARK: Wide detailed settings (under the profiles)

    var resolution: ResolutionPreset = .auto
    var governorAggressiveness: GovernorAggressiveness = .balanced
    var thermalLimit: ThermalLimit = .balanced
    /// Pause the guest via QMP when the app is backgrounded.
    /// Server profile turns it off; iOS may still freeze the app.
    var autoPauseEnabled: Bool = true
    var autoSnapshotMode: AutoSnapshotMode = .off
    /// Auto-backups kept (oldest pruned); manual/locked untouched.
    var autoSnapshotKeep: Int = 3
    /// VNC cut-text clipboard iOS ↔ guest, both directions.
    var clipboardSync: Bool = true
    var mouseMode: MouseModeSetting = .touch
    /// Guest sound: virtio-sound -> QEMU wav audiodev -> FIFO ->
    /// AVAudioEngine, lossless 48 kHz stereo PCM (docs/AUDIO.md).
    /// Default off (zero cost when off), never enabled by a
    /// profile or imported file; guest needs alsa-utils/pipewire.
    var soundEnabled: Bool = false
    /// Forward host sshPort → guest :22 over slirp user networking.
    var sshForwarding: Bool = true
    /// Idle saver: drop presentation FPS after no input.
    var idleSaverEnabled: Bool = true
    var idleTimeoutSec: Int = 180
    /// Name of the user's own saved profile («Своя» by default).
    var customProfileName: String = "Своя"
    /// True fullscreen guest screen (no toolbar/status bar/black
    /// bars) from app launch. Display preference only — not
    /// profile-owned, profiles never flip it.
    var fullscreenDefault: Bool = false
    /// Always launch on the TCI interpreter engine, even
    /// when JIT is live. Default off: engine auto-selects
    /// (JIT live -> JIT engine, JIT off -> TCI, slow but
    /// launches). Persisted key name kept from 1.4.1.
    var allowNoJITLaunch: Bool = false
    /// 🤖 Auto mode (AutoPilot): local on-device scoring model
    /// picks performance tier / FPS cap / resolution by guest
    /// load, heat, battery and JIT/TCI. Not a neural network,
    /// no cloud. Default on; not profile-owned (profiles never
    /// flip it, toggling does not relabel the profile «Своя»).
    var autoModeEnabled: Bool = true
    /// ⚡ FPS priority (1.5.84, Gasan: «всегда 60, под
    /// приоритет»): frame delivery wins over governor /
    /// AutoPilot / idle-saver / TCI caps up to the safe
    /// thermal limit (critical heat still cuts). Target is
    /// presentation pacing — a TCI guest may honestly
    /// produce fewer real frames; measured FPS is shown.
    /// Not profile-owned, like autoModeEnabled.
    var fpsPriority: Bool = true
    var fpsTarget: Int = 60

    var profileDisplayName: String {
        profile == .custom && !customProfileName.isEmpty
            ? customProfileName : profile.rawValue
    }

    private var profileDefaultSize: (w: Int, h: Int) {
        switch profile {
        case .games: return (960, 540)
        case .battery, .cold, .server: return (854, 480)
        default: return (1280, 720)
        }
    }
    var displayWidth: Int { displayOverrideWidth ?? resolution.size?.w ?? profileDefaultSize.w }
    var displayHeight: Int { displayOverrideHeight ?? resolution.size?.h ?? profileDefaultSize.h }

    /// Thermal launch-plan overrides (DeviceGovernor). Not persisted:
    /// they describe this launch on this device state, not the user's
    /// chosen profile. Cold device = no overrides = full profile.
    var cpuOverride: Int? = nil
    var jitCacheOverrideMB: Int? = nil
    /// Crash-ladder overrides (Stability): simpler CPU model and
    /// minimal device tree on the last recovery step. Launch-only,
    /// never persisted (not in CodingKeys), like the overrides above.
    var cpuModelOverride: String? = nil
    var minimalDevices: Bool = false
    var displayOverrideWidth: Int? = nil
    var displayOverrideHeight: Int? = nil
    var effectiveCores: Int {
        let host = max(1, ProcessInfo.processInfo.processorCount)
        return max(1, min(cpuCores, cpuOverride ?? cpuCores, host))
    }
    /// An explicit override may go below the 64 MB profile floor:
    /// safe/crash-ladder launches ask for 32/16/8 MB on purpose, and
    /// clamping them back up to 64 silently defeated the shrink
    /// (preflight and non-TXM accel both read this value).
    var effectiveTBSizeMB: Int {
        guard let override = jitCacheOverrideMB else { return tbSizeMB }
        return max(8, min(tbSizeMB, override))
    }

    /// Clamp every numeric field to a range the phone/engine can
    /// survive; imported or hand-edited JSON cannot smuggle in
    /// 64 cores or a 1 TB disk. Safe defaults win over extremes.
    mutating func sanitize() {
        cpuCores = max(1, min(6, cpuCores))
        // highmem=off caps guest RAM at 1.5 GB in practice;
        // larger values only bought a jetsam/generic QEMU error.
        memoryMB = max(256, min(1536, memoryMB))
        diskGB = max(1, min(32, diskGB))
        jitCacheMB = max(64, min(512, jitCacheMB))
        if ![0, 10, 15, 20, 30, 45, 60, 120, 240].contains(fpsLimit) {
            fpsLimit = 0
        }
        if ![30, 45, 60].contains(fpsTarget) { fpsTarget = 60 }
        sshPort = max(1024, min(65535, sshPort))
        // Imported JSON could collide SSH hostfwd with VNC.
        if (5900...5999).contains(sshPort) || sshPort == vncPort {
            sshPort = 2222
        }
        vncPort = max(5900, min(5999, vncPort))
        autoSnapshotKeep = max(1, min(10, autoSnapshotKeep))
        idleTimeoutSec = max(30, min(1800, idleTimeoutSec))
        customProfileName = String(customProfileName
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        if customProfileName.isEmpty { customProfileName = "Своя" }
    }

    /// Fields a profile preset owns. Touching any of them after
    /// applying a profile means the setup is no longer that
    /// profile — VMController relabels it «Своя». Deliberately
    /// excluded: graphicsMode/safeMode/ghostMode (safety switches,
    /// never profile-owned), ports and the custom name.
    var presetSignature: String {
        [String(cpuCores), String(memoryMB), String(diskGB),
         String(jitCacheMB), String(fpsLimit),
         String(enableNetwork), String(sshForwarding),
         String(enableGraphics), String(enableSharedFolder),
         String(dynamicResolution), String(integerScaling),
         resolution.rawValue, governorAggressiveness.rawValue,
         thermalLimit.rawValue, String(autoPauseEnabled),
         autoSnapshotMode.rawValue, String(autoSnapshotKeep),
         String(clipboardSync), mouseMode.rawValue,
         String(soundEnabled), String(idleSaverEnabled),
         String(idleTimeoutSec)].joined(separator: "|")
    }

    var matchesCurrentPreset: Bool {
        guard profile != .custom else { return true }
        var probe = self
        probe.apply(profile)
        return probe.presetSignature == presetSignature
    }

    /// Fields frozen into the QEMU command line / pre-start
    /// work at launch: changing them while the guest runs
    /// changes nothing until the next launch (app restart —
    /// one qemu_init per process). Everything else a profile
    /// owns (FPS, governor, thermal, clipboard, mouse,
    /// integer scaling, dynamic resolution, idle, auto-pause,
    /// auto-snapshot-on-stop) is read live. Profile name is
    /// excluded on purpose: a rename-only difference is not
    /// a pending change. VMController compares the saved
    /// config against the snapshot taken at launch so the UI
    /// never claims a profile is running when only its live
    /// half took effect.
    var launchBoundSignature: String {
        [String(cpuCores), String(memoryMB), String(diskGB),
         String(jitCacheMB), String(enableNetwork),
         String(sshForwarding), String(sshPort),
         String(vncPort), String(enableGraphics),
         graphicsMode.rawValue, resolution.rawValue,
         String(enableSharedFolder), String(soundEnabled),
         String(ghostMode), String(safeMode),
         String(allowNoJITLaunch)].joined(separator: "|")
    }

    func launchBoundDiffers(from other: VMConfig) -> Bool {
        launchBoundSignature != other.launchBoundSignature
    }

    /// One tap = the whole detailed setup below. Never touches
    /// hardware graphics, sound experiment stays off, safe mode
    /// and ghost mode are left as the user set them.
    mutating func apply(_ p: Profile) {
        profile = p
        // Contract above: the sound experiment stays off
        // under every named profile (custom keeps the
        // user's own setting). It used to only be a
        // comment — apply() never touched soundEnabled,
        // so a profile tap silently kept sound on.
        if p != .custom { soundEnabled = false }
        switch p {
        case .speed, .max:
            cpuCores = 4; memoryMB = 1536; diskGB = 8; jitCacheMB = 512
            fpsLimit = 0; resolution = .r1280; dynamicResolution = true
            integerScaling = false
            governorAggressiveness = .gentle; thermalLimit = .performance
            enableNetwork = true; sshForwarding = true
            enableGraphics = true; enableSharedFolder = true
            autoPauseEnabled = true; autoSnapshotMode = .off
            autoSnapshotKeep = 3; clipboardSync = true
            mouseMode = .touch
            idleSaverEnabled = true; idleTimeoutSec = 300
        case .balance, .dev:
            cpuCores = 2; memoryMB = 768; diskGB = 4; jitCacheMB = 256
            fpsLimit = 0; resolution = .r1280; dynamicResolution = true
            integerScaling = false
            governorAggressiveness = .balanced; thermalLimit = .balanced
            enableNetwork = true; sshForwarding = true
            enableGraphics = true; enableSharedFolder = true
            autoPauseEnabled = true; autoSnapshotMode = .off
            autoSnapshotKeep = 3; clipboardSync = true
            mouseMode = .touch
            idleSaverEnabled = true; idleTimeoutSec = 180
        case .battery:
            cpuCores = 2; memoryMB = 512; diskGB = 4; jitCacheMB = 128
            fpsLimit = 30; resolution = .r854; dynamicResolution = true
            integerScaling = false
            governorAggressiveness = .aggressive; thermalLimit = .cool
            enableNetwork = true; sshForwarding = true
            enableGraphics = true; enableSharedFolder = true
            autoPauseEnabled = true; autoSnapshotMode = .off
            autoSnapshotKeep = 3; clipboardSync = true
            mouseMode = .touch
            idleSaverEnabled = true; idleTimeoutSec = 60
        case .cold:
            cpuCores = 1; memoryMB = 512; diskGB = 4; jitCacheMB = 128
            fpsLimit = 20; resolution = .r854; dynamicResolution = true
            integerScaling = false
            governorAggressiveness = .aggressive; thermalLimit = .cool
            enableNetwork = true; sshForwarding = true
            enableGraphics = true; enableSharedFolder = true
            autoPauseEnabled = true; autoSnapshotMode = .off
            autoSnapshotKeep = 3; clipboardSync = true
            mouseMode = .touch
            idleSaverEnabled = true; idleTimeoutSec = 60
        case .games:
            cpuCores = 4; memoryMB = 1536; diskGB = 8; jitCacheMB = 512
            fpsLimit = 0; resolution = .r960; dynamicResolution = true
            integerScaling = false
            governorAggressiveness = .gentle; thermalLimit = .balanced
            enableNetwork = true; sshForwarding = true
            enableGraphics = true; enableSharedFolder = true
            autoPauseEnabled = true; autoSnapshotMode = .off
            autoSnapshotKeep = 3; clipboardSync = true
            mouseMode = .touch
            idleSaverEnabled = true; idleTimeoutSec = 300
        case .server:
            cpuCores = 2; memoryMB = 512; diskGB = 8; jitCacheMB = 128
            fpsLimit = 30; resolution = .r854; dynamicResolution = false
            integerScaling = false
            governorAggressiveness = .balanced; thermalLimit = .balanced
            enableNetwork = true; sshForwarding = true
            enableGraphics = false; enableSharedFolder = false
            autoPauseEnabled = false; autoSnapshotMode = .off
            autoSnapshotKeep = 3; clipboardSync = true
            mouseMode = .touch
            idleSaverEnabled = true; idleTimeoutSec = 60
        case .school:
            cpuCores = 2; memoryMB = 512; diskGB = 2; jitCacheMB = 128
            fpsLimit = 0; resolution = .r1280; dynamicResolution = true
            integerScaling = false
            governorAggressiveness = .balanced; thermalLimit = .balanced
            enableNetwork = true; sshForwarding = true
            enableGraphics = true; enableSharedFolder = true
            autoPauseEnabled = true; autoSnapshotMode = .off
            autoSnapshotKeep = 3; clipboardSync = true
            mouseMode = .touch
            idleSaverEnabled = true; idleTimeoutSec = 180
        case .custom:
            break // detailed settings stay exactly as the user left them
        }
    }
}

/// Exportable profile file (share sheet / Files): the whole wide
/// setup as small JSON, importable on another device. Versioned
/// and kind-tagged so a random JSON cannot be applied by mistake;
/// a bare VMConfig JSON is also accepted on import.
struct ProfileExport: Codable {
    var kind: String = "linovavm-profile"
    var version: Int = 1
    var name: String
    var exportedAt: Date
    var config: VMConfig
}

enum VMState: String {
    case stopped = "Остановлена"
    case downloading = "Скачивание Alpine"
    case booting = "Загрузка"
    case running = "Работает"
    case error = "Ошибка"
    case waitingJIT = "Ожидание JIT"
}

/// Snapshot slot (STEAL top-5, no-name VM apps): preview thumbnail,
/// lock against accidental deletion, profile/size metadata and
/// auto-backup flag. All new fields decodeIfPresent so snapshots
/// saved by older builds keep loading.
struct Snapshot: Identifiable, Codable {
    var id = UUID()
    var name: String
    var date: Date
    var fileName: String
    var locked: Bool = false
    var previewFileName: String? = nil
    var diskBytes: Int64 = 0
    var profileName: String = ""
    /// Created automatically before a restore; pruned to the
    /// newest few so safety copies never pile up.
    var autoBackup: Bool = false
    /// Sampled CRC32C fingerprint (start/middle/end windows +
    /// size), checked before a restore replaces the live disk.
    /// A full-disk hash would defeat the instant APFS clone;
    /// sampling catches truncation and gross corruption fast.
    /// nil for snapshots saved by older builds (size-only check).
    var fingerprint: UInt32? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, date, fileName, locked, previewFileName
        case diskBytes, profileName, autoBackup, fingerprint
    }

    init(name: String, date: Date, fileName: String,
         locked: Bool = false, previewFileName: String? = nil,
         diskBytes: Int64 = 0, profileName: String = "",
         autoBackup: Bool = false, fingerprint: UInt32? = nil) {
        self.name = name
        self.date = date
        self.fileName = fileName
        self.locked = locked
        self.previewFileName = previewFileName
        self.diskBytes = diskBytes
        self.profileName = profileName
        self.autoBackup = autoBackup
        self.fingerprint = fingerprint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        date = try c.decode(Date.self, forKey: .date)
        fileName = try c.decode(String.self, forKey: .fileName)
        locked = try c.decodeIfPresent(Bool.self, forKey: .locked) ?? false
        previewFileName = try c.decodeIfPresent(String.self, forKey: .previewFileName)
        diskBytes = try c.decodeIfPresent(Int64.self, forKey: .diskBytes) ?? 0
        profileName = try c.decodeIfPresent(String.self, forKey: .profileName) ?? ""
        autoBackup = try c.decodeIfPresent(Bool.self, forKey: .autoBackup) ?? false
        fingerprint = try c.decodeIfPresent(UInt32.self, forKey: .fingerprint)
    }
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
        case .codeServer: return "code-server · Safari на iPhone"
        case .ssh: return "openssh"
        case .office: return "libreoffice"
        case .media: return "ffmpeg, imagemagick, звук PipeWire"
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
        "CH=edge; case $(cat /etc/alpine-release) in *_alpha*|*_beta*|*_rc*) ;; *) CH=v$(cut -d. -f1,2 /etc/alpine-release);; esac; grep -q community /etc/apk/repositories || { echo https://dl-cdn.alpinelinux.org/alpine/$CH/community >> /etc/apk/repositories; apk update; }; "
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
            // Reachable or it did not happen: the old line
            // bound guest 127.0.0.1:8080 with no hostfwd —
            // slirp forwards to the guest address, never
            // to guest loopback, so VS Code in the browser
            // could not be opened from the iPhone at all,
            // and the background spawn made rc=0 even when
            // code-server died instantly. Now: bind
            // 0.0.0.0:8080 (guest is NAT-isolated; the
            // only door is Engine's loopback hostfwd),
            // run as gasan (root run warns and owns the
            // config), persist an /etc/local.d autostart
            // so it survives reboot (lbu saves /etc; the
            // local service is already enabled by
            // SetupScript), and judge by the guest itself:
            // busybox wget must get an answer within 45 s
            // (node under TCI starts slowly) or the preset
            // rc is honestly non-zero. Already listening
            // (reinstall) is success without a second copy.
            return "apk add code-server && mkdir -p /etc/local.d && printf '%s\\n' '#!/bin/sh' 'runuser -u gasan -- env HOME=/home/gasan code-server --bind-addr 0.0.0.0:8080 --auth none >/tmp/code-server.log 2>&1 &' > /etc/local.d/code-server.start && chmod +x /etc/local.d/code-server.start && { rc-update add local default >/dev/null 2>&1; if wget -q -O /dev/null http://127.0.0.1:8080/ 2>/dev/null; then echo '[code-server уже' 'работает]'; else echo '[code-server запускается, жду ответа гостя…]'; runuser -u gasan -- env HOME=/home/gasan code-server --bind-addr 0.0.0.0:8080 --auth none >/tmp/code-server.log 2>&1 & __cs=0; __n=0; while [ $__n -lt 45 ]; do sleep 1; if wget -q -O /dev/null http://127.0.0.1:8080/ 2>/dev/null; then __cs=1; break; fi; __n=$((__n+1)); done; if [ $__cs -eq 1 ]; then echo '[code-server' 'запущен и отвечает]'; else echo '[code-server НЕ' 'запустился: смотри /tmp/code-server.log в госте]'; false; fi; fi; }"
        case .ssh:
            return "apk add openssh && rc-update add sshd && rc-service sshd start"
        case .office:
            return "apk add libreoffice"
        case .media:
            // PipeWire drop-in: fixed 48 kHz (host native rate,
            // no resampling) and quantum 256 frames (~5 ms)
            // instead of the default 1024 (~21 ms) — the guest
            // period is part of the latency budget (docs/AUDIO.md).
            return "apk add ffmpeg imagemagick alsa-utils pipewire pipewire-alsa pipewire-pulse wireplumber && mkdir -p /home/gasan/.config/autostart /home/gasan/.config/pipewire/pipewire.conf.d && printf '%s\\n' 'context.properties = { default.clock.rate = 48000 default.clock.quantum = 256 default.clock.min-quantum = 128 default.clock.max-quantum = 512 }' > /home/gasan/.config/pipewire/pipewire.conf.d/10-linovavm.conf && printf '%s\\n' '[Desktop Entry]' 'Type=Application' 'Name=PipeWire' 'Exec=sh -c \"pipewire & wireplumber & pipewire-pulse &\"' > /home/gasan/.config/autostart/pipewire.desktop && chown -R gasan:gasan /home/gasan/.config/autostart /home/gasan/.config/pipewire"
        case .games:
            return "apk add mesa-dri-gallium mesa-vulkan-swrast retroarch supertuxkart"
        case .games3D:
            // Honest software-3D stack for Alpine aarch64: Mesa
            // llvmpipe (OpenGL) + Lavapipe/swrast (Vulkan), native
            // voxel/FPS-class games, and a launcher that pins the
            // software renderer, 4 llvmpipe threads and no vsync.
            // No Box64/FEX/Wine: Alpine aarch64 has no such packages
            // and Box64 does not support musl hosts (see docs/BOOST.md).
            // Launchers pin the renderer explicitly: software
            // (llvmpipe), VirGL OpenGL, Venus Vulkan, plus a
            // one-command renderer check. vblank/immediate
            // present: the host governor already caps FPS, a
            // second vsync in the guest only adds latency.
            return "apk add mesa-dri-gallium mesa-vulkan-swrast mesa-vulkan-virtio mesa-utils vulkan-tools minetest supertuxkart && printf '%s\\n' '#!/bin/sh' 'export LIBGL_ALWAYS_SOFTWARE=1' 'export GALLIUM_DRIVER=llvmpipe' 'export LP_NUM_THREADS=4' 'export vblank_mode=0' 'exec \"$@\"' > /usr/local/bin/alpine-game3d && printf '%s\\n' '#!/bin/sh' 'unset LIBGL_ALWAYS_SOFTWARE' 'export GALLIUM_DRIVER=virgl' 'export vblank_mode=0' 'exec \"$@\"' > /usr/local/bin/alpine-gpu3d && printf '%s\\n' '#!/bin/sh' 'unset LIBGL_ALWAYS_SOFTWARE' 'export GALLIUM_DRIVER=zink' 'export MESA_VK_WSI_PRESENT_MODE=immediate' 'export vblank_mode=0' 'exec \"$@\"' > /usr/local/bin/alpine-venus3d && printf '%s\\n' '#!/bin/sh' 'echo OpenGL:' 'alpine-gpu3d glxinfo -B 2>/dev/null | grep -i renderer || echo glxinfo недоступен' 'echo Vulkan:' 'vulkaninfo --summary 2>/dev/null | grep -i deviceName || echo vulkaninfo недоступен' > /usr/local/bin/alpine-gpu-check && chmod +x /usr/local/bin/alpine-game3d /usr/local/bin/alpine-gpu3d /usr/local/bin/alpine-venus3d /usr/local/bin/alpine-gpu-check && echo 'Игры: alpine-gpu3d minetest | alpine-venus3d <vulkan-игра> | alpine-game3d supertuxkart' && echo 'Проверка рендера: alpine-gpu-check'"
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
        case .codeServer: return .init(packages: "code-server и зависимости; откроется в Safari на этом iPhone, сам стартует после перезагрузки Linux", sizeMB: 300, minutesJIT: 3, minutesNoJIT: 11)
        case .ssh: return .init(packages: "openssh", sizeMB: 15, minutesJIT: 1, minutesNoJIT: 2)
        case .office: return .init(packages: "libreoffice и зависимости", sizeMB: 700, minutesJIT: 6, minutesNoJIT: 25)
        case .media: return .init(packages: "ffmpeg, imagemagick", sizeMB: 180, minutesJIT: 2, minutesNoJIT: 7)
        case .games: return .init(packages: "mesa, retroarch, supertuxkart", sizeMB: 450, minutesJIT: 4, minutesNoJIT: 16)
        case .games3D: return .init(packages: "mesa llvmpipe/Lavapipe + Venus (mesa-vulkan-virtio), mesa-utils, vulkan-tools, minetest, supertuxkart", sizeMB: 700, minutesJIT: 6, minutesNoJIT: 24)
        }
    }
}
