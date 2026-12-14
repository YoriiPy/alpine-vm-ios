import AppIntents
import Foundation

/// Modern iOS: App Intents — start/pause/snapshot Linux from
/// Shortcuts, Siri and Spotlight. Intents open the app (the VM
/// cannot run in an extension) and drive the shared controller.
///
/// Every intent answers with the outcome, not a bare success:
/// Shortcuts used to report «выполнено» when start() had been
/// refused (ghost offer unresolved, engine already ran), the
/// guest sat in waitingJIT/error, pause() was a no-op on a
/// stopped guest, or makeSnapshot() returned false. The dialog
/// now names what actually happened.
struct StartLinuxIntent: AppIntent {
    static var title: LocalizedStringResource = "Запустить Linux"
    static var description = IntentDescription("Запускает Alpine Linux в LinovaVM")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let vm = VMController.shared
        await vm.start()
        switch vm.state {
        case .running, .booting, .downloading:
            return .result(dialog: "Linux запускается.")
        case .waitingJIT:
            return .result(dialog: "Linux ждёт JIT: подключи LocalDevVPN и StikDebug.")
        case .error:
            return .result(dialog: vm.lastError.isEmpty
                ? "Linux не запустился. Причина на экране приложения."
                : "Linux не запустился: \(vm.lastError)")
        case .stopped:
            return .result(dialog: vm.bootStatus.isEmpty
                ? "Запуск не начался. Причина на экране приложения."
                : "Запуск не начался: \(vm.bootStatus)")
        }
    }
}

struct PauseLinuxIntent: AppIntent {
    static var title: LocalizedStringResource = "Пауза Linux"
    static var description = IntentDescription("Ставит Alpine Linux на паузу")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        switch VMController.shared.pause() {
        case .paused:
            return .result(dialog: "Linux на паузе (гость подтвердил).")
        case .pauseRequested:
            return .result(dialog: "Пауза запрошена, жду подтверждение гостя.")
        case .alreadyPaused:
            return .result(dialog: "Linux уже на паузе.")
        case .notRunning:
            return .result(dialog: "Пауза не нужна: Linux не работает.")
        case .shuttingDown:
            return .result(dialog: "Linux уже выключается.")
        }
    }
}

struct SnapshotLinuxIntent: AppIntent {
    static var title: LocalizedStringResource = "Снапшот Linux"
    static var description = IntentDescription("Делает снапшот диска Alpine (VM должна быть выключена)")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let ok = await VMController.shared.makeSnapshot()
        return .result(dialog: ok
            ? "Снапшот сохранён."
            : "Снапшот не создан: Linux должен быть выключен, диск уже должен существовать. Причина в консоли приложения.")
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
