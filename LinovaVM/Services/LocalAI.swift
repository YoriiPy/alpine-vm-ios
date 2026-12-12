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
    private static func sane(_ value: Double?,
                             range: ClosedRange<Double>)
        -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    static func ema(_ key: String, sample: Double,
                    alpha: Double = 0.3) -> Double {
        guard sample.isFinite, alpha.isFinite else {
            return emaValue(key) ?? 0
        }
        let sample = min(1_000_000, max(-1_000_000, sample))
        let alpha = min(1, max(0, alpha))
        lock.lock()
        defer { lock.unlock() }
        let k = prefix + "ema." + key
        let old = sane(UserDefaults.standard.object(forKey: k)
            as? Double, range: -1_000_000...1_000_000)
        let value = old.map { $0 + alpha * (sample - $0) }
            ?? sample
        UserDefaults.standard.set(value, forKey: k)
        return value
    }

    static func emaValue(_ key: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return sane(UserDefaults.standard.object(
            forKey: prefix + "ema." + key) as? Double,
            range: -1_000_000...1_000_000)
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
        // UCB exploration bonus: mirrors never tried on this
        // network get a chance to prove themselves; the bonus
        // decays with every recorded attempt.
        let tries = Double(patternCount("mirror.tries." + host))
        let bonus = 12.0 / (1.0 + tries)
        return ok * 100 - min(secs, 120) * 0.25 + bonus
    }

    static func rankMirrors(_ urls: [URL]) -> [URL] {
        // Precompute: comparator must not reread mutable
        // UserDefaults and break strict weak ordering.
        let scored = urls.enumerated().map {
            (offset: $0.offset, url: $0.element,
             score: mirrorScore(host: $0.element.host ?? ""))
        }
        return scored.sorted {
            $0.score != $1.score ? $0.score > $1.score
                : $0.offset < $1.offset
        }.map(\.url)
    }

    static func recordMirror(host: String, success: Bool,
                             seconds: Double) {
        _ = recordPattern("mirror.tries." + host)
        // Blend first sample with neutral prior instead of
        // seeding ok at exactly 0/1 from one attempt.
        let oldOK = emaValue("mirror.ok." + host) ?? 0.5
        _ = ema("mirror.ok." + host,
                sample: oldOK * 0.5 + (success ? 0.5 : 0),
                alpha: 1)
        if success, seconds.isFinite {
            _ = ema("mirror.secs." + host,
                    sample: min(600, max(0.1, seconds)))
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

    // MARK: - Tabular Q-learning + UCB exploration

    /// Persisted Q-table: Q(state, action) learned from real
    /// outcomes on this device. Reward is caller-defined
    /// (AutoPilot: frames delivered minus heat/battery cost).
    /// Update is EMA toward reward with a visit-decayed step,
    /// so early samples move fast and a long history is stable
    /// but never frozen — the device, guest and network change.
    static func qValue(state: String, action: String) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return sane(UserDefaults.standard.object(
            forKey: prefix + "q.\(state).\(action)") as? Double,
            range: -2...2) ?? 0
    }

    static func visits(state: String, action: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return min(1_000_000, max(0, UserDefaults.standard.integer(
            forKey: prefix + "n.\(state).\(action)")))
    }

    static func recordReward(state: String, action: String,
                             reward: Double) {
        guard reward.isFinite else { return }
        let reward = min(2, max(-2, reward))
        lock.lock()
        defer { lock.unlock() }
        let n = min(1_000_000, max(0, UserDefaults.standard.integer(
            forKey: prefix + "n.\(state).\(action)")) + 1)
        UserDefaults.standard.set(
            n, forKey: prefix + "n.\(state).\(action)")
        let total = min(1_000_000, max(0, UserDefaults.standard
            .integer(forKey: prefix + "n.total.\(state)")) + 1)
        UserDefaults.standard.set(
            total, forKey: prefix + "n.total.\(state)")
        let step = max(0.05, 1.0 / sqrt(Double(n)))
        let old = sane(UserDefaults.standard.object(
            forKey: prefix + "q.\(state).\(action)") as? Double,
            range: -2...2) ?? 0
        UserDefaults.standard.set(
            min(2, max(-2, old + step * (reward - old))),
            forKey: prefix + "q.\(state).\(action)")
    }

    /// Upper-confidence-bound score: learned value plus an
    /// exploration bonus that shrinks with visits. Rarely
    /// tried safe actions stay attractive enough to be
    /// re-tested as conditions drift — principled
    /// unpredictability, not noise for its own sake.
    static func ucbScore(state: String, action: String) -> Double {
        let n = Double(visits(state: state, action: action))
        lock.lock()
        let totalRaw = UserDefaults.standard.integer(
            forKey: prefix + "n.total.\(state)")
        lock.unlock()
        let total = Double(min(1_000_000, max(1, totalRaw)))
        return qValue(state: state, action: action)
            + 0.35 * sqrt(log(total + 1) / (n + 1))
    }

    /// Epsilon-greedy coin, epsilon decaying with experience
    /// in this state (12% fresh → 3% seasoned). Callers MUST
    /// only explore inside a pre-filtered safe action set:
    /// heat, battery and user limits are never explored.
    static func shouldExplore(state: String) -> Bool {
        lock.lock()
        let total = min(1_000_000, max(0, UserDefaults.standard
            .integer(forKey: prefix + "n.total.\(state)")))
        lock.unlock()
        let epsilon = max(0.01, 0.12 / (1 + Double(total) / 200))
        var rng = SystemRandomNumberGenerator()
        return Double.random(in: 0..<1, using: &rng) < epsilon
    }

    /// Softmax pick over scores with temperature: near-equal
    /// options are chosen unpredictably, a clearly better
    /// option still wins almost always. Returns index.
    static func softmaxPick(scores: [Double],
                            temperature: Double = 0.25) -> Int {
        guard !scores.isEmpty else { return 0 }
        // NaN/Inf scores made sum NaN and random(in: 0..<NaN) trap.
        let scores = scores.map { $0.isFinite ? $0 : -1e9 }
        let t = max(0.01, temperature.isFinite ? temperature : 0.25)
        let m = scores.max() ?? 0
        let weights = scores.map { exp(($0 - m) / t) }
        let sum = weights.reduce(0, +)
        var rng = SystemRandomNumberGenerator()
        var roll = Double.random(in: 0..<sum, using: &rng)
        for (i, w) in weights.enumerated() {
            roll -= w
            if roll <= 0 { return i }
        }
        return scores.count - 1
    }

    // MARK: - Anomaly + trend forecasting

    /// EMA mean/variance tracker. Returns z-score of the new
    /// sample against history BEFORE absorbing it, so a sudden
    /// FPS collapse or load spike is visible as |z| > 2.5
    /// instead of being averaged away.
    static func anomalyZ(_ key: String, sample: Double) -> Double {
        guard sample.isFinite else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let mk = prefix + "anom.mean." + key
        let vk = prefix + "anom.var." + key
        let sample = min(10_000, max(-10_000, sample))
        let mean = sane(UserDefaults.standard.object(forKey: mk)
            as? Double, range: -10_000...10_000)
        let variance = sane(UserDefaults.standard.object(forKey: vk)
            as? Double, range: 0...1_000_000) ?? 0
        let z: Double
        if let mean {
            // Sigma floor: stable FPS then collapse is anomaly,
            // not z=0 because variance was near zero.
            z = (sample - mean) / max(2.0, sqrt(variance))
        } else {
            z = 0
        }
        let alpha = 0.15
        let newMean = mean.map { $0 + alpha * (sample - $0) } ?? sample
        let delta = sample - newMean
        UserDefaults.standard.set(newMean, forKey: mk)
        UserDefaults.standard.set(
            min(1_000_000, max(0,
                variance + alpha * (delta * delta - variance))),
            forKey: vk)
        return max(-6, min(6, z))
    }

    /// Fast/slow EMA crossover forecast: positive = metric
    /// rising, negative = falling, magnitude ≈ slope. Lets
    /// AutoPilot react to FPS *falling* before it is low.
    static func trend(_ key: String, sample: Double) -> Double {
        let fast = ema("trend.fast." + key, sample: sample, alpha: 0.45)
        let slow = ema("trend.slow." + key, sample: sample, alpha: 0.08)
        return fast - slow
    }

    // MARK: - Outcome forecast (Beta-Bernoulli, calibrated)

    /// Forecast of a binary outcome (e.g. clean qemu_init)
    /// learned from this device's real outcomes. Unlike
    /// crashRisk (dates only, no context) and patternCount
    /// (failures only, no denominator), this knows how often
    /// the same context SUCCEEDED, so "crashed 3 times" is
    /// distinguished from "crashed 3 of 30". The interval
    /// keeps the model honest when data is thin: few samples
    /// -> wide interval, estimate stays near the prior.
    struct OutcomeForecast {
        var probability: Double  // posterior mean, 0...1
        var lower: Double        // approx. 90% interval
        var upper: Double
        var samples: Double      // effective observations
    }

    private static func outcomeCounts(
        _ key: String, priorSuccess: Double,
        priorFailure: Double) -> (ok: Double, bad: Double) {
        let ok = UserDefaults.standard.object(
            forKey: prefix + "out.ok." + key) as? Double
        let bad = UserDefaults.standard.object(
            forKey: prefix + "out.bad." + key) as? Double
        // Corrupt/legacy values must not poison the posterior
        // forever (same lesson as the NaN EMA above).
        func sane(_ v: Double?, _ prior: Double) -> Double {
            guard let v, v.isFinite, v >= 0 else { return prior }
            return min(1000, v)
        }
        return (sane(ok, priorSuccess), sane(bad, priorFailure))
    }

    /// Record one real outcome. Stored counts decay 3% per
    /// new outcome toward the prior, so history from an old
    /// engine build/script gradually stops anchoring the
    /// forecast after the setup changes — but never vanishes
    /// in one step.
    static func recordOutcome(_ key: String, success: Bool,
                              priorSuccess: Double = 1,
                              priorFailure: Double = 1) {
        lock.lock()
        defer { lock.unlock() }
        let c = outcomeCounts(key, priorSuccess: priorSuccess,
                              priorFailure: priorFailure)
        let decay = 0.97
        let ok = priorSuccess
            + (c.ok - priorSuccess) * decay + (success ? 1 : 0)
        let bad = priorFailure
            + (c.bad - priorFailure) * decay + (success ? 0 : 1)
        UserDefaults.standard.set(ok, forKey: prefix + "out.ok." + key)
        UserDefaults.standard.set(bad, forKey: prefix + "out.bad." + key)
    }

    static func outcomeForecast(_ key: String,
                                priorSuccess: Double = 1,
                                priorFailure: Double = 1)
        -> OutcomeForecast {
        lock.lock()
        defer { lock.unlock() }
        let c = outcomeCounts(key, priorSuccess: priorSuccess,
                              priorFailure: priorFailure)
        let total = c.ok + c.bad
        let mean = total > 0 && total.isFinite
            ? c.ok / total : 0.5
        // Beta variance; normal approx. is fine for a
        // displayed interval, clamped to 0...1.
        let variance = total > 0
            ? (c.ok * c.bad) / (total * total * (total + 1)) : 0.25
        let margin = 1.64 * sqrt(max(0, variance))
        return OutcomeForecast(
            probability: max(0, min(1, mean)),
            lower: max(0, mean - margin),
            upper: min(1, mean + margin),
            samples: max(0, total - priorSuccess - priorFailure))
    }

    // MARK: - Pattern memory (crash signatures)

    /// Count of a repeated pattern (e.g. crash signature).
    /// Learned priors: a failure mode seen five times on this
    /// phone outranks a textbook hypothesis seen never.
    static func patternCount(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return min(10_000, max(0, UserDefaults.standard.integer(
            forKey: prefix + "pat." + key)))
    }

    static func recordPattern(_ key: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let n = min(10_000, max(0, UserDefaults.standard.integer(
            forKey: prefix + "pat." + key)) + 1)
        UserDefaults.standard.set(n, forKey: prefix + "pat." + key)
        return n
    }
}
