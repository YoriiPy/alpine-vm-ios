import AppIntents
import Foundation

/// Modern iOS: App Intents — start/pause/snapshot Linux from
/// Shortcuts, Siri and Spotlight. Intents open the app (the VM
/// cannot run in an extension) and drive the shared controller.
struct StartLinuxIntent: AppIntent {
    static var title: LocalizedStringResource = "Запустить Linux"
    static var description = IntentDescription("Запускает Alpine Linux в Alpine VM")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        await VMController.shared.start()
        return .result()
    }
}

struct PauseLinuxIntent: AppIntent {
    static var title: LocalizedStringResource = "Пауза Linux"
    static var description = IntentDescription("Ставит Alpine Linux на паузу")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        VMController.shared.pause()
        return .result()
    }
}

struct SnapshotLinuxIntent: AppIntent {
    static var title: LocalizedStringResource = "Снапшот Linux"
    static var description = IntentDescription("Делает снапшот диска Alpine (VM должна быть выключена)")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        await VMController.shared.makeSnapshot()
        return .result()
    }
}

struct AlpineShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartLinuxIntent(),
                    phrases: ["Запустить Linux в \(.applicationName)",
                              "Включи Linux в \(.applicationName)"],
                    shortTitle: "Запустить Linux",
                    systemImageName: "play.fill")
        AppShortcut(intent: PauseLinuxIntent(),
                    phrases: ["Пауза Linux в \(.applicationName)"],
                    shortTitle: "Пауза Linux",
                    systemImageName: "pause.fill")
        AppShortcut(intent: SnapshotLinuxIntent(),
                    phrases: ["Снапшот Linux в \(.applicationName)"],
                    shortTitle: "Снапшот Linux",
                    systemImageName: "camera.fill")
    }
}
