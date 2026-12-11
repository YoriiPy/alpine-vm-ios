import SwiftUI

/// STEAL (fitness): activity rings + streak, Apple Fitness-style.
/// Minutes in Linux / commands / actions against daily goals.
struct UsageRingsView: View {
    @ObservedObject var usage: UsageStats

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                ring(progress: ratio(usage.minutesToday, UsageStats.minuteGoal),
                     color: .red, inset: 0)
                ring(progress: ratio(usage.commandsToday, UsageStats.commandGoal),
                     color: .green, inset: 12)
                ring(progress: ratio(usage.actionsToday, UsageStats.actionGoal),
                     color: .cyan, inset: 24)
            }
            .frame(width: 84, height: 84)
            VStack(alignment: .leading, spacing: 4) {
                Text("Минуты в Linux: \(usage.minutesToday)/\(UsageStats.minuteGoal)")
                    .foregroundStyle(.red)
                Text("Команды: \(usage.commandsToday)/\(UsageStats.commandGoal)")
                    .foregroundStyle(.green)
                Text("Действия: \(usage.actionsToday)/\(UsageStats.actionGoal)")
                    .foregroundStyle(.cyan)
                Text("🔥 Стрик: \(usage.streakDays) дн. подряд")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .font(.footnote)
            Spacer()
        }
        .padding(.vertical, 4)
    }

    private func ratio(_ value: Int, _ goal: Int) -> Double {
        min(Double(value) / Double(max(goal, 1)), 1)
    }

    private func ring(progress: Double, color: Color, inset: CGFloat) -> some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.2), lineWidth: 9)
            Circle()
                .trim(from: 0, to: max(progress, 0.001))
                .stroke(color, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(inset)
    }
}
