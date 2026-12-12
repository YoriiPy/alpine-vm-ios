import Foundation
import Combine

/// STEAL (fitness): activity rings + streaks, adapted from Apple
/// Fitness / Duolingo. Three daily rings — minutes in Linux,
/// commands run, snapshots/presets — and a launch-day streak.
/// Pure UserDefaults, zero cost when the app is closed; the point
/// is a gentle reason to come back and tinker every day.
@MainActor
final class UsageStats: ObservableObject {
    @Published private(set) var minutesToday: Int = 0
    @Published private(set) var commandsToday: Int = 0
    @Published private(set) var actionsToday: Int = 0
    @Published private(set) var streakDays: Int = 0

    static let minuteGoal = 30
    static let commandGoal = 20
    static let actionGoal = 3

    private let defaults = UserDefaults.standard
    private var minuteTimer: Timer?

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private var todayKey: String {
        Self.dayFormatter.string(from: Date())
    }

    init() {
        rolloverIfNeeded()
        load()
    }

    /// Call when the guest starts running.
    func sessionStarted() {
        rolloverIfNeeded()
        recordLaunchDay()
        minuteTimer?.invalidate()
        minuteTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickMinute() }
        }
    }

    func sessionStopped() {
        minuteTimer?.invalidate()
        minuteTimer = nil
    }

    func recordCommand() {
        rolloverIfNeeded()
        commandsToday += 1
        save()
    }

    /// Snapshot, preset install, first setup — "actions" ring.
    func recordAction() {
        rolloverIfNeeded()
        actionsToday += 1
        save()
    }

    private func tickMinute() {
        rolloverIfNeeded()
        minutesToday += 1
        save()
    }

    private func recordLaunchDay() {
        var days = defaults.stringArray(forKey: "usage.launchDays") ?? []
        if !days.contains(todayKey) {
            days.append(todayKey)
            // Cap history: streak beyond ~400 days is not shown.
            if days.count > 400 { days.removeFirst(days.count - 400) }
            defaults.set(days, forKey: "usage.launchDays")
        }
        streakDays = Self.streak(from: Set(days))
    }

    /// Consecutive days ending today (or yesterday, so the streak
    /// is not shown broken before today's first launch).
    static func streak(from days: Set<String>) -> Int {
        let cal = Calendar.current
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        var day = Date()
        if !days.contains(f.string(from: day)) {
            guard let yesterday = cal.date(byAdding: .day, value: -1, to: day) else { return 0 }
            day = yesterday
            if !days.contains(f.string(from: day)) { return 0 }
        }
        var count = 0
        while days.contains(f.string(from: day)) {
            count += 1
            guard let prev = cal.date(byAdding: .day, value: -1, to: day) else { break }
            day = prev
        }
        return count
    }

    private func rolloverIfNeeded() {
        if defaults.string(forKey: "usage.day") != todayKey {
            defaults.set(todayKey, forKey: "usage.day")
            minutesToday = 0
            commandsToday = 0
            actionsToday = 0
            save()
        }
    }

    private func load() {
        minutesToday = defaults.integer(forKey: "usage.minutes")
        commandsToday = defaults.integer(forKey: "usage.commands")
        actionsToday = defaults.integer(forKey: "usage.actions")
        let days = defaults.stringArray(forKey: "usage.launchDays") ?? []
        streakDays = Self.streak(from: Set(days))
    }

    private func save() {
        defaults.set(minutesToday, forKey: "usage.minutes")
        defaults.set(commandsToday, forKey: "usage.commands")
        defaults.set(actionsToday, forKey: "usage.actions")
    }
}
