import Foundation

/// 🤖 Local assistant chat brain.
///
/// Honest scope: this is a small on-device intent model, not a
/// cloud LLM and not a general knowledge chatbot. It understands
/// LinovaVM questions and commands, answers from live VM state,
/// and returns an action for the view to execute through the
/// same VMController methods as the buttons. Destructive actions
/// (stop / restart / snapshot-while-running) always come back
/// with `needsConfirmation`, so chat can never silently kill a
/// guest with unsaved work.
enum LocalAssistant {
    struct Context {
        var state: VMState
        var engineLabel: String
        var jitLive: Bool
        var tunnel: String
        var profileName: String
        var cpuCores: Int
        var memoryMB: Int
        var autoMode: Bool
        var autoText: String
        var governorText: String
        var thermalText: String
        var lastError: String
        var snapshotCount: Int
        var bootPercent: Int
    }

    enum Action: Equatable {
        case none
        case start
        case startWithoutJIT
        case stop
        case restart
        case pause
        case resume
        case snapshot
        case snapshotAndRestart
        case profile(Profile)
        case autoMode(Bool)
        case diagnostics
        case copyDiagnostics
        /// 🔓 Full access (AssistantAccess): any setting, file,
        /// journal letter, guest command, snapshot, preset,
        /// shortcut or image pack, by chat command.
        case fullAccess(String)
    }

    struct Reply: Equatable {
        var text: String
        var action: Action = .none
        var needsConfirmation = false
        var confirmationTitle = ""
    }

    static func reply(to raw: String, context c: Context) -> Reply {
        let text = normalize(raw)
        guard !text.isEmpty else {
            return Reply(text: "Напиши вопрос или команду. Например: «статус», «почему медленно?» или «перезапусти VM».")
        }

        // Explicit refusal / questions never execute — any
        // command, not a five-phrase list: «что делает пресет
        // python?» used to install the preset.
        let words = Set(text.split(separator: " ").map(String.init))
        if words.contains("не") || text.contains("не надо")
            || text.hasPrefix("что ") || text.hasPrefix("почему")
            || text.hasSuffix("?") {
            if AssistantAccess.isCommand(text)
                || contains(text, ["перезапуск", "запуск", "выключ",
                                   "снапшот", "профил", "пауз",
                                   "авторежим", "авто режим"]) {
                return Reply(text: "Ничего не делаю. Если нужна команда — напиши её прямо, без вопроса и без «не».")
            }
        }
        let asksHow = text.hasPrefix("как ") || text.contains(" как ")
        if asksHow, contains(text, ["перезапуск", "запуск", "выключ",
                                    "снапшот", "профил", "пауз"]) {
            return Reply(text: "Можно просто попросить меня здесь: «перезапусти VM», «сделай снапшот», «поставь профиль Игры». Остановку и перезапуск я сначала подтвержу.")
        }

        // 🔓 Full access first: «выключи звук» is a setting,
        // not a VM stop; dangerous commands confirm first.
        if AssistantAccess.isCommand(text) {
            if let title = AssistantAccess.dangerTitle(text) {
                return Reply(text: "Выполню: \(title.lowercased()). Подтверди.",
                             action: .fullAccess(raw),
                             needsConfirmation: true,
                             confirmationTitle: title)
            }
            return Reply(text: "Делаю.", action: .fullAccess(raw))
        }

        if contains(text, ["скопируй диагностик", "копировать диагностик",
                           "подробный отчет", "подробный отчёт"]) {
            return Reply(text: "Копирую подробный отчёт диагностики.",
                         action: .copyDiagnostics)
        }
        if contains(text, ["диагностик", "проверь систему", "проверь все",
                           "проверь всё", "что сломалось", "ошибка",
                           "вылет", "краш"]) {
            return Reply(text: diagnostics(c), action: .diagnostics)
        }

        if contains(text, ["перезапуск", "перезагруз", "рестарт",
                           "restart"]) {
            if c.state == .downloading || c.state == .booting {
                return Reply(text: "Сейчас идёт запуск. Дождись рабочего стола или ошибки, потом попроси ещё раз.")
            }
            return Reply(
                text: c.state == .running
                    ? "Перезапущу Linux. Несохранённая работа в госте может потеряться."
                    : "Запущу Linux заново.",
                action: .restart,
                needsConfirmation: c.state == .running,
                confirmationTitle: "Перезапустить VM")
        }

        if contains(text, ["снапшот", "снимок диска", "snapshot",
                           "сохрани состояние"]) {
            if c.state == .running {
                return Reply(
                    text: "Снапшот делается при выключенной VM. Остановить Linux, сделать снапшот и запустить снова?",
                    action: .snapshotAndRestart,
                    needsConfirmation: true,
                    confirmationTitle: "Снапшот и перезапуск")
            }
            if c.state == .stopped || c.state == .error {
                return Reply(text: "Делаю снапшот диска.", action: .snapshot)
            }
            return Reply(text: "Сейчас VM занята запуском. Снапшот можно сделать после остановки.")
        }

        if contains(text, ["авто режим", "авторежим", "авто-режим",
                           "локальный ии"]) {
            if contains(text, ["выключ", "отключ", "стоп"]) {
                return Reply(text: "Выключаю авто-режим.", action: .autoMode(false))
            }
            if contains(text, ["включ", "запусти", "поставь"]) {
                return Reply(text: "Включаю авто-режим.", action: .autoMode(true))
            }
            return Reply(text: c.autoMode
                ? "Авто-режим включён. \(c.autoText.isEmpty ? "Он выбирает FPS и разрешение по нагрузке." : c.autoText)"
                : "Авто-режим выключен. Скажи «включи авто-режим», и я включу.")
        }

        if contains(text, ["выключи", "останови", "стоп", "poweroff",
                           "заверши работу"]) {
            guard c.state == .running else {
                return Reply(text: "Linux сейчас не работает: \(stateText(c)).")
            }
            return Reply(
                text: "Выключу Linux. Несохранённая работа в госте может потеряться.",
                action: .stop,
                needsConfirmation: true,
                confirmationTitle: "Выключить VM")
        }

        if contains(text, ["пауз", "замороз"]) {
            guard c.state == .running else {
                return Reply(text: "Пауза доступна только при работающей VM. Сейчас: \(stateText(c)).")
            }
            return Reply(text: "Ставлю Linux на паузу.", action: .pause)
        }
        if contains(text, ["сними с паузы", "продолжай", "продолжи",
                           "возобнови"]) {
            if c.state == .waitingJIT {
                return Reply(text: "Продолжаю запуск.", action: .start)
            }
            guard c.state == .running else {
                return Reply(text: "Сейчас нечего продолжать: \(stateText(c)).")
            }
            return Reply(text: "Снимаю Linux с паузы.", action: .resume)
        }

        if let profile = requestedProfile(text) {
            let questionOnly = contains(text, ["какой профиль", "что за профиль"])
                && !contains(text, ["поставь", "включи", "выбери", "смени"])
            if !questionOnly {
                let suffix = c.state == .running
                    ? " Ядра и память применятся при следующем запуске."
                    : ""
                return Reply(text: "Ставлю профиль «\(profile.rawValue)».\(suffix)",
                             action: .profile(profile))
            }
        }

        if contains(text, ["без jit", "без джит", "tci", "медленный запуск"]) {
            if contains(text, ["что такое", "почему", "объясни"]) {
                return Reply(text: "TCI — медленный движок без JIT. Linux запускается без StikDebug и LocalDevVPN, но в разы медленнее.")
            }
            guard c.state != .running else {
                return Reply(text: "Linux уже работает на движке \(c.engineLabel). Для TCI нужен перезапуск.")
            }
            return Reply(text: "Запускаю без JIT на медленном TCI.",
                         action: .startWithoutJIT)
        }
        if contains(text, ["запусти", "старт", "включи linux",
                           "включи линукс", "play"]) {
            guard c.state != .running else {
                return Reply(text: "Linux уже работает: \(stateText(c)).")
            }
            return Reply(text: c.jitLive
                ? "Запускаю Linux с JIT."
                : "JIT сейчас нет, поэтому запущу медленный TCI без VPN.",
                         action: .start)
        }

        if contains(text, ["почему медленно", "почему тормоз", "тормозит",
                           "медленно", "лагает", "низкий fps", "фпс"]) {
            return Reply(text: slowReason(c))
        }
        if contains(text, ["jit", "джит"]) {
            return Reply(text: c.jitLive
                ? "JIT включён, туннель \(c.tunnel). Движок: \(c.engineLabel)."
                : "JIT выключен, туннель \(c.tunnel). Без JIT работает медленный TCI.")
        }
        if contains(text, ["профиль", "ядр", "памят", "ресурс"]) {
            return Reply(text: "Профиль «\(c.profileName)»: \(c.cpuCores) CPU, \(c.memoryMB) МБ. Авто-режим \(c.autoMode ? "включён" : "выключен").")
        }
        if contains(text, ["статус", "что происходит", "работает ли",
                           "состояние", "как дела у vm", "как дела у линукс"]) {
            return Reply(text: status(c))
        }
        if contains(text, ["что ты умеешь", "помощь", "команды",
                           "что можно попросить"]) {
            return Reply(text: "У меня полный доступ: читаю все настройки, консоль, журнал и файлы, меняю любую настройку, выполняю команды в госте, управляю снапшотами, пресетами, ярлыками и образами. Спроси «все команды». Опасное подтверждаю. Я локальная модель LinovaVM, без облака.")
        }
        if contains(text, ["привет", "здравствуй", "хай"]) {
            return Reply(text: "Привет. Сейчас: \(stateText(c)). Спроси «статус» или попроси что-нибудь сделать.")
        }
        if contains(text, ["спасибо"]) {
            return Reply(text: "Пожалуйста.")
        }

        return Reply(text: "Не поняла запрос. Попробуй: «статус», «почему медленно?», «диагностика», «перезапусти VM», «сделай снапшот», «профиль Игры».")
    }

    static func status(_ c: Context) -> String {
        var parts = [stateText(c),
                     "движок \(c.engineLabel)",
                     c.jitLive ? "JIT включён" : "JIT выключен",
                     "профиль «\(c.profileName)»"]
        if !c.autoText.isEmpty { parts.append(c.autoText) }
        if !c.governorText.isEmpty { parts.append(c.governorText) }
        if !c.lastError.isEmpty { parts.append("ошибка: \(c.lastError)") }
        return parts.joined(separator: " · ") + "."
    }

    static func diagnostics(_ c: Context) -> String {
        var lines = ["Диагностика: \(status(c))",
                     "Туннель: \(c.tunnel). Снапшотов: \(c.snapshotCount)."]
        if !c.thermalText.isEmpty { lines.append(c.thermalText) }
        if c.lastError.isEmpty {
            lines.append("Текущей ошибки нет.")
        }
        lines.append("Подробный отчёт можно скопировать кнопкой ниже.")
        return lines.joined(separator: "\n")
    }

    private static func slowReason(_ c: Context) -> String {
        if !c.jitLive || c.engineLabel.localizedCaseInsensitiveContains("TCI") {
            return "Главная причина — нет JIT: работает медленный TCI. С JIT Linux будет в разы быстрее."
        }
        if !c.thermalText.isEmpty {
            return "Похоже на нагрев: \(c.thermalText) Авто-режим и губернатор уже режут нагрузку."
        }
        if !c.governorText.isEmpty {
            return "Сейчас действует ограничение: \(c.governorText). Профиль «\(c.profileName)», \(c.cpuCores) CPU, \(c.memoryMB) МБ."
        }
        return "JIT включён. Проверь профиль «\(c.profileName)» и авто-режим: \(c.autoMode ? "включён" : "выключен"). Для тяжёлой работы подойдёт профиль «Максимальная скорость»."
    }

    private static func stateText(_ c: Context) -> String {
        switch c.state {
        case .stopped: return "Linux выключен"
        case .downloading: return "скачивается образ, \(c.bootPercent)%"
        case .booting: return "Linux запускается, \(c.bootPercent)%"
        case .running:
            return c.bootPercent < 100
                ? "Linux запускается, \(c.bootPercent)%"
                : "Linux работает"
        case .error: return "ошибка запуска"
        case .waitingJIT: return "пауза перед запуском"
        }
    }

    private static func requestedProfile(_ text: String) -> Profile? {
        let wantsProfile = contains(text, ["профил", "поставь", "включи",
                                           "выбери", "смени", "режим"])
        guard wantsProfile else { return nil }
        if contains(text, ["максимальн", "скорость", "быстрый", "быстро"]) {
            return .speed
        }
        if contains(text, ["баланс"]) { return .balance }
        if contains(text, ["эконом", "батаре"]) { return .battery }
        if contains(text, ["холодн"]) { return .cold }
        if contains(text, ["игр", "game"]) { return .games }
        if contains(text, ["сервер"]) { return .server }
        if contains(text, ["школ", "учеб", "учёб"]) { return .school }
        if contains(text, ["своя", "свой", "пользовательск"]) { return .custom }
        return nil
    }

    private static func normalize(_ raw: String) -> String {
        raw.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func contains(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }
}
