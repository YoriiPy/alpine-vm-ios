import SwiftUI
import UIKit
import Darwin

/// 🤖 Chat with the local LinovaVM assistant.
///
/// The brain is LocalAssistant (on-device intent model, no
/// cloud). This view only renders the conversation, offers
/// obvious quick actions, confirms destructive commands, and
/// executes approved actions through VMController — the same
/// paths as the toolbar buttons, so chat cannot bypass the
/// JIT/TCI gates or snapshot rules.
struct AssistantChatView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss
    @State private var input = ""
    @State private var busy = false
    @State private var pending: LocalAssistant.Reply?
    @State private var messages: [Message] = [
        Message(fromUser: false,
                text: "Привет. Я локальный ИИ LinovaVM. Спроси про статус или тормоза, либо попроси: «перезапусти VM», «сделай снапшот», «профиль Игры».")
    ]
    @FocusState private var inputFocused: Bool

    private struct Message: Identifiable {
        let id = UUID()
        let fromUser: Bool
        let text: String
    }

    private let quickActions = [
        "Статус", "Почему медленно?", "Диагностика",
        "Запусти Linux", "Пауза", "Перезапусти VM",
        "Сделай снапшот", "Профиль Баланс", "Что ты умеешь?",
        "Что сделать, чтобы не вылетало?", "Почини запуск",
        "Подготовь к играм", "Самодиагностика",
        "Пошаговый гайд", "Помогло", "Не то",
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                statusHeader
                Divider()
                messageList
                if let pending {
                    confirmationBar(pending)
                }
                quickActionBar
                inputBar
            }
            .background(Color(.systemBackground))
            .navigationTitle("ИИ-помощник")
            .sheetChrome()
            .macOpen()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Очистить") {
                        messages = [Message(
                            fromUser: false,
                            text: "Чат очищен. Что сделать?")]
                        pending = nil
                    }
                    .disabled(busy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") { dismiss() }
                }
            }
            .onAppear { inputFocused = true }
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 10) {
            IconBadge(icon: "sparkles", color: .purple)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalAssistant.status(context))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Text("Локально, без облака. Опасные действия подтверждаю.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if busy { ProgressView() }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .liquidGlass(cornerRadius: 0)
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(messages) { message in
                        bubble(message)
                            .id(message.id)
                    }
                }
                .padding()
            }
            .onChange(of: messages.last?.id) { _, _ in
                if let last = messages.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func bubble(_ message: Message) -> some View {
        HStack {
            if message.fromUser { Spacer(minLength: 44) }
            Text(message.text)
                .font(.body)
                .foregroundStyle(message.fromUser ? .white : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    message.fromUser
                        ? AnyShapeStyle(Color.purple.gradient)
                        : AnyShapeStyle(Color(.secondarySystemBackground)),
                    in: RoundedRectangle(cornerRadius: 18))
                .textSelection(.enabled)
            if !message.fromUser { Spacer(minLength: 44) }
        }
    }

    private func confirmationBar(_ reply: LocalAssistant.Reply) -> some View {
        HStack(spacing: 10) {
            Button(reply.confirmationTitle, role: .destructive) {
                guard !busy else { return }
                pending = nil
                Task { await execute(reply.action) }
            }
            .disabled(busy)
            .buttonStyle(.borderedProminent)
            .tint(.red)
            Button("Отмена") {
                pending = nil
                messages.append(Message(fromUser: false,
                                        text: "Отменила. Ничего не делаю."))
            }
            .buttonStyle(.bordered)
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .liquidGlassTinted(.red, cornerRadius: 0)
    }

    private var quickActionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(quickActions, id: \.self) { title in
                    Button(title) { send(title) }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.bordered)
                        .tint(.purple)
                        .disabled(busy || pending != nil)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            TextField("Спроси или попроси…", text: $input, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .focused($inputFocused)
                // Also disabled while a confirmation is pending:
                // the field looked alive, but send() silently
                // dropped the typed text in that state.
                .disabled(busy || pending != nil)
                .onSubmit { send(input) }
                .onChange(of: input) { _, new in
                    if new.count > 8_000 {
                        input = String(new.prefix(8_000))
                    }
                }
            Button {
                send(input)
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
            }
            .tint(.purple)
            .disabled(busy || pending != nil
                      || input.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("Отправить")
        }
        .padding()
        .liquidGlass(cornerRadius: 0)
    }

    private var thermalSeverity: Int {
        switch ProcessInfo.processInfo.thermalState {
        case .critical: return 3
        case .serious: return 2
        case .fair: return 1
        default: return 0
        }
    }

    private var context: LocalAssistant.Context {
        LocalAssistant.Context(
            state: vm.state,
            engineLabel: vm.engineMode.label,
            jitLive: vm.jitLive,
            guestUsesJIT: vm.engineMode == .jit,
            tunnel: vm.tunnelLive,
            profileName: vm.config.profileDisplayName,
            cpuCores: vm.config.cpuCores,
            memoryMB: vm.config.memoryMB,
            autoMode: vm.config.autoModeEnabled,
            autoText: vm.autoText,
            governorText: vm.governorText,
            thermalText: vm.thermalText,
            lastError: vm.lastError,
            snapshotCount: vm.snapshots.count,
            bootPercent: min(100, max(0, Int(vm.bootProgress * 100))),
            tunnelAgeSeconds: JITManager.tunnelAgeSeconds,
            crashCount: JITManager.qemuInitCrashCount,
            availableMB: Int(os_proc_available_memory()
                / 1024 / 1024),
            thermalSeverity: thermalSeverity,
            engineKind: JITManager.engineKind,
            hasTCI: JITManager.hasTCIEngine,
            engineHasRun: vm.engineHasRun,
            bootStageText: vm.bootStageText,
            lastCrashTitle: CrashDoctor.lastTopTitle(),
            recentLaunchSummary:
                CrashDoctor.recentLaunchSummary(),
            vncConnected: vm.vnc.connected,
            vncPhase: vm.vnc.attemptSummary,
            guestPaused: vm.guestPaused,
            shuttingDown: vm.isShuttingDown)
    }

    private func send(_ raw: String) {
        // Cap pasted megabytes and history growth: layout of a
        // giant bubble froze the chat.
        let text = String(raw.trimmingCharacters(
            in: .whitespacesAndNewlines).prefix(8_000))
        guard !text.isEmpty, !busy, pending == nil else { return }
        input = ""
        messages.append(Message(fromUser: true, text: text))
        let reply = LocalAssistant.reply(to: text, context: context)
        messages.append(Message(fromUser: false, text: reply.text))
        if messages.count > 200 {
            messages.removeFirst(messages.count - 200)
        }
        if reply.needsConfirmation {
            pending = reply
        } else if reply.action != .none {
            Task { await execute(reply.action) }
        }
    }

    private func execute(_ action: LocalAssistant.Action) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        switch action {
        case .none:
            break
        case .start:
            await vm.start()
            appendResult(vm.state == .error
                ? "Не запустилось. \(vm.lastError)"
                : "Готово: \(LocalAssistant.status(context))")
        case .startWithoutJIT:
            await vm.startWithoutJIT()
            appendResult(vm.state == .error
                ? "Не запустилось. \(vm.lastError)"
                : "Готово: \(LocalAssistant.status(context))")
        case .stop:
            switch vm.stop() {
            case .started:
                appendResult("Выключаю Linux.")
            case .alreadyShuttingDown:
                appendResult("Linux уже выключается — подожди выхода гостя.")
            case .notRunning:
                appendResult("Linux уже не работает: \(vm.state.rawValue). Выключать нечего.")
            }
        case .restart:
            switch await vm.restartVM() {
            case .started:
                appendResult("Перезапуск идёт: \(LocalAssistant.status(context))")
            case .stoppedNeedsAppRestart:
                appendResult("Linux остановлен. Перезапусти приложение и запусти снова — QEMU один раз на процесс, данные на месте.")
            case .failed:
                appendResult("Не удалось перезапустить. \(vm.lastError)")
            }
        case .pause:
            switch vm.pause() {
            case .paused:
                appendResult("Linux на паузе (гость подтвердил).")
            case .pauseRequested:
                appendResult("Пауза запрошена, жду подтверждение гостя (QMP STOP) — в консоли появится строка подтверждения.")
            case .alreadyPaused:
                appendResult("Linux уже был на паузе — держу её.")
            case .shuttingDown:
                appendResult("Linux выключается — пауза не поставлена.")
            case .notRunning:
                appendResult("Пауза не поставлена: Linux не работает (\(vm.state.rawValue)).")
            }
        case .resume:
            switch vm.resume() {
            case .resumed:
                appendResult("Linux продолжил работу (гость подтвердил).")
            case .resumeRequested:
                appendResult("Продолжение запрошено, жду подтверждение гостя (QMP RESUME) — в консоли появится строка подтверждения.")
            case .wasNotPaused:
                appendResult("Linux и так работал, паузы не было.")
            case .heldByTunnel:
                appendResult("Паузу не снял: JIT-туннель не стабилен. Продолжу сам, когда туннель вернётся.")
            case .shuttingDown:
                appendResult("Linux выключается — продолжать уже нечего.")
            case .notRunning:
                appendResult("Продолжать нечего: Linux не работает (\(vm.state.rawValue)).")
            }
        case .snapshot:
            let before = vm.snapshots.count
            await vm.makeSnapshot()
            appendResult(vm.snapshots.count > before
                ? "Снапшот готов. Всего: \(vm.snapshots.count)."
                : "Снапшот не создан. Проверь, что Linux выключен и диск уже есть.")
        case .snapshotAfterStop:
            let ok = await vm.snapshotAfterStop()
            appendResult(ok
                ? "Снапшот готов. Перезапусти приложение, чтобы запустить Linux снова."
                : "Не удалось остановить Linux и сделать снапшот. \(vm.lastError)")
        case .profile(let profile):
            appendResult(vm.applyProfile(profile))
        case .autoMode(let enabled):
            vm.config.autoModeEnabled = enabled
            appendResult(enabled
                ? "Авто-режим включён."
                : "Авто-режим выключен.")
        case .diagnostics:
            let readiness = VMReadiness.current(config: vm.config)
            var text = "Готовность VM: \(readiness.score)/100. \(readiness.verdict)"
            if let factor = readiness.factors.first {
                text += "\nГлавное: \(factor.label)."
            }
            appendResult(text)
        case .fullAccess(let command, let normalized):
            appendResult(await AssistantAccess.perform(
                command, normalized: normalized, vm: vm))
        case .survivalMode:
            let applied = vm.applyProfile(.battery)
            vm.config.autoModeEnabled = true
            appendResult("Режим выживания: \(applied) Авто-режим включён. Linux не запускала — запуск отдельной командой.")
        case .prepareGames:
            let applied = vm.applyProfile(.games)
            vm.config.autoModeEnabled = true
            appendResult("Готово к играм: \(applied) Авто-режим включён. Скажи «запусти linux», когда готов.")
        case .feedback(let helpful):
            if let kind = CrashDoctor.lastTopKind() {
                let adj = CrashDoctor.recordFeedback(
                    kind: kind, helpful: helpful)
                appendResult("Фидбек записан для гипотезы «\(kind)»: вес \(adj > 0 ? "+" : "")\(adj) из ±12.")
            } else {
                appendResult("Записанного диагноза пока нет — фидбек применять не к чему.")
            }
        case .resetLearning:
            CrashDoctor.resetLearning()
            appendResult("Обучение сброшено: веса гипотез и история маркеров очищены.")
        case .clearChat:
            messages = []
            appendResult("Чат очищен. Спроси «статус» или «что сделать, чтобы не вылетало».")
        case .copyDiagnostics:
            UIPasteboard.general.string =
                LocalAssistant.diagnostics(context)
                + "\n\n" + CrashDoctor.lastReport()
            appendResult("Подробный отчёт скопирован.")
        }
    }

    private func appendResult(_ text: String) {
        messages.append(Message(fromUser: false, text: text))
        if messages.count > 200 {
            messages.removeFirst(messages.count - 200)
        }
    }
}
