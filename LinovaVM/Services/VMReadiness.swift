import Foundation
import UIKit
import Darwin

/// STEAL combo: WHOOP Recovery / Garmin Body Battery, rebuilt for a
/// VM. One honest 0–100 "readiness" score answering the only
/// question that matters before a long session: is it worth
/// starting heavy work right now, on this phone, in this state?
///
/// Crossed signals: JIT × thermal state × battery/charging ×
/// Low Power Mode × free disk × memory headroom for the chosen
/// profile × recent crashes from the stability journal. The
/// governor already turns some of these into an FPS cap; readiness
/// is the wider picture (disk and crashes do not change FPS, but
/// they absolutely change whether a session ends well).
///
/// Explainability is the feature: the score is 100 minus named
/// deductions, each with advice, shown worst-first. No black box,
/// no invented precision — weights are chosen by mechanism (no JIT
/// is the single biggest speed loss, critical heat throttles the
/// CPU the JIT runs on, a full disk kills snapshots), and the
/// session-budget figure is labelled an estimate wherever shown.
enum VMReadiness {
    struct Factor: Equatable {
        var label: String
        var points: Int      // deducted from 100, always > 0
        var advice: String
    }

    struct Inputs: Equatable {
        var jitAvailable: Bool
        var thermalSeverity: Int   // 0 nominal … 3 critical
        var batteryLevel: Double   // 0…1, -1 unknown
        var charging: Bool
        var lowPowerMode: Bool
        var freeDiskMB: Int64
        var neededMemoryMB: Int    // guest RAM + JIT code cache
        var availableMemoryMB: Int // 0 = unknown
        var recentCrashes: Int     // crash/engine-error journal lines
        var fpsCap: Int            // effective governor cap
    }

    struct Report: Equatable {
        var score: Int             // 0…100
        var verdict: String
        var factors: [Factor]      // worst first
        /// Estimated minutes until battery reaches 15% at the
        /// current FPS cap; nil when charging or battery unknown.
        var sessionBudgetMinutes: Int?
        var budgetText: String {
            if let m = sessionBudgetMinutes {
                return "Бюджет сессии ≈ \(m / 60) ч \(m % 60) мин до 15% батареи (оценка)"
            }
            return "Бюджет сессии: на зарядке или батарея неизвестна"
        }
    }

    /// Pure scoring — no device access, so the table can be
    /// reasoned about (and mirrored in host checks) exactly.
    static func evaluate(_ i: Inputs) -> Report {
        var factors: [Factor] = []
        func deduct(_ points: Int, _ label: String, _ advice: String) {
            if points > 0 {
                factors.append(Factor(label: label, points: points,
                                      advice: advice))
            }
        }

        if !i.jitAvailable {
            deduct(35, "JIT выключен",
                   "Включи JIT через SideStore/AltStore или StikDebug — без него гость интерпретируется и тяжёлая работа в разы медленнее")
        }
        switch i.thermalSeverity {
        case 1:
            deduct(8, "Устройство тёплое",
                   "Губернатор уже держит sustained-скорость; тяжёлое лучше после остывания")
        case 2:
            deduct(22, "Устройство горячее",
                   "Подожди остывания или выбери профиль «Холодный» — троттлинг режет сам JIT")
        case 3...:
            deduct(40, "Устройство перегрето",
                   "Не запускай тяжёлое сейчас: сними чехол, дай остыть, потом старт")
        default:
            break
        }
        if i.lowPowerMode {
            deduct(10, "Режим энергосбережения",
                   "iOS режет частоты CPU; выключи энергосбережение для полной скорости")
        }
        if !i.charging, i.batteryLevel >= 0 {
            if i.batteryLevel < 0.15 {
                deduct(20, "Батарея ниже 15%",
                       "Поставь на зарядку: долгая сессия умрёт посреди работы гостя")
            } else if i.batteryLevel < 0.30 {
                deduct(10, "Батарея ниже 30%",
                       "Хватит на короткую сессию; для длинной — зарядка")
            } else if i.batteryLevel < 0.50 {
                deduct(4, "Батарея ниже 50%",
                       "Для компиляции и игр лучше зарядка")
            }
        }
        if i.freeDiskMB < 500 {
            deduct(25, "Свободно меньше 500 МБ",
                   "Освободи место: диск гостя и снапшоты не должны переполнить iPhone")
        } else if i.freeDiskMB < 2048 {
            deduct(12, "Свободно меньше 2 ГБ",
                   "Снапшоты и пакеты быстро съедят остаток; почисти старые снапшоты")
        } else if i.freeDiskMB < 5120 {
            deduct(5, "Свободно меньше 5 ГБ",
                   "Для больших пакетов и образов места впритык")
        }
        if i.availableMemoryMB > 0, i.neededMemoryMB > 0 {
            if i.neededMemoryMB > i.availableMemoryMB {
                deduct(25, "Памяти профиля больше доступной",
                       "Уменьши память гостя/JIT-кэш или включи безопасный режим")
            } else if Double(i.neededMemoryMB) > Double(i.availableMemoryMB) * 0.8 {
                deduct(12, "Память профиля впритык к доступной",
                       "Закрой тяжёлые приложения или снизь память гостя")
            }
        }
        if i.recentCrashes > 0 {
            deduct(min(15, i.recentCrashes * 5),
                   "Недавние аварии в журнале: \(i.recentCrashes)",
                   "Загляни в журнал аварий в разделе «Стабильность» перед тяжёлой сессией")
        }

        factors.sort { $0.points > $1.points }
        let score = max(0, 100 - factors.reduce(0) { $0 + $1.points })
        let verdict: String
        switch score {
        case 85...: verdict = "Отлично — можно тяжёлое: игры, компиляцию, длинные сессии"
        case 65...: verdict = "Хорошо — обычная работа и лёгкие игры пойдут"
        case 40...: verdict = "Осторожно — лёгкий профиль и короткие сессии"
        default: verdict = "Лучше подождать или безопасный режим — сессия, скорее всего, разочарует"
        }
        return Report(score: score, verdict: verdict, factors: factors,
                      sessionBudgetMinutes: sessionBudget(i))
    }

    /// Drain model, deliberately coarse and labelled an estimate:
    /// guest CPU burns regardless of presentation rate (an
    /// interpreted guest at a 20 FPS cap is not cheap), so drain
    /// is a CPU floor plus a presentation term: 10 %/h floor +
    /// 8 %/h at 60 FPS, scaled down with the governor cap.
    /// No JIT and heat both raise drain per useful frame.
    static func sessionBudget(_ i: Inputs) -> Int? {
        guard !i.charging, i.batteryLevel > 0.15 else { return nil }
        // Cap the presentation term at 60 FPS: a manual 120/240
        // limit cannot present faster than the display refresh,
        // and must not quadruple the drain estimate.
        var drainPerHour = 10.0 + 8.0 * Double(min(60, max(5, i.fpsCap))) / 60.0
        if !i.jitAvailable { drainPerHour *= 1.3 }
        if i.thermalSeverity >= 2 { drainPerHour *= 1.2 }
        if i.lowPowerMode { drainPerHour *= 0.8 }
        let usable = (i.batteryLevel - 0.15) * 100.0
        return Int(usable / drainPerHour * 60.0)
    }

    /// Live report for the chosen config. Reads the crash journal
    /// tail, so call it on screen appearance / explicit refresh,
    /// not from a SwiftUI body that re-renders per frame.
    static func current(config: VMConfig) -> Report {
        let thermal: Int
        switch ProcessInfo.processInfo.thermalState {
        case .critical: thermal = 3
        case .serious: thermal = 2
        case .fair: thermal = 1
        default: thermal = 0
        }
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        // Structured events in the last 7 days, not the
        // substring "crash": a flattened CrashDoctor
        // report line used to deduct readiness by itself.
        let crashes = Stability.recentCrashCount()
        return evaluate(Inputs(
            jitAvailable: JITManager.isAvailable,
            thermalSeverity: thermal,
            batteryLevel: Double(UIDevice.current.batteryLevel),
            charging: UIDevice.current.batteryState == .charging
                || UIDevice.current.batteryState == .full,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            freeDiskMB: Stability.freeBytes() / 1024 / 1024,
            neededMemoryMB: config.memoryMB + config.effectiveTBSizeMB,
            availableMemoryMB: Int(os_proc_available_memory() / 1024 / 1024),
            recentCrashes: crashes,
            fpsCap: DeviceGovernor.decide(userLimit: config.fpsLimit,
                                          config: config).fpsCap))
    }
}
