import Foundation
import UIKit

/// 🤖 Auto mode: a LOCAL on-device decision model on top of the
/// governor. Honest naming: this is not a neural network and
/// there is no cloud — it is a small weighted scoring model
/// (load score 0…100 from measured FPS vs cap, thermal severity,
/// battery/charging, Low Power, JIT vs TCI, input recency)
/// whose weights encode the same trade-offs the governor and
/// the thermal ladder already make by hand. It runs every 5 s
/// in-process, costs nothing measurable, and picks:
///   • performance tier (Экономия / Баланс / Производительность)
///   • presentation FPS cap (never above the governor/manual
///     ceiling — heat and an explicit user limit still win)
///   • guest resolution target on the dynamic ladder
///   • launch resources (cores/RAM/resolution ceiling), applied
///     before safe-mode / crash-ladder / TCI plans so every
///     safety shrink still wins over the model.
/// 1.4.9: learns on-device (tabular Q + UCB in LocalAI),
/// forecasts FPS trend, guards anomalies, and explores
/// unpredictably inside the safe zone only.
/// Hysteresis lives in VMController (tier changes need two
/// consecutive ticks, resolution keeps its streaks/cooldown);
/// this file is the pure scoring logic.
enum AutoPilot {
    enum Tier: String, Equatable {
        case eco = "Экономия"
        case balance = "Баланс"
        case performance = "Производительность"
        var icon: String {
            switch self {
            case .eco: return "🍃"
            case .balance: return "⚖️"
            case .performance: return "🚀"
            }
        }
    }

    struct Signals {
        var measuredFPS: Double
        /// Governor/manual ceiling for this moment.
        var fpsCeiling: Int
        var thermalSeverity: Int  // 0 nominal … 3 critical
        var battery: Double       // -1 unknown
        var charging: Bool
        var lowPower: Bool
        var engineMode: EngineMode
        var idleSeconds: Double
    }

    struct Decision: Equatable {
        var tier: Tier
        var fpsCap: Int
        /// Steps down the resolution ladder from the launch
        /// ceiling (0 = full launch resolution).
        var resolutionDrop: Int
        var loadScore: Int
        var reason: String
    }

    /// Context bucket for learning: engine × heat × power.
    /// Coarse on purpose — a phone sees few thousand ticks,
    /// fine buckets would never accumulate visits.
    static func stateKey(_ s: Signals) -> String {
        let power = s.charging ? "chg"
            : (s.battery >= 0 && s.battery < 0.35 ? "low" : "ok")
        return "\(s.engineMode.rawValue).t\(min(3, max(0, s.thermalSeverity))).\(power)"
    }

    /// Full decision: base scoring model, then learned
    /// Q-values, trend forecast, anomaly guard and bounded
    /// exploration. Safety order is absolute: critical heat,
    /// dying battery, Low Power and idle return the base
    /// decision untouched — learning/exploration only ever
    /// operate inside the safe zone the governor allows,
    /// never above its ceiling.
    private struct Applied {
        var state: String
        var tier: Tier
        var fpsCap: Int
        var resolutionDrop: Int
        var at: Date
        var engineMode: EngineMode
    }
    private static var lastApplied: Applied?
    private static var lastExploreAt = Date.distantPast
    private static var exploreCount = 0

    static func noteApplied(tier: Tier, fpsCap: Int,
                            resolutionDrop: Int,
                            signals: Signals) {
        lastApplied = Applied(state: stateKey(signals), tier: tier,
                              fpsCap: fpsCap,
                              resolutionDrop: resolutionDrop,
                              at: Date(),
                              engineMode: signals.engineMode)
    }

    static func decide(_ raw: Signals) -> Decision {
        var s = raw
        if !s.measuredFPS.isFinite { s.measuredFPS = 0 }
        s.measuredFPS = min(240, max(0, s.measuredFPS))
        if !s.battery.isFinite { s.battery = -1 }
        if !s.idleSeconds.isFinite { s.idleSeconds = 0 }
        s.thermalSeverity = min(3, max(0, s.thermalSeverity))
        var d = baseDecide(s)
        let state = stateKey(s)
        learnFromOutcome(s, state: state)
        let safeZone = s.thermalSeverity <= 1 && !s.lowPower
            && (s.charging || s.battery >= 0.35)
            && d.tier != .eco
        // Trend forecast: FPS falling fast (fast EMA below
        // slow) → shed a resolution step BEFORE frames tank.
        let fpsKey = "autopilot.fps.\(s.engineMode.rawValue)"
        let fpsTrend = s.measuredFPS >= 2 && s.idleSeconds <= 60
            ? LocalAI.trend(fpsKey, sample: s.measuredFPS) : 0
        if safeZone, s.measuredFPS >= 8, fpsTrend < -6,
           d.resolutionDrop < 2 {
            d.resolutionDrop += 1
            d.reason += " · FPS падает, заранее меньше пикселей"
        }
        // Anomaly guard: FPS far below its own history is a
        // guest stall, not normal load — step down a tier.
        let z = s.measuredFPS >= 2 && s.idleSeconds <= 60
            ? LocalAI.anomalyZ(fpsKey, sample: s.measuredFPS) : 0
        if safeZone, z < -2.5, d.tier == .performance {
            d.tier = .balance
            d.reason += " · аномальный провал FPS"
        }
        guard safeZone else { return d }
        // Learned preference: if history strongly favours a
        // different tier in this exact context, follow it.
        // Learned override stays in safe tiers; eco is a
        // safety decision, not an exploration result.
        let tiers: [Tier] = [.balance, .performance]
        let scores = tiers.map {
            LocalAI.ucbScore(state: state, action: $0.rawValue)
        }
        let best = scores.indices.max { scores[$0] < scores[$1] } ?? 1
        let visits = tiers.reduce(0) {
            $0 + LocalAI.visits(state: state, action: $1.rawValue)
        }
        let minVisits = tiers.map {
            LocalAI.visits(state: state, action: $0.rawValue)
        }.min() ?? 0
        if visits >= 20, minVisits >= 5, tiers[best] != d.tier,
           scores[best] > (scores[tiers.firstIndex(of: d.tier) ?? 1] + 0.25) {
            d.tier = tiers[best]
            if d.tier == .performance {
                d.fpsCap = max(d.fpsCap,
                               max(10, min(s.fpsCeiling, 60)))
                d.resolutionDrop = 0
            }
            d.reason += " · история устройства за \(d.tier.rawValue)"
        } else if Date().timeIntervalSince(lastExploreAt) > 60,
                  exploreCount < 20,
                  s.measuredFPS >= 8,
                  LocalAI.shouldExplore(state: state) {
            // 🎲 Bounded unpredictability: softmax over UCB
            // scores of SAFE tiers only (balance/performance),
            // FPS jitter ±5 inside the ceiling, resolution
            // drop 0…1. Discovers better settings as guest,
            // heat and network drift; cannot break safety.
            let safeTiers: [Tier] = [.balance, .performance]
            let safeScores = safeTiers.map {
                LocalAI.ucbScore(state: state, action: $0.rawValue)
            }
            d.tier = safeTiers[LocalAI.softmaxPick(scores: safeScores)]
            let ceiling = max(5, min(s.fpsCeiling, 60))
            let jitter = [-5, 0, 0, 5][Int.random(in: 0..<4)]
            d.fpsCap = max(10, min(ceiling, d.fpsCap + jitter))
            lastExploreAt = Date()
            exploreCount += 1
            d.reason += " · 🎲 исследование (безопасно)"
        }
        return d
    }

    /// Reward only the action actually applied in this
    /// process/session, once, shortly after application.
    /// Persisted lastTier across sessions taught the model
    /// from unrelated FPS/heat.
    private static func learnFromOutcome(_ s: Signals,
                                         state: String) {
        guard let applied = lastApplied else { return }
        lastApplied = nil
        guard applied.engineMode == s.engineMode,
              Date().timeIntervalSince(applied.at) < 30,
              s.measuredFPS >= 8 else { return }
        let ceiling = max(5, min(applied.fpsCap, 60))
        let delivered = min(1.0, s.measuredFPS / Double(ceiling))
        var reward = delivered
        reward -= Double(s.thermalSeverity) * 0.18
        if s.lowPower { reward -= 0.25 }
        if !s.charging, s.battery >= 0, s.battery < 0.15 {
            reward -= 0.3
        }
        if s.engineMode == .tci { reward -= 0.05 }
        reward -= Double(applied.resolutionDrop) * 0.05
        LocalAI.recordReward(state: applied.state,
                             action: applied.tier.rawValue,
                             reward: reward)
        _ = state
    }

    private static func baseDecide(_ s: Signals) -> Decision {
        let ceiling = max(5, min(s.fpsCeiling, 60))
        // Static desktop guard (same as dynamic resolution):
        // near-zero FPS is an idle XFCE, not load. Only a guest
        // actively producing frames yet missing the cap counts
        // as struggling.
        let active = s.measuredFPS >= 8
        let ratio = active ? min(1.2, s.measuredFPS / Double(ceiling)) : 0
        let struggling = active && ratio < 0.7
        let headroom = active && ratio >= 0.95
        let idle = s.measuredFPS < 2 && s.idleSeconds > 60

        // Weighted load score: frame pressure dominates, heat
        // and battery pressure add, TCI adds (every frame costs
        // interpreter cores), charging relieves.
        var score = ratio * 55
        score += Double(s.thermalSeverity) * 12
        if s.lowPower { score += 15 }
        if !s.charging, s.battery >= 0 {
            if s.battery < 0.15 { score += 20 }
            else if s.battery < 0.35 { score += 8 }
        }
        if s.engineMode == .tci { score += 10 }
        if s.charging { score -= 8 }
        if idle { score = min(score, 10) }
        let load = max(0, min(100, Int(score.rounded())))

        // Critical heat / dying battery: eco immediately, no
        // debate — protecting sustained clocks beats frames.
        if s.thermalSeverity >= 3 || s.lowPower
            || (!s.charging && s.battery >= 0 && s.battery < 0.15) {
            return Decision(tier: .eco,
                            fpsCap: min(ceiling, 15),
                            resolutionDrop: 2, loadScore: load,
                            reason: s.thermalSeverity >= 3
                                ? "перегрев: бережём CPU"
                                : "батарея/энергосбережение")
        }
        if idle {
            return Decision(tier: .eco, fpsCap: min(ceiling, 10),
                            resolutionDrop: 0, loadScore: load,
                            reason: "гость простаивает")
        }
        if struggling {
            // Guest cannot fill the cap: trade pixels first
            // (cheapest FPS), then presentation rate, so host
            // cores go back to the guest instead of re-presenting
            // frames that never arrive.
            let drop = ratio < 0.45 ? 2 : 1
            let cap = max(10, Int((Double(ceiling) * 0.75).rounded()))
            return Decision(tier: .balance, fpsCap: cap,
                            resolutionDrop: drop, loadScore: load,
                            reason: "гость не тянет \(ceiling) FPS: меньше пикселей, ядра гостю")
        }
        if headroom, s.thermalSeverity <= 1,
           s.charging || s.battery >= 0.35 {
            return Decision(tier: .performance, fpsCap: ceiling,
                            resolutionDrop: 0, loadScore: load,
                            reason: s.engineMode == .jit
                                ? "JIT и запас FPS: полная скорость"
                                : "запас FPS есть даже на TCI")
        }
        // Light/static desktop or mid load: balance, full
        // resolution, governor ceiling untouched.
        return Decision(tier: .balance, fpsCap: ceiling,
                        resolutionDrop: s.thermalSeverity >= 2 ? 1 : 0,
                        loadScore: load,
                        reason: active ? "нагрузка средняя"
                                       : "лёгкая нагрузка")
    }

    /// Launch-time half of auto mode: cores/RAM/resolution
    /// ceiling from device signals + engine. Only ever applied
    /// when the user enabled auto mode, and always BEFORE
    /// safe-mode, the crash ladder and the maximal TCI plan —
    /// every safety shrink overrides the model. The saved
    /// profile is never rewritten; this is one launch only.
    static func launchPlan(_ plan: (config: VMConfig, reason: String),
                           engineMode: EngineMode)
        -> (config: VMConfig, reason: String) {
        var c = plan.config
        let thermal = ProcessInfo.processInfo.thermalState
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let battery = UIDevice.current.batteryLevel
        let charging = UIDevice.current.batteryState == .charging
            || UIDevice.current.batteryState == .full
        let host = ProcessInfo.processInfo.processorCount
        // 🧠 Learned launch-risk forecast for this exact
        // context (mode × tunnel × engine) from recorded
        // qemu_init outcomes. Advisory only: it never
        // changes the plan or overrides a safety shrink,
        // it warns in the shown reason when this context
        // has repeatedly failed on this device.
        let fc = CrashDoctor.launchForecast(
            mode: engineMode.rawValue,
            tunnel: JITManager.tunnelState,
            engine: JITManager.engineKind)
        let forecastNote = fc.samples.rounded() >= 3
            && fc.probability < 0.5
            ? " · ⚠️ прогноз ИИ: чистый старт"
                + " ≈\(Int((fc.probability * 100).rounded()))%"
                + " по \(Int(fc.samples.rounded())) исходам"
                + " этого устройства — без JIT надёжнее"
            : ""

        if thermal == .critical || thermal == .serious || lowPower
            || (!charging && battery >= 0 && battery < 0.15) {
            // Eco launch: the governor launch plan already
            // shrank; auto mode agrees and says so.
            return (c, plan.reason
                + " · 🤖 авто: экономия при запуске" + forecastNote)
        }
        if engineMode == .tci {
            // The maximal TCI plan (1.4.4) is already the auto
            // answer for the interpreter; do not fight it.
            return (c, plan.reason
                + " · 🤖 авто: TCI-план по нагрузке устройства" + forecastNote)
        }
        if fc.samples.rounded() >= 3, fc.probability < 0.5 {
            return (c, plan.reason
                + " · 🤖 авто: баланс, ресурсы не поднимаю при низком прогнозе" + forecastNote)
        }
        if thermal == .nominal, charging || battery >= 0.5 {
            // Never raise above the user's profile. iOS 26 JIT
            // is thread=single, so extra vCPUs mostly add heat.
            let cores = min(c.effectiveCores, max(1, host - 2))
            c.cpuOverride = cores
            return (c, plan.reason
                + " · 🤖 авто: производительность в пределах профиля (\(cores) ядра, \(c.memoryMB) МБ)" + forecastNote)
        }
        return (c, plan.reason + " · 🤖 авто: баланс при запуске" + forecastNote)
    }
}
