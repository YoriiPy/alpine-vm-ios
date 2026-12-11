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

    static func decide(userLimit: Int) -> Decision {
        // Explicit user choice (30/60/unlimited) is never overridden.
        if userLimit > 0 {
            return Decision(fpsCap: userLimit, reason: "лимит задан вручную")
        }
        let thermal = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let battery = UIDevice.current.batteryLevel  // -1 if unknown
        let charging = UIDevice.current.batteryState == .charging
            || UIDevice.current.batteryState == .full

        // Heat first: protecting the CPU clock protects the JIT,
        // which is worth more than presentation frames.
        switch thermal {
        case .critical:
            return Decision(fpsCap: 10, reason: "устройство перегрето, бережём CPU для JIT")
        case .serious:
            return Decision(fpsCap: 20, reason: "устройство горячее, снижаем FPS")
        case .fair:
            // Sustained-performance tier: shaving presentation before
            // the thermal wall keeps CPU clocks (and JIT speed) up
            // for the whole session instead of a fast minute then
            // throttling. Perf/watt beats peak FPS.
            return Decision(fpsCap: 45, reason: "тёплое устройство, держим sustained-скорость без троттлинга")
        default:
            break
        }
        if lowPower {
            return Decision(fpsCap: 20, reason: "режим энергосбережения")
        }
        if !charging, battery >= 0, battery < 0.15 {
            return Decision(fpsCap: 20, reason: "батарея ниже 15%")
        }
        if !JITManager.isAvailable {
            // Without JIT the guest is interpreted; presenting at
            // 60 fps only burns battery re-showing stale frames.
            return Decision(fpsCap: 30, reason: "без JIT гость не даёт 60 кадров")
        }
        return Decision(fpsCap: 60, reason: "JIT включён, устройство холодное")
    }

    /// Profile recommendation from the same signals, shown in
    /// onboarding/settings. Advice only — never applied silently.
    static func recommendedProfile() -> (profile: Profile, reason: String) {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
            return (.school, "устройство горячее — лёгкий профиль")
        }
        if !JITManager.isAvailable {
            return (.school, "без JIT тяжёлые профили будут тормозить")
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return (.school, "режим энергосбережения")
        }
        return (.dev, "JIT включён, устройство в норме")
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
            c.cpuOverride = 1; c.jitCacheOverrideMB = 128
            c.displayOverrideWidth = 854; c.displayOverrideHeight = 480
            return (c, "перегрев: 1 ядро, кэш JIT 128 МБ, 854×480 — холод важнее пика")
        }
        if thermal == .serious || lowPower || (!charging && battery >= 0 && battery < 0.15) {
            c.cpuOverride = 2; c.jitCacheOverrideMB = 256
            c.displayOverrideWidth = 960; c.displayOverrideHeight = 540
            return (c, "тепло/батарея: до 2 ядер, кэш JIT до 256 МБ, 960×540 — sustained без троттлинга")
        }
        if !JITManager.isAvailable {
            // Interpreter: extra vCPUs mostly burn heat, and the TB
            // code cache is barely used without JIT code generation.
            c.cpuOverride = 2; c.jitCacheOverrideMB = 128
            return (c, "без JIT: до 2 ядер и кэш 128 МБ — меньше тепла впустую")
        }
        if thermal == .fair {
            return (c, "тёплое устройство: профиль целиком, FPS-кап 45 до троттлинга")
        }
        return (c, "холодно и JIT включён: полный профиль")
    }
}
