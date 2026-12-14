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
        // Frozen engine of the launched guest. jitLive is
        // tunnel availability: a TCI guest with a live
        // tunnel must not be reported as «JIT включён».
        var guestUsesJIT: Bool = false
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
        // Live signals for prediction / self-diagnosis
        // (Grok AI guide): tunnel age, crash streak,
        // memory headroom, heat, engine identity.
        var tunnelAgeSeconds: Double = 0
        var crashCount: Int = 0
        var availableMB: Int = 0
        var thermalSeverity: Int = 0
        var engineKind: String = "unknown"
        var hasTCI: Bool = false
        // One-shot QEMU already ran: no relaunch in-process.
        var engineHasRun: Bool = false
        // Deep context (Grok deep guide 2.1): boot
        // stage, last crash hypothesis, launch history.
        var bootStageText: String = ""
        var lastCrashTitle: String = ""
        var recentLaunchSummary: String = ""
        // Screen link (VNC): Linux can run fine while the
        // app has no picture. Phase = last handshake step.
        var vncConnected: Bool = true
        var vncPhase: String = ""
        // Pause/shutdown truth: state stays .running
        // through both, so pause/resume/stop branches
        // used to promise actions the VMController guard
        // then silently refused.
        var guestPaused: Bool = false
        var shuttingDown: Bool = false
        var jitClaim: String {
            if state == .running || state == .booting {
                return guestUsesJIT
                    ? "JIT включён" : "без JIT (TCI)"
            }
            return jitLive
                ? "JIT доступен" : "JIT не подключён"
        }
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
        case snapshotAfterStop
        case profile(Profile)
        case autoMode(Bool)
        case diagnostics
        case copyDiagnostics
        /// Multi-step plans executed by the view through
        /// the same VMController methods as buttons.
        case survivalMode
        case prepareGames
        case feedback(Bool)
        case resetLearning
        case clearChat
        /// 🔓 Full access (AssistantAccess): any setting, file,
        /// journal letter, guest command, snapshot, preset,
        /// shortcut or image pack, by chat command.
        case fullAccess(String, String)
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

        // 🤔 Ambiguous opposites: clarify, never guess.
        // «запусти и выключи» used to execute whichever
        // branch came first in code.
        let wantsStart = contains(text, ["запусти", "включи linux",
                                         "включи линукс", "старт"])
        let wantsStop = contains(text, ["выключи", "останови", "стоп"])
        if wantsStart && wantsStop
            && !contains(text, ["звук", "авторежим", "авто режим"]) {
            return Reply(text: "Уточни: запустить Linux или выключить? Оба сразу не делаю, чтобы не угадывать.")
        }
        if contains(text, ["пауз"]) && contains(text, ["сними с паузы", "возобнови"]) {
            return Reply(text: "Уточни: поставить на паузу или снять с паузы?")
        }

        // 🧠 Grok AI guide intents: feedback loop,
        // prediction, multi-step plans, offline knowledge.
        // Before full-access so «почини запуск» is a plan,
        // not a guest command guess.
        if text == "помогло" || text == "это помогло"
            || text == "верно" {
            return Reply(
                text: "Записала: диагноз помог. Вес этой гипотезы чуть подняла (максимум ±12, гейты фидбек не перекрывает).",
                action: .feedback(true))
        }
        if text == "не помогло" || text == "не то"
            || text == "неверно" {
            return Reply(
                text: "Записала: диагноз не тот. Вес гипотезы чуть снизила; пришли отчёт Шопи, если вылет повторяется.",
                action: .feedback(false))
        }
        if contains(text, ["что сделать чтобы не вылетало",
                           "чтобы не вылетало", "предскажи запуск",
                           "упадет ли", "упадёт ли",
                           "можно запускать", "готов к запуску"]) {
            return Reply(text: launchAdviceText(c))
        }
        if contains(text, ["почини запуск", "исправь запуск",
                           "режим выживания", "выживание"]) {
            return Reply(
                text: "План выживания:\n"
                    + launchAdviceText(c)
                    + "\nПрименяю безопасную конфигурацию: профиль «Экономия батареи» + авто-режим. Linux сам не запускаю — нажми запуск, когда туннель стабилен 10 с, или скажи «запусти без JIT».",
                action: .survivalMode)
        }
        if contains(text, ["подготовь к играм", "подготовь игры",
                           "игровой режим", "хочу играть"]) {
            return Reply(
                text: "Готовлю к играм: профиль «Игры» + авто-режим. Аппаратная графика — только в GPU-сборке IPA, на обычной честно программная. Запуск — отдельной командой, чтобы ты видел прогноз: скажи «что сделать, чтобы не вылетало».",
                action: .prepareGames)
        }
        if contains(text, ["самодиагностика", "проверь себя",
                           "целостность", "здоровье ии"]) {
            return Reply(text: selfDiagnosisText(c),
                         action: .diagnostics)
        }
        if contains(text, ["пошаговый гайд", "гайд по ошибке",
                           "что делать по шагам",
                           "персональный гайд", "мини гайд",
                           "мини-гайд"]) {
            return Reply(text: CrashDoctor
                .personalGuideForLastCrash()
                .joined(separator: "\n"))
        }
        if contains(text, ["почему так долго", "долго грузится",
                           "долго запускается", "завис запуск"]) {
            return Reply(text: slowBootText(c))
        }
        if contains(text, ["какой режим стабильнее",
                           "какой режим стабильный",
                           "стабильный режим", "режим надежнее",
                           "режим надёжнее"]) {
            return Reply(text: stableModeText(c))
        }
        if contains(text, ["что на экране", "экран черный",
                           "экран чёрный", "черный экран",
                           "чёрный экран", "рабочий стол появился"]) {
            return Reply(text: screenText(c))
        }
        if contains(text, ["метрики ии", "метрик", "точность ии",
                           "как учишься"]) {
            return Reply(text: CrashDoctor.metricsText())
        }
        if contains(text, ["что ты хранишь", "что хранится",
                           "приватност", "куда уходят данные",
                           "мои данные"]) {
            return Reply(text: CrashDoctor.privacyText())
        }
        if contains(text, ["сбрось обучение", "сбросить обучение",
                           "очисти историю вылетов",
                           "забудь обучение"]) {
            return Reply(
                text: "Сброшу поправки весов гипотез и историю маркеров вылетов. Последний отчёт для Шопи останется.",
                action: .resetLearning,
                needsConfirmation: true,
                confirmationTitle: "Сбросить обучение ИИ")
        }
        if contains(text, ["очисти чат", "очистить чат",
                           "очисти контекст", "забудь разговор"]) {
            return Reply(text: "Очищаю чат.", action: .clearChat)
        }
        if let knowledge = knowledgeAnswer(text) {
            return Reply(text: knowledge)
        }

        // 🔓 Full access first: «выключи звук» is a setting,
        // not a VM stop; dangerous commands confirm first.
        if AssistantAccess.isCommand(text) {
            if let title = AssistantAccess.dangerTitle(text) {
                return Reply(text: "Выполню: \(title.lowercased()). Подтверди.",
                             action: .fullAccess(raw, text),
                             needsConfirmation: true,
                             confirmationTitle: title)
            }
            return Reply(text: "Делаю.", action: .fullAccess(raw, text))
        }

        if contains(text, ["скопируй диагностик", "копировать диагностик",
                           "подробный отчет", "подробный отчёт"]) {
            return Reply(text: "Копирую подробный отчёт диагностики.",
                         action: .copyDiagnostics)
        }
        if contains(text, ["почему упал", "почему вылет", "почему краш",
                           "почему завершилось", "почему ошибка",
                           "что случилось"]) {
            return Reply(text: crashReason(c), action: .diagnostics)
        }
        if contains(text, ["статус туннеля", "туннель", "localdevvpn",
                           "локалдев", "vpn", "впн"]) {
            return Reply(text: tunnelText(c))
        }
        if contains(text, ["какой режим", "какой движок",
                           "режим сейчас", "движок сейчас"]) {
            return Reply(text: c.state == .running
                ? "Сейчас работает движок \(c.engineLabel), JIT \(c.jitLive ? "включён" : "выключен")."
                : "Linux не работает. Следующий запуск: \(c.jitLive ? "быстрый JIT" : "медленный TCI без JIT"). Профиль «\(c.profileName)».")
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
            if c.state != .running, c.engineHasRun {
                return Reply(text: "Движок уже отработал в этом процессе: QEMU один раз на процесс. Перезапусти приложение, потом скажи «запусти» — Linux и данные на месте.")
            }
            return Reply(
                text: c.state == .running
                    ? "Остановлю Linux. Снова запустить можно после перезапуска приложения: QEMU один раз на процесс. Несохранённая работа в госте может потеряться."
                    : "Запущу Linux заново.",
                action: .restart,
                needsConfirmation: c.state == .running,
                confirmationTitle: "Остановить для перезапуска")
        }

        if contains(text, ["снапшот", "снимок диска", "snapshot",
                           "сохрани состояние"]) {
            if c.state == .running {
                return Reply(
                    text: "Снапшот делается при выключенной VM. Остановить Linux и сделать снапшот? Снова запустить можно после перезапуска приложения: QEMU один раз на процесс.",
                    action: .snapshotAfterStop,
                    needsConfirmation: true,
                    confirmationTitle: "Снапшот после остановки")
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
            guard !c.shuttingDown else {
                return Reply(text: "Linux уже выключается — подожди выхода гостя.")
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
            guard !c.shuttingDown else {
                return Reply(text: "Linux выключается — пауза уже не нужна.")
            }
            return Reply(text: c.guestPaused
                ? "Linux уже на паузе — держу её вручную, сама не снимется."
                : "Ставлю Linux на паузу.", action: .pause)
        }
        if contains(text, ["сними с паузы", "продолжай", "продолжи",
                           "возобнови"]) {
            if c.state == .waitingJIT {
                return Reply(text: "Продолжаю запуск.", action: .start)
            }
            guard c.state == .running else {
                return Reply(text: "Сейчас нечего продолжать: \(stateText(c)).")
            }
            guard !c.shuttingDown else {
                return Reply(text: "Linux выключается — продолжать уже нечего.")
            }
            guard c.guestPaused else {
                return Reply(text: "Linux и так работает, паузы нет.")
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
            return Reply(text: "\(c.jitClaim), туннель \(c.tunnel). Движок: \(c.engineLabel).")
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

        // 🚫 No hallucinations: unknown topic = honest
        // «не знаю», closest known intents as a question,
        // never an invented answer or a guessed action.
        let hints = closestHints(text)
        if text.hasSuffix("?") || text.hasPrefix("что ")
            || text.hasPrefix("почему") || text.hasPrefix("как ")
            || text.hasPrefix("когда") || text.hasPrefix("где") {
            return Reply(text: hints.isEmpty
                ? "Не знаю. Я локальная модель LinovaVM: знаю состояние VM, JIT, профили, диагностику и команды Linux, остальное не выдумываю. Спроси «все команды»."
                : "Точно не поняла. Ты про это: \(hints.joined(separator: ", "))? Напиши точнее, угадывать и выдумывать не буду.")
        }
        return Reply(text: hints.isEmpty
            ? "Не поняла запрос и ничего не делаю. Попробуй: «статус», «почему медленно?», «диагностика», «перезапусти VM», «сделай снапшот», «профиль Игры», «все команды»."
            : "Не уверена, что поняла. Ты про это: \(hints.joined(separator: ", "))? Уточни, чтобы я не сделала не то.")
    }

    static func status(_ c: Context) -> String {
        var parts = [stateText(c),
                     "движок \(c.engineLabel)",
                     c.jitClaim,
                     "профиль «\(c.profileName)»"]
        if (c.state == .booting || c.state == .downloading),
           !c.bootStageText.isEmpty {
            parts.append(c.bootStageText)
        }
        if !c.autoText.isEmpty { parts.append(c.autoText) }
        if !c.governorText.isEmpty { parts.append(c.governorText) }
        if !c.lastError.isEmpty { parts.append("ошибка: \(c.lastError)") }
        return parts.joined(separator: " · ") + "."
    }

    private static func tunnelText(_ c: Context) -> String {
        if c.tunnel.hasPrefix(LaunchConstants.tunnelPrefix) {
            return "🟢 LocalDevVPN жив, туннель \(c.tunnel). JIT \(c.jitLive ? "включён" : "ещё не подтверждён: проверь legacy.js в LiveContainer")."
        }
        if c.tunnel == "other-utun" {
            return "🟠 Включён чужой VPN, а не LocalDevVPN. Для JIT выключи его и включи LocalDevVPN, подожди 10 секунд."
        }
        return "🔴 Туннеля нет. Без JIT Linux запустится медленно на TCI; для быстрого включи LocalDevVPN."
    }

    private static func crashReason(_ c: Context) -> String {
        if !c.lastError.isEmpty {
            var out = "Последняя ошибка: \(c.lastError)"
            if !c.lastCrashTitle.isEmpty {
                out += "\nДиагноз ИИ: \(c.lastCrashTitle)."
            }
            if !c.recentLaunchSummary.isEmpty {
                out += "\nИстория: \(c.recentLaunchSummary)."
            }
            out += "\n\(tunnelText(c))\nПошагово: скажи «пошаговый гайд». Подробный разбор — кнопка «Отправить Шопи»."
            return out
        }
        return "Записанной ошибки сейчас нет. \(status(c))"
    }

    static func diagnostics(_ c: Context) -> String {
        var lines = ["Диагностика: \(status(c))",
                     "Туннель: \(c.tunnel). Снапшотов: \(c.snapshotCount)."]
        if !c.thermalText.isEmpty { lines.append(c.thermalText) }
        if c.lastError.isEmpty {
            lines.append("Текущей ошибки нет.")
        }
        lines.append(launchAdviceText(c))
        lines.append("Подробный отчёт можно скопировать кнопкой ниже.")
        return lines.joined(separator: "\n")
    }

    private static func launchAdviceText(_ c: Context) -> String {
        let mode = c.jitLive ? "jit" : "tci"
        return CrashDoctor.launchAdvice(
            mode: mode, tunnel: c.tunnel,
            tunnelAgeSeconds: c.tunnelAgeSeconds,
            availableMB: c.availableMB,
            crashCount: c.crashCount,
            thermalSeverity: c.thermalSeverity)
            .joined(separator: "\n")
    }

    private static func selfDiagnosisText(_ c: Context) -> String {
        let selfTest = CrashDoctor.syntheticSelfTest()
        var lines = [
            "Самодиагностика локального ИИ:",
            "· движок IPA: \(c.engineKind), TCI-близнец: \(c.hasTCI ? "есть" : "нет")",
            "· туннель: \(c.tunnel), возраст \(Int(c.tunnelAgeSeconds)) с",
            "· вылетов подряд: \(c.crashCount), снапшотов: \(c.snapshotCount)",
            "· синтетические маркеры CrashDoctor: \(selfTest.passed)/\(selfTest.total)",
            "· сеть/облако: не использую, всё на устройстве",
        ]
        lines += CrashDoctor.selfCheckLines()
        if !selfTest.failures.isEmpty {
            lines.append("⚠️ Провалы классификации: "
                + selfTest.failures.joined(separator: ", "))
        }
        lines.append(launchAdviceText(c))
        return lines.joined(separator: "\n")
    }

    private static func slowBootText(_ c: Context) -> String {
        var lines = ["Сейчас: \(stateText(c))"
            + (c.bootStageText.isEmpty
                ? "." : ", этап: \(c.bootStageText).")]
        if !c.jitLive {
            lines.append("Главная причина — нет JIT: TCI интерпретирует каждую инструкцию, загрузка в разы дольше. С legacy.js и LocalDevVPN будет быстро.")
        }
        if c.thermalSeverity >= 2 {
            lines.append("Устройство горячее: губернатор режет FPS и разрешение, загрузка тоже медленнее.")
        }
        if c.state == .booting || c.state == .downloading {
            lines.append("Чёрный экран до XFCE — норма; если процент не двигается несколько минут, скажи «диагностика».")
        }
        return lines.joined(separator: "\n")
    }

    private static func stableModeText(_ c: Context) -> String {
        let jit = CrashDoctor.launchForecast(
            mode: "jit", tunnel: c.tunnel,
            engine: c.engineKind)
        let tci = CrashDoctor.launchForecast(
            mode: "tci", tunnel: c.tunnel,
            engine: c.engineKind)
        let jitPct = Int((jit.probability * 100).rounded())
        let tciPct = Int((tci.probability * 100).rounded())
        // Prior is not history: with <3 real outcomes the
        // percentages are the Beta prior, and neither the
        // basis line nor the verdict may dress them up as
        // this device's track record.
        let thin = jit.samples.rounded() < 3
            || tci.samples.rounded() < 3
        let verdict = !c.hasTCI
            ? "TCI-близнеца в этой сборке нет, доступен только JIT."
            : thin
            ? "Истории запусков на этом устройстве ещё мало — сравнивать надёжность по ней рано; TCI медленнее, но без StikDebug и VPN, JIT быстрее, когда legacy.js выбран до запуска."
            : (tciPct >= jitPct
                ? "Стабильнее сейчас TCI без JIT (медленно, но без StikDebug и VPN); JIT быстрее, когда legacy.js выбран до запуска."
                : "По истории этого устройства JIT сейчас надёжен и намного быстрее TCI.")
        let basis = thin
            ? "данных мало, оценка в основном априорная"
            : "по истории устройства"
        return "Прогноз чистого запуска (\(basis)): JIT ≈\(jitPct)%, TCI ≈\(tciPct)% (оценка модели, не замер). \(verdict)"
    }

    /// Honest perception (Grok deep guide 3.1): no
    /// frame neural net — state from boot stage,
    /// percent and serial milestones only.
    private static func screenText(_ c: Context) -> String {
        switch c.state {
        case .running where !c.vncConnected:
            // Guest may be alive (serial) while the display
            // link is down: say which, don't promise a
            // desktop that cannot be shown.
            return "Linux запущен, но связи с экраном "
                + "(VNC) нет"
                + (c.vncPhase.isEmpty
                   ? "." : ": \(c.vncPhase).")
                + " Это не зависание гостя: приложение "
                + "само переподключается и не рвёт попытку, "
                + "пока она идёт. Если так больше минуты — "
                + "скажи «пошаговый гайд» или «скопируй "
                + "диагностику», в отчёте будет шаг, на "
                + "котором встало."
        case .running where c.bootPercent >= 100:
            return "По этапам загрузки рабочий стол XFCE уже должен быть на экране. Картинку нейросетью я не смотрю: состояние знаю по serial и процентам загрузки, а не по пикселям."
        case .booting, .downloading, .running:
            return "Linux ещё грузится: \(c.bootPercent)%"
                + (c.bootStageText.isEmpty
                    ? "." : ", этап: \(c.bootStageText).")
                + " Чёрный экран до рабочего стола — норма, особенно на TCI без JIT."
        case .error:
            return "Запуск завершился ошибкой: \(c.lastError) Скажи «пошаговый гайд» — соберу шаги под этот вылет."
        case .waitingJIT:
            return "Пауза перед запуском: проверь legacy.js и LocalDevVPN, потом «продолжи» или «запусти без JIT»."
        case .stopped:
            return "Linux выключен, экрана гостя нет. Скажи «запусти linux»."
        }
    }

    /// Offline knowledge base (Grok guide): structured
    /// LinovaVM/Alpine answers, no network, no invention
    /// beyond what the app itself documents.
    private static func knowledgeAnswer(_ text: String) -> String? {
        if contains(text, ["legacy.js", "legacy js", "скрипт jit",
                           "какой скрипт"]) {
            return "Скрипт JIT — legacy.js из StikDebug (On My iPhone → StikDebug → scripts). Выбери его в LiveContainer ДО запуска: Launch with JIT вкл, Use LiveContainer Bundle ID вкл. No file selected = вылет на первом brk. После обновления IPA назначение может слететь — перепроверь."
        }
        if contains(text, ["apk add", "apk update", "как установить пакет",
                           "установить пакет в alpine", "команды alpine",
                           "команды альпайн"]) {
            return "Alpine: apk update — обновить индекс, apk add <пакет> — установить, apk search <слово> — найти, apk del <пакет> — удалить. В госте сеть NAT; при включённом LocalDevVPN интернета телефона нет, пакеты первой установки XFCE качаются только с сетью."
        }
        if contains(text, ["что такое tci", "что такое jit",
                           "чем отличается jit", "txm"]) {
            return "JIT — быстрая компиляция гостевого кода, на iOS 27 страницы код-кэша готовит StikDebug через legacy.js (TXM не даёт приложению самому). TCI — медленный интерпретатор без JIT, StikDebug и VPN не нужны."
        }
        if contains(text, ["livecontainer", "лайвконтейнер"]) {
            return "LiveContainer: LinovaVM private (не shared), Launch with JIT вкл, скрипт legacy.js, Use LiveContainer Bundle ID вкл, запуск кнопкой Run из LiveContainer. JIT для самого LiveContainer заранее не включай, StikDebug и LocalDevVPN не закрывай до загрузки Linux."
        }
        if contains(text, ["почему нет интернета", "нет интернета",
                           "интернет пропал"]) {
            return "LocalDevVPN заворачивает трафик в локальный туннель — обычного интернета при нём нет, это нормально. Образ Alpine уже встроен в IPA, качать дистрибутив и переключать VPN больше не надо."
        }
        return nil
    }

    private static func slowReason(_ c: Context) -> String {
        if (c.state == .running || c.state == .booting)
            ? !c.guestUsesJIT : !c.jitLive {
            return "Главная причина — нет JIT: работает медленный TCI. С JIT Linux будет в разы быстрее."
        }
        if !c.thermalText.isEmpty {
            return "Похоже на нагрев: \(c.thermalText) Авто-режим и губернатор уже режут нагрузку."
        }
        if !c.governorText.isEmpty {
            return "Сейчас действует ограничение: \(c.governorText). Профиль «\(c.profileName)», \(c.cpuCores) CPU, \(c.memoryMB) МБ."
        }
        return "\(c.jitClaim). Проверь профиль «\(c.profileName)» и авто-режим: \(c.autoMode ? "включён" : "выключен"). Для тяжёлой работы подойдёт профиль «Максимальная скорость»."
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
        let wantsProfile = contains(text, ["профил", "режим"])
            || (contains(text, ["поставь", "выбери", "смени"])
                && !contains(text, ["звук", "игра", "игру"]))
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

    /// 🧠 Understanding layer: punctuation, stretched
    /// letters («запустиии»), known typos/synonyms and
    /// fuzzy keyword repair (edit distance 1, or 2 for
    /// long words). Only command keywords are repaired,
    /// free text (file names, guest commands) is matched
    /// on the raw string elsewhere, so repair can never
    /// rewrite user data. Ambiguity is NOT repaired:
    /// two equally close keywords = leave the word and
    /// let the clarification fallback ask.
    private static let synonyms: [String: String] = [
        "джит": "jit", "жид": "jit", "джыт": "jit",
        "линукс": "linux", "линух": "linux", "линкс": "linux",
        "снапшот": "снапшот", "снэпшот": "снапшот",
        "снап": "снапшот", "снимок": "снапшот",
        "рестарт": "перезапусти", "ребут": "перезапусти",
        "вруби": "включи",
        "запустить": "запусти", "стартуй": "запусти",
        "выруби": "выключи", "отруби": "выключи",
        "погаси": "выключи", "шатдаун": "выключи",
        "тормозит": "медленно", "лагает": "медленно",
        "фпс": "fps", "диагностика": "диагностику",
        "статус": "статус", "состояние": "статус",
        "пауза": "паузу", "заморозь": "паузу",
        "профайл": "профиль",
        "авторежим": "авто режим", "автопилот": "авто режим",
        "помоги": "помощь", "хелп": "помощь",
        "прив": "привет", "ку": "привет",
        "спс": "спасибо", "благодарю": "спасибо",
        "vm": "linux", "вм": "linux", "виртуалка": "linux",
        "виртуалку": "linux",
    ]

    private static let keywords = [
        "запусти", "выключи", "перезапусти", "останови",
        "снапшот", "диагностику", "статус", "профиль",
        "паузу", "медленно", "помощь", "команды",
        "привет", "спасибо", "linux", "jit", "fps",
        "продолжи", "возобнови", "скопируй",
    ]

    private static func normalize(_ raw: String) -> String {
        var text = raw.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
        // Keep «?» (question guard) and «-», drop the rest
        // of punctuation so «запусти!» and «запусти» match.
        text = String(text.map { ch in
            ch.isLetter || ch.isNumber || ch == " " || ch == "?"
                || ch == "-" || ch == "/" || ch == "." || ch == "+" || ch == ":" ? ch : " "
        })
        let words = text.split(separator: " ").map { word -> String in
            var w = String(word)
            // Stretched letters: запустиии -> запусти.
            w = w.replacingOccurrences(
                of: "(.)\\1{2,}", with: "$1",
                options: .regularExpression)
            if let synonym = synonyms[w] { return synonym }
            return repair(w)
        }
        return words.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fuzzy repair of one word against command keywords.
    /// Unique closest within threshold wins; a tie or a
    /// short word is left untouched (clarify, don't guess).
    private static func repair(_ word: String) -> String {
        guard word.count >= 4, !keywords.contains(word) else {
            return word
        }
        let limit = word.count >= 8 ? 2 : 1
        var best: String?
        var bestDistance = limit + 1
        var tied = false
        for keyword in keywords {
            let d = editDistance(word, keyword, cap: limit)
            if d < bestDistance {
                best = keyword; bestDistance = d; tied = false
            } else if d == bestDistance, d <= limit {
                tied = true
            }
        }
        return tied ? word : (best ?? word)
    }

    private static func editDistance(_ a: String, _ b: String,
                                     cap: Int) -> Int {
        let x = Array(a), y = Array(b)
        if abs(x.count - y.count) > cap { return cap + 1 }
        // Empty side: 1...0 is a Swift range trap (a
        // stretched/stripped token can normalise to "").
        if x.isEmpty || y.isEmpty {
            let d = max(x.count, y.count)
            return d > cap ? cap + 1 : d
        }
        var prev = Array(0...y.count)
        for i in 1...x.count {
            var cur = [i] + Array(repeating: 0, count: y.count)
            var rowMin = cur[0]
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1,
                             prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                rowMin = min(rowMin, cur[j])
            }
            if rowMin > cap { return cap + 1 }
            prev = cur
        }
        return prev[y.count]
    }

    /// Closest known intents for the clarification
    /// fallback: shared word prefixes, no invention.
    private static func closestHints(_ text: String) -> [String] {
        let intents: [(String, [String])] = [
            ("«статус»", ["статус", "состояние", "работает"]),
            ("«диагностика»", ["диагностик", "ошибк", "вылет", "краш"]),
            ("«запусти linux»", ["запуск", "включи", "старт"]),
            ("«выключи linux»", ["выключ", "останов", "стоп"]),
            ("«перезапусти linux»", ["перезапуск", "рестарт"]),
            ("«сделай снапшот»", ["снапшот", "снимок", "сохрани"]),
            ("«почему медленно?»", ["медлен", "тормоз", "лагает", "fps"]),
            ("«все команды»", ["команд", "умеешь", "помощь"]),
        ]
        return intents.filter { intent in
            intent.1.contains { text.contains($0) }
        }.map { $0.0 }
    }

    private static func contains(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { text.contains($0) }
    }
}
