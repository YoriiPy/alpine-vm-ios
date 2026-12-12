import Foundation

/// 🧠 LocalAI: shared on-device learning core for every local
/// model in the app (AutoPilot, CrashDoctor, mirror ranking,
/// crash-risk). Honest naming as everywhere here: not a neural
/// network, no cloud — small weighted/EMA models that learn
/// from this device's own history and persist in UserDefaults.
/// One core so each subsystem does not reinvent smoothing,
/// ranking and risk scoring with different bugs.
enum LocalAI {
    private static let lock = NSLock()
    private static let prefix = "localai."

    // MARK: - EMA learner

    /// Exponential moving average persisted per key. First
    /// sample seeds the average; alpha 0.3 ≈ last ~3 samples
    /// dominate, old history decays instead of anchoring.
    static func ema(_ key: String, sample: Double,
                    alpha: Double = 0.3) -> Double {
        lock.lock()
        defer { lock.unlock() }
        let k = prefix + "ema." + key
        let old = UserDefaults.standard.object(forKey: k) as? Double
        let value = old.map { $0 + alpha * (sample - $0) } ?? sample
        UserDefaults.standard.set(value, forKey: k)
        return value
    }

    static func emaValue(_ key: String) -> Double? {
        UserDefaults.standard.object(forKey: prefix + "ema." + key)
            as? Double
    }

    // MARK: - Mirror ranking (multi-armed bandit, greedy+EMA)

    /// Score per mirror host: learned success rate dominates,
    /// learned speed breaks ties. Unknown mirrors keep their
    /// curated order (score 0.5 neutral) so first download
    /// behaves exactly as before; after that the fastest
    /// mirror that actually works on THIS network (blocks,
    /// LocalDevVPN DNS quirks) floats to the front.
    static func mirrorScore(host: String) -> Double {
        let ok = emaValue("mirror.ok." + host) ?? 0.5
        let secs = emaValue("mirror.secs." + host) ?? 30
        return ok * 100 - min(secs, 120) * 0.25
    }

    static func rankMirrors(_ urls: [URL]) -> [URL] {
        urls.enumerated()
            .sorted {
                let a = mirrorScore(host: $0.element.host ?? "")
                let b = mirrorScore(host: $1.element.host ?? "")
                return a != b ? a > b : $0.offset < $1.offset
            }
            .map(\.element)
    }

    static func recordMirror(host: String, success: Bool,
                             seconds: Double) {
        _ = ema("mirror.ok." + host, sample: success ? 1 : 0)
        if success {
            _ = ema("mirror.secs." + host, sample: max(0.1, seconds))
        }
    }

    // MARK: - Crash risk

    /// 0…100 risk from crash history: recent crashes weigh
    /// more (exponential decay, half-life 3 days), repeated
    /// crashes saturate instead of growing unbounded. Used
    /// for the diagnostic report and readiness, never to
    /// silently change the user's profile.
    static func crashRisk(crashDates: [Date],
                          now: Date = Date()) -> Int {
        var risk = 0.0
        for date in crashDates {
            let ageDays = max(0, now.timeIntervalSince(date)) / 86_400
            risk += 35 * pow(0.5, ageDays / 3)
        }
        return max(0, min(100, Int(risk.rounded())))
    }

    static func riskLabel(_ risk: Int) -> String {
        switch risk {
        case ..<15: return "низкий"
        case ..<40: return "средний"
        case ..<70: return "высокий"
        default: return "критический"
        }
    }
}
