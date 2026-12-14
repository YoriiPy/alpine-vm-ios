import Foundation
import UIKit

/// COMBO "Adaptive governor": JIT status × thermal state × battery
/// × Low Power Mode → one effective FPS cap.
///
/// The compromise it resolves: a fixed 60 fps cap is wasteful
/// without JIT (the guest cannot produce 60 real frames, the host
/// just wakes up to re-present), dangerous when the phone is hot
/// (thermal throttling then cuts CPU for everything, including the
/// JIT), and rude on a dying battery. A fixed 30 fps cap wastes a
/// cool, plugged-in, JIT-enabled phone. So the cap is computed
/// from the device state instead of being a constant, and the
/// user's explicit setting always wins over the governor.
enum DeviceGovernor {
    struct Decision: Equatable {
        var fpsCap: Int
        var reason: String
    }

    /// Wide-settings governor: aggressiveness scales every cap,
    /// the thermal limit shifts which thermal state starts cuts.
    /// Gentle+performance (speed profile) tolerates heat for FPS;
    /// aggressive+cool (battery/cold profiles) cuts early and hard.
    /// Critical heat is always respected — no setting cooks the phone.
    static func decide(userLimit: Int, config: VMConfig,
                       engineMode: EngineMode? = nil) -> Decision {
        let thermal = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let battery = UIDevice.current.batteryLevel  // -1 if unknown
        let charging = UIDevice.current.batteryState == .charging
            || UIDevice.current.batteryState == .full

        // Heat first: protecting the CPU clock protects the JIT,
        // which is worth more than presentation frames. Severity
        // 0 nominal … 3 critical, shifted by the thermal limit:
        // cool reacts one step earlier, performance one later
        // (critical itself is never shifted away).
        let severity = thermalSeverity(thermal, limit: config.thermalLimit)
        // ⚡ FPS priority: pacing target wins over thermal
        // (below critical), low-power, TCI and AutoPilot
        // caps. Critical heat is the safe limit — no
        // setting cooks the phone for frames.
        if config.fpsPriority {
            if severity >= 3 {
                return Decision(fpsCap: 15,
                    reason: "приоритет FPS уступает критическому перегреву")
            }
            return Decision(fpsCap: config.fpsTarget,
                reason: "приоритет FPS: цель \(config.fpsTarget), реальный FPS гостя честно ниже в TCI")
        }
        let caps: [Int]
        switch config.governorAggressiveness {
        case .gentle: caps = [60, 60, 30, 15]
        case .balanced: caps = [60, 45, 20, 10]
        case .aggressive: caps = [45, 30, 15, 5]
        }
        // Every cap applies at once (min), never early-return
        // past the others: warm TCI must not present faster
        // than cold TCI, and a profile-pinned limit must not
        // bypass low-power/TCI caps. Critical heat included.
        var cap = caps[severity]
        var reason = severity > 0
            ? ["", "тёплое устройство, держим sustained-скорость без троттлинга",
               "устройство горячее, снижаем FPS",
               "устройство перегрето, бережём CPU для JIT"][severity]
            : "JIT включён, устройство холодное"
        if userLimit > 0, severity < 3, userLimit < cap {
            cap = userLimit
            reason = "лимит задан вручную"
        }
        let saverCap = config.governorAggressiveness == .aggressive ? 15
            : config.governorAggressiveness == .gentle ? 30 : 20
        if (lowPower || (!charging && battery >= 0 && battery < 0.15)),
           saverCap < cap {
            cap = saverCap
            reason = lowPower ? "режим энергосбережения"
                              : "батарея ниже 15%"
        }
        if engineMode == .tci || !JITManager.isAvailable {
            // Interpreted guest: frames yield cores to TCI.
            let tciCap = config.governorAggressiveness == .gentle ? 30
                : config.governorAggressiveness == .aggressive ? 15 : 20
            if tciCap < cap {
                cap = tciCap
                reason = "без JIT: кадры уступают ядра интерпретатору"
            }
        }
        return Decision(fpsCap: cap, reason: reason)
    }

    /// Profile recommendation from the same signals, shown in
    /// onboarding/settings. Advice only — never applied silently.
    static func recommendedProfile() -> (profile: Profile, reason: String) {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
            return (.cold, "устройство горячее — холодный профиль")
        }
        if !JITManager.isAvailable {
            return (.cold, "без JIT тяжёлые профили будут тормозить")
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return (.school, "режим энергосбережения")
        }
        return (.balance, "JIT включён, устройство в норме")
    }
}


extension DeviceGovernor {
    /// Thermal launch plan: sustained performance per watt, decided
    /// once at start (vCPU count, TB cache and resolution cannot
    /// change live without rebooting the guest). Cold + JIT = the
    /// full chosen profile untouched. Hot / low-power / no-JIT =
    /// fewer vCPUs (each is a host thread burning heat), smaller
    /// code cache (less memory pressure), lower resolution (guest
    /// renders fewer pixels in software). The plan only ever
    /// shrinks the profile, never grows it, and the reason is
    /// shown to the user — no silent downgrade.
    static func launchPlan(_ config: VMConfig) -> (config: VMConfig, reason: String) {
        var c = config
        let thermal = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let battery = UIDevice.current.batteryLevel
        let charging = UIDevice.current.batteryState == .charging
            || UIDevice.current.batteryState == .full

        if thermal == .critical {
            c.cpuOverride = 1; c.jitCacheOverrideMB = 32
            shrinkDisplay(&c, toWidth: 854, height: 480)
            return (c, "перегрев: 1 ядро, кэш JIT 32 МБ, 854×480 — холод важнее пика")
        }
        // Thermal limit: cool shrinks already when merely warm,
        // performance tolerates serious heat at the fair tier.
        let shrinkHard = thermal == .serious
            && config.thermalLimit != .performance
        let shrinkWarm = thermal == .fair
            && (config.thermalLimit == .cool
                || config.governorAggressiveness == .aggressive)
        if shrinkHard || shrinkWarm || lowPower || (!charging && battery >= 0 && battery < 0.15) {
            c.cpuOverride = 2
            c.jitCacheOverrideMB = 32
            shrinkDisplay(&c, toWidth: 960, height: 540)
            return (c, "тепло/батарея: до 2 ядер, кэш JIT 32 МБ, 960×540 — sustained без троттлинга")
        }
        if !JITManager.isAvailable {
            // Interpreter: extra vCPUs mostly burn heat, and the TB
            // code cache is barely used without JIT code generation.
            c.cpuOverride = 2; c.jitCacheOverrideMB = 32
            return (c, "без JIT: до 2 ядер и кэш 128 МБ — меньше тепла впустую")
        }
        if c.graphicsMode.isHardware, thermal == .fair || thermal == .serious {
            // GPU games: fill-rate and command traffic scale
            // with pixels, and the phone is already warm.
            // 854x480 sustained beats 960x540 throttled.
            shrinkDisplay(&c, toWidth: 854, height: 480)
            return (c, "GPU и тепло: разрешение до 854×480 — sustained FPS важнее пика")
        }
        if thermal == .fair || thermal == .serious {
            return (c, "тепло в пределах лимита профиля: ресурсы целиком, FPS режет губернатор")
        }
        return (c, "холодно и JIT включён: полный профиль")
    }

    /// The plan only ever shrinks: a battery/cold/server profile
    /// already at 854x480 (or a manual 640x360) must not be
    /// *raised* to the thermal tier's 960x540.
    private static func shrinkDisplay(_ c: inout VMConfig,
                                      toWidth w: Int, height h: Int) {
        if c.displayWidth > w {
            c.displayOverrideWidth = w
            c.displayOverrideHeight = h
        }
    }
}


extension DeviceGovernor {
    /// BOOST dynamic resolution ladder (16:9). Software-rendered
    /// guest graphics cost scales with pixels, so trading pixels
    /// for frame rate is the cheapest FPS there is: 960x540 is
    /// 44% fewer pixels than 1280x720, 854x480 is 56% fewer.
    static let resolutionLadder: [(w: Int, h: Int)] = [
        (1920, 1080), (1280, 720), (1152, 648), (960, 540),
        (854, 480), (640, 360),
    ]

    /// One step decision from measured presentation FPS.
    /// Returns -1 (step down), +1 (step up) or 0 (hold).
    /// Hysteresis lives in the caller (consecutive samples +
    /// cooldown); this is the pure threshold logic.
    ///
    /// Static-desktop guard: a still XFCE desktop presents almost
    /// no frames, which is NOT load. Only a guest that is actively
    /// producing frames (>= 8 fps) yet missing the cap counts as
    /// struggling; near-zero FPS never steps down.
    static func resolutionStep(measuredFPS: Double, fpsCap: Int,
                               thermal: ProcessInfo.ThermalState) -> Int {
        guard fpsCap > 0, measuredFPS >= 8 else { return 0 }
        // Presentation cannot exceed the display refresh: a
        // manual 120/240 ("без лимита") cap is not a target the
        // guest can hit, and comparing against it would step
        // the resolution down to the ladder floor every session.
        let target = Double(min(fpsCap, 60))
        if measuredFPS < target * 0.7 { return -1 }
        // Step back up only with real headroom and a cool device:
        // raising pixels into a hot phone re-enters throttling.
        if measuredFPS >= target * 0.95,
           thermal == .nominal || thermal == .fair {
            return 1
        }
        return 0
    }

    /// Ladder index nearest to (not above) a launch resolution,
    /// so dynamic steps never exceed the profile/thermal plan.
    static func ladderIndex(maxWidth: Int) -> Int {
        resolutionLadder.firstIndex { $0.w <= maxWidth }
            ?? resolutionLadder.count - 1
    }
}


extension DeviceGovernor {
    /// COMBO #14 guest thermal ladder. The FPS governor above
    /// only cuts presentation, but the heat comes from the vCPU
    /// threads (TCG+JIT), not from Metal. The ladder cuts the
    /// guest's own background work instead, in steps:
    ///   step 2 (serious):  background cgroup capped at 50% of
    ///                      one core, QMP cpu-throttle 30%
    ///   step 3 (critical): background cgroup 25%, throttle 60%
    /// The interactive XFCE session is never cgroup-capped —
    /// lag exactly where the user looks would be worse than the
    /// heat. cpu-throttle does hit every vCPU evenly, so it only
    /// starts at serious. Pausing the guest at critical stays a
    /// user button (COMBO #15/#16: nothing silent).
    ///
    /// Severity 0 nominal … 3 critical, shifted by the thermal
    /// limit exactly like the FPS governor: cool reacts one step
    /// earlier, performance one later, critical is never
    /// shifted away.
    static func thermalSeverity(_ thermal: ProcessInfo.ThermalState,
                                limit: ThermalLimit) -> Int {
        var severity: Int
        switch thermal {
        case .critical: severity = 3
        case .serious: severity = 2
        case .fair: severity = 1
        default: severity = 0
        }
        if severity < 3 {
            switch limit {
            case .cool: severity = min(2, severity + (severity > 0 ? 1 : 0))
            case .balanced: break
            case .performance: severity = max(0, severity - 1)
            }
        }
        return severity
    }

    struct LadderPlan: Equatable {
        /// cpu.max quota for the guest background cgroup, percent
        /// of one core; nil = unlimited ("max").
        var backgroundQuotaPercent: Int?
        /// QMP cpu-throttle percentage (0 = off). Best-effort:
        /// a trimmed engine build may not carry the command, the
        /// QMP error is drained and the cgroup step still applies.
        var cpuThrottlePercent: Int
        var label: String
    }

    static func ladderPlan(step: Int) -> LadderPlan {
        switch step {
        case 3:
            return LadderPlan(backgroundQuotaPercent: 25,
                              cpuThrottlePercent: 60,
                              label: "🌡️ Перегрев: фон гостя ограничен сильно, пауза — кнопкой выше")
        case 2:
            return LadderPlan(backgroundQuotaPercent: 50,
                              cpuThrottlePercent: 30,
                              label: "🌡️ Тепло: фон гостя ограничен")
        default:
            return LadderPlan(backgroundQuotaPercent: nil,
                              cpuThrottlePercent: 0, label: "")
        }
    }

    /// Hysteresis: stepping UP is instant (heat is already
    /// here), stepping DOWN needs 60 s continuously cooler —
    /// thermalState oscillates on the boundary and flapping
    /// guest services/cgroups every few seconds is worse than
    /// holding a step one extra minute. `coolerSince` is when
    /// the severity first dropped below the held step (nil =
    /// not cooler); the caller owns that timestamp and re-asks
    /// after the hold expires.
    static func ladderStep(severity: Int, heldStep: Int,
                           coolerSince: Date?, now: Date) -> Int {
        if severity >= heldStep { return severity }
        guard let coolerSince,
              now.timeIntervalSince(coolerSince) >= 60 else {
            return heldStep
        }
        return severity
    }

    /// One serial line that (idempotently) creates the
    /// background cgroup, moves whitelist services into it and
    /// sets the quota. Short 20 ms period: with the default
    /// 100 ms the quota burns out early and background work
    /// stalls for the rest of the period in visible lumps.
    /// Every step is best-effort (2>/dev/null): a guest without
    /// cgroup2/cpu controller echoes the marker with an empty
    /// readback, which the host treats as NOT landed.
    /// Interactive session untouched.
    static func ladderGuestCommand(step: Int) -> String {
        let plan = ladderPlan(step: step)
        let quota: String
        if let percent = plan.backgroundQuotaPercent {
            // percent of one core over a 20 ms period, in µs.
            quota = "\(percent * 200) 20000"
        } else {
            quota = "max"
        }
        return "mkdir -p /sys/fs/cgroup/linova-bg 2>/dev/null; "
            + "echo +cpu > /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null; "
            + "for s in apk cron crond avahi-daemon bluetoothd cupsd; do "
            + "for p in $(pidof $s 2>/dev/null); do "
            + "echo $p > /sys/fs/cgroup/linova-bg/cgroup.procs 2>/dev/null; "
            + "done; done; "
            + "echo '\(quota)' > /sys/fs/cgroup/linova-bg/cpu.max 2>/dev/null; "
            // Readback receipt, echo-proof: the typed line
            // contains linova-thermal-""N, never the marker,
            // and the marker carries cpu.max as the guest
            // actually holds it — a bare echo proved only
            // that a shell ran, not that the cap landed
            // (every write above is 2>/dev/null).
            + "echo linova-thermal-\"\"\(step) \"$(cat /sys/fs/cgroup/linova-bg/cpu.max 2>/dev/null)\"\n"
    }

    /// cpu.max content the receipt must carry for a step:
    /// "10000 20000" (50%), "5000 20000" (25%), "max".
    static func ladderQuotaText(step: Int) -> String {
        guard let percent = ladderPlan(step: step)
            .backgroundQuotaPercent else { return "max" }
        return "\(percent * 200) 20000"
    }
}
