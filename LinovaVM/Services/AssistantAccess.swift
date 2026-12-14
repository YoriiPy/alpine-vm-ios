import Foundation

/// 🔓 Full-access layer for the local AI assistant.
///
/// The assistant can read every letter the app owns — the whole
/// config as JSON, console, stability journal, crash report,
/// snapshots, shortcuts, image packs and every file in the app
/// container — and can do everything the buttons can do:
/// change any setting, drive the guest over serial, QMP
/// pause/resume/stop, snapshots, presets, shortcuts, images.
/// Honest limits: iOS sandbox (only this app's container, never
/// other apps or the system) and dangerous actions (guest shell
/// commands, restore/delete/reset/force-stop) always return
/// through the chat confirmation bar first. Nothing leaves the
/// device: no cloud, no network calls from here.
@MainActor
enum AssistantAccess {

    // MARK: - Command detection / danger classification

    // Pure text classification: nonisolated so the synchronous
    // LocalAssistant.reply can call it off the main actor.
    nonisolated private static let markers = [
        "все настройки", "всю конфигурацию", "конфиг", "журнал",
        "консоль", "лог", "файлы приложения", "список файлов",
        "прочитай файл", "удали файл", "свободное место",
        "поставь ядра", "поставь память", "поставь диск",
        "поставь fps", "поставь фпс", "приоритет fps", "приоритет фпс",
        "подними фпс", "подними fps", "полноэкранный",
        "включи звук", "выключи звук",
        "включи сеть", "выключи сеть", "разрешение ",
        "выполни в госте", "команда в гость", "гость: ",
        "ctrl+c", "контрол ц", "принудительно останови",
        "сброс образа", "сбрось образ", "список снапшотов",
        "восстанови снапшот", "удали снапшот", "заблокируй снапшот",
        "переименуй снапшот", "пресет", "установи пресет",
        "ярлыки", "запусти ярлык", "удали ярлык", "добавь ярлык",
        "образы", "установи образ", "активируй образ",
        "удали образ", "проверь образ", "первая установка",
        "спасение", "капсула сессии", "экспорт конфига",
        "сохрани свой профиль", "удали свой профиль",
        "полный доступ", "что ты можешь всё", "все команды",
    ]

    nonisolated static func isCommand(_ normalized: String) -> Bool {
        markers.contains { normalized.contains($0) }
            || GuestControl.isCommand(normalized)
            || settingToggle(normalized) != nil
    }

    /// Dangerous = can lose guest work or data. The chat shows
    /// the confirmation bar; perform() re-checks nothing — the
    /// view only calls it after the user taps «Выполнить».
    nonisolated static func dangerTitle(_ normalized: String) -> String? {
        if let guest = GuestControl.dangerTitle(normalized) {
            return guest
        }
        if normalized.contains("выполни в госте")
            || normalized.contains("команда в гость")
            || normalized.hasPrefix("гость:") {
            return "Команда в госте"
        }
        if normalized.contains("восстанови снапшот") {
            return "Восстановить снапшот"
        }
        if normalized.contains("удали снапшот") { return "Удалить снапшот" }
        if normalized.contains("удали файл") { return "Удалить файл" }
        if normalized.contains("удали образ") { return "Удалить образ" }
        if normalized.contains("удали ярлык") { return "Удалить ярлык" }
        if normalized.contains("удали свой профиль") {
            return "Удалить свой профиль"
        }
        if normalized.contains("сброс образа")
            || normalized.contains("сбрось образ") {
            return "Сбросить образ"
        }
        if normalized.contains("принудительно останови") {
            return "Принудительная остановка"
        }
        // Broad net: perform() triggers on verbs + a resolvable
        // target, so confirmation must too — exact phrases let
        // «образы, восстанови 1» delete/restore unconfirmed.
        // Guest execution and weakening protections confirm too.
        let dangerous = ["удали", "восстанови", "сбрось", "сброс",
                         "принудительно", "запусти ярлык",
                         "пресет", "первая установка", "спасение",
                         "ctrl+c", "контрол ц", "установи образ",
                         "активируй образ", "выключи безопасный",
                         "включи ssh", "включи общую папку",
                         "выключи призрак", "добавь ярлык"]
        if dangerous.contains(where: { normalized.contains($0) }) {
            return "Опасное действие: \(normalized.prefix(60))"
        }
        return nil
    }

    // MARK: - Execute

    static func perform(_ raw: String,
                        normalized: String? = nil,
                        vm: VMController) async -> String {
        let text = (normalized ?? raw.lowercased()
            .replacingOccurrences(of: "ё", with: "е"))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // ---- Linux guest control + guest logs ----
        if GuestControl.isCommand(text) {
            return await GuestControl.perform(
                raw, normalized: text, vm: vm)
        }

        // ---- Read everything, every letter ----
        if text.contains("полный доступ") || text.contains("все команды") {
            return help
        }
        if text.contains("все настройки") || text.contains("конфиг")
            || text.contains("экспорт конфига") {
            return configJSON(vm.config)
        }
        if text.contains("журнал") {
            return tail(Stability.journalText(), lines: 60,
                        empty: "Журнал пуст.")
        }
        if text.contains("консоль") || text.contains("лог") {
            return tail(vm.consoleStore.text, lines: 60,
                        empty: "Консоль пуста.")
        }
        if text.contains("свободное место") {
            let gb = Double(Stability.freeBytes()) / 1_073_741_824
            return String(format: "Свободно %.1f ГБ.", gb)
        }
        if text.contains("список файлов") || text.contains("файлы приложения") {
            return fileList()
        }
        if text.contains("прочитай файл") {
            return readFile(named: after("прочитай файл", in: raw))
        }
        if text.contains("удали файл") {
            return deleteFile(named: after("удали файл", in: raw))
        }

        // ---- Guest over serial / QMP ----
        if text.contains("выполни в госте") || text.contains("команда в гость")
            || text.hasPrefix("гость:") {
            let cmd = guestCommand(from: raw)
            guard vm.state == .running else { return "Linux не работает." }
            guard !cmd.isEmpty else { return "Пустая команда." }
            guard vm.send(cmd) else { return vm.commandDoorRefusal }
            return "Отправила в гость: \(cmd)\nОтвет смотри в консоли: спроси «консоль»."
        }
        if text.contains("ctrl+c") || text.contains("контрол ц") {
            guard vm.state == .running else {
                return "Linux не работает."
            }
            guard vm.sendControlC() else {
                return vm.commandDoorRefusal
            }
            return "Ctrl+C отправлен в гость."
        }
        if text.contains("принудительно останови") {
            guard vm.state == .running else {
                return "Linux не работает."
            }
            vm.forceStop()
            return "Принудительно останавливаю Linux."
        }
        if text.contains("первая установка") {
            guard vm.state == .running else {
                return "Linux не работает."
            }
            guard vm.runFirstSetup() else {
                return vm.commandDoorRefusal
            }
            return "Первая установка запущена в госте."
        }
        if text.contains("спасение") {
            return await vm.rescue()
        }
        if text.contains("капсула сессии") {
            return vm.sessionCapsule() != nil
                ? "Капсула сессии создана."
                : "Не удалось создать капсулу."
        }

        // ---- ⚡ FPS priority / raise FPS / fullscreen ----
        if text.contains("подними фпс") || text.contains("подними fps")
            || text.contains("поднять фпс") || text.contains("больше фпс")
            || text.contains("60 фпс") || text.contains("60 fps") {
            let applied = vm.applyProfile(.games)
            vm.config.fpsPriority = true
            vm.config.fpsTarget = 60
            vm.config.fpsLimit = 60
            vm.config.dynamicResolution = true
            vm.applyGovernor()
            return "Подняла FPS: приоритет FPS включён, цель 60, динамическое разрешение включено. \(applied) Реальный FPS сейчас: \(Int(vm.vnc.currentMeasuredFPS().rounded())) — в TCI гость может давать меньше 60, это честно."
        }
        if text.contains("полноэкран") || text.contains("fullscreen") {
            let on = !text.contains("выключ") && !text.contains("отключ")
                && !text.contains("выйти")
            vm.config.fullscreenDefault = on
            vm.fullscreenRequested = on
            return on ? "Полноэкранный режим включён."
                      : "Полноэкранный режим выключен."
        }

        // ---- Settings: numbers ----
        if let n = numberAfterSetting(in: text) {
            var cfg = vm.config
            if text.contains("ядр") {
                cfg.cpuCores = n
                cfg.sanitize()
                vm.config = cfg
                return "Ядра: \(vm.config.cpuCores). Применится при запуске."
            }
            if text.contains("память") || text.contains("ram") {
                cfg.memoryMB = n
                cfg.sanitize()
                vm.config = cfg
                return "Память: \(vm.config.memoryMB) МБ. Применится при запуске."
            }
            if text.contains("диск") {
                cfg.diskGB = n
                cfg.sanitize()
                vm.config = cfg
                return "Диск: \(vm.config.diskGB) ГБ. Применится при запуске."
            }
            if text.contains("fps") || text.contains("фпс") {
                cfg.fpsLimit = n
                if n >= 60 {
                    cfg.fpsPriority = true
                    cfg.fpsTarget = 60
                }
                cfg.sanitize()
                vm.config = cfg
                vm.applyGovernor()
                return "FPS: \(vm.config.fpsLimit == 0 ? "авто" : "\(vm.config.fpsLimit)")\(vm.config.fpsPriority ? ", приоритет FPS включён, цель \(vm.config.fpsTarget)" : ""). Реальный FPS: \(Int(vm.vnc.currentMeasuredFPS().rounded()))."
            }
            if text.contains("кэш") || text.contains("кеш")
                || text.contains("tb-size") {
                cfg.jitCacheMB = n
                cfg.sanitize()
                vm.config = cfg
                return "Кэш кода: \(vm.config.jitCacheMB) МБ. Применится при запуске."
            }
        }
        if text.contains("разрешение") {
            let presets: [(String, ResolutionPreset)] = [
                ("1920", .r1920), ("1280", .r1280), ("1152", .r1152),
                ("960", .r960), ("854", .r854), ("640", .r640),
                ("авто", .auto),
            ]
            if let hit = presets.first(where: { text.contains($0.0) }) {
                vm.config.resolution = hit.1
                return "Разрешение: \(hit.1.rawValue). Потолок экрана применится при запуске; динамическое разрешение и полный экран ходят внутри запущенного."
            }
            return "Разрешение сейчас: \(vm.config.resolution.rawValue). Скажи, например, «разрешение 960»."
        }
        if let toggle = settingToggle(text) {
            toggle.apply(&vm.config)
            let state = toggle.value(vm.config) ? "вкл" : "выкл"
            guard toggle.launchBound else {
                return "\(toggle.name): \(state)."
            }
            switch vm.state {
            case .running, .booting:
                return "\(toggle.name): \(state) сохранено, но это параметр запуска — работающий гость не изменился, применится после перезапуска приложения и Linux."
            case .downloading, .waitingJIT:
                return "\(toggle.name): \(state), подхватится этим запуском Linux."
            case .stopped, .error:
                return vm.engineHasRun
                    ? "\(toggle.name): \(state) сохранено, применится после перезапуска приложения и Linux (движок уже отработал в этом процессе)."
                    : "\(toggle.name): \(state), применится при запуске Linux."
            }
        }
        if text.contains("сохрани свой профиль") {
            return vm.saveCurrentAsCustomProfile(
                name: vm.config.customProfileName)
                ? "Свой профиль сохранён."
                : "Свой профиль не записался: после перезапуска приложения его не будет."
        }
        if text.contains("удали свой профиль") {
            return vm.deleteCustomProfile()
                ? "Свой профиль удалён."
                : "Своего профиля и так не было."
        }

        // ---- Snapshots ----
        if text.contains("список снапшотов") {
            guard !vm.snapshots.isEmpty else { return "Снапшотов нет." }
            return vm.snapshots.enumerated().map { i, s in
                "\(i + 1). \(s.name)\(s.locked ? " 🔒" : "") · \(s.diskBytes / 1_048_576) МБ"
            }.joined(separator: "\n")
        }
        if let snap = snapshot(in: text, vm: vm) {
            if text.contains("восстанови") {
                return await vm.restoreSnapshot(snap)
                    ? "Снапшот «\(snap.name)» восстановлен."
                    : "Не восстановила снапшот «\(snap.name)». Причина в консоли."
            }
            if text.contains("удали") {
                return await vm.deleteSnapshot(snap)
                    ? "Снапшот «\(snap.name)» удалён."
                    : "Не удалила снапшот «\(snap.name)»."
            }
            if text.contains("заблокируй") || text.contains("замок") {
                return vm.toggleSnapshotLock(snap)
                    ? "Замок снапшота «\(snap.name)» переключён."
                    : "Замок снапшота «\(snap.name)» не переключился."
            }
            if text.contains("переименуй") {
                let name = after(" в ", in: raw)
                guard !name.isEmpty else { return "Скажи: «переименуй снапшот 1 в имя»." }
                return vm.renameSnapshot(snap, to: name)
                    ? "Снапшот переименован в «\(name)»."
                    : "Снапшот не переименовался."
            }
        }

        // ---- Presets / shortcuts ----
        if text.contains("пресет") {
            let map: [(String, Preset)] = [
                ("xfce", .xfce), ("рабочий стол", .xfce),
                ("python", .python), ("питон", .python),
                ("компилятор", .devTools), ("git", .devTools),
                ("vs code", .codeServer), ("код сервер", .codeServer),
                ("ssh", .ssh), ("офис", .office), ("pdf", .office),
                ("медиа", .media), ("3d", .games3D), ("игр", .games),
            ]
            guard let hit = map.first(where: { text.contains($0.0) }) else {
                return "Пресеты: " + Preset.allCases
                    .map(\.rawValue).joined(separator: ", ") + "."
            }
            guard vm.state == .running else {
                return "Пресет ставится в работающем Linux. Сначала запусти VM."
            }
            guard vm.installPreset(hit.1) else {
                if vm.installActive {
                    return "Установка уже идёт: \(vm.installTitle), этап — \(vm.installStage)."
                }
                return vm.guestAcceptsCommands
                    ? "Консоль гостя недоступна — пресет не отправлен."
                    : vm.commandDoorRefusal
            }
            return "Устанавливаю пресет «\(hit.1.rawValue)» в госте, вердикт — в консоли."
                + (hit.1 == .codeServer
                   ? " После установки открой в Safari http://127.0.0.1:\(vm.codeHintPort) на этом iPhone."
                   : "")
        }
        if text.contains("ярлык") {
            if text.contains("добавь") {
                // «добавь ярлык Имя = команда»
                let body = after("добавь ярлык", in: raw)
                let parts = body.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else {
                    return "Скажи: «добавь ярлык Терминал = xfce4-terminal»."
                }
                let before = vm.guestShortcuts.count
                vm.addShortcut(name: String(parts[0])
                    .trimmingCharacters(in: .whitespaces),
                               command: String(parts[1])
                    .trimmingCharacters(in: .whitespaces))
                return vm.guestShortcuts.count > before
                    ? "Ярлык добавлен."
                    : "Ярлык не добавлен: пустое имя/команда или уже 50 ярлыков."
            }
            let all = GuestShortcut.builtins + vm.guestShortcuts
            if text.contains("удали") || text.contains("запусти") {
                guard let hit = all.first(where: {
                    text.contains($0.name.lowercased())
                }) else { return "Такого ярлыка нет. Спроси «ярлыки»." }
                if text.contains("удали") {
                    guard vm.guestShortcuts.contains(
                        where: { $0.id == hit.id }) else {
                        return "Встроенный ярлык «\(hit.name)» не удаляется."
                    }
                    vm.deleteShortcut(hit)
                    return vm.guestShortcuts.contains(
                        where: { $0.id == hit.id })
                        ? "Не удалила ярлык «\(hit.name)»."
                        : "Ярлык «\(hit.name)» удалён."
                }
                guard vm.state == .running else {
                    return "Linux не работает. Ярлык не запущен."
                }
                guard vm.launchShortcut(hit) else {
                    return vm.guestAcceptsCommands
                        ? "Консоль гостя недоступна — ярлык не запущен."
                        : vm.commandDoorRefusal
                }
                return "Команда ярлыка «\(hit.name)» отправлена в гость. Окно не подтверждено — смотри экран Linux и консоль."
            }
            return "Ярлыки: " + all.map(\.name).joined(separator: ", ") + "."
        }

        // ---- Image packs ----
        if text.contains("образ") {
            let packs = ImageStore.catalog
            if text.contains("проверь") {
                await vm.verifyActiveImage()
                return vm.imageStatus.isEmpty
                    ? "Проверка образа завершена." : vm.imageStatus
            }
            if let pack = packs.first(where: {
                text.contains($0.id) || text.contains($0.channel)
                    || text.contains($0.title.lowercased())
            }) {
                if text.contains("удали") {
                    return await vm.deleteImagePack(pack)
                        ? "Образ «\(pack.title)» удалён."
                        : "Не удалила образ «\(pack.title)». \(vm.imageStatus)"
                }
                if text.contains("активируй") {
                    return await vm.activateImagePack(pack)
                        ? "Активный образ: \(pack.title)."
                        : "Не активировала образ. \(vm.imageStatus)"
                }
                await vm.installImagePack(pack)
                return vm.imageStatus.isEmpty
                    ? "Образ «\(pack.title)» готов." : vm.imageStatus
            }
            if text.contains("сброс") || text.contains("сбрось") {
                return await vm.resetImage()
                    ? "Образ сброшен, скачается заново при запуске."
                    : "Образ не сброшен. Причина в консоли."
            }
            return packs.map {
                "\($0.title) (\($0.channel))\(vm.activeImagePackID == $0.id ? " · активный" : "")"
            }.joined(separator: "\n")
        }

        return "Не поняла. Спроси «все команды»."
    }

    static var help: String { """
    Полный доступ: читаю всё и делаю всё, что умеют кнопки.
    Читать: «все настройки», «консоль», «журнал», «список файлов», «прочитай файл имя», «список снапшотов», «ярлыки», «образы», «свободное место».
    Настройки: «поставь ядра 4», «поставь память 1024», «поставь fps 30», «включи приоритет FPS», «подними фпс», «включи полноэкранный», «разрешение 960», «включи звук», «выключи сеть» и любой тоггл настроек.
    Гость: «выполни в госте: apk add htop», «ctrl+c», «первая установка», «пресет Python», «запусти ярлык Терминал».
    \(GuestControl.help)
    Опасное подтверждаю: команда в госте, восстановить/удалить снапшот, удалить файл/образ/ярлык, сброс образа, принудительная остановка.
    """ }

    // MARK: - Settings toggles (every switch in Settings)

    struct Toggle {
        let name: String
        let keys: [String]
        /// Launch-bound toggles are frozen into the QEMU
        /// command line (VMConfig.launchBoundSignature):
        /// flipping one mid-session changes the saved
        /// config only, never the running guest, and the
        /// answer must say so instead of «вкл» = now.
        let launchBound: Bool
        let apply: (inout VMConfig) -> Void
        let value: (VMConfig) -> Bool

        // Nested in a @MainActor enum, so the memberwise init
        // would be main-actor-isolated; explicit nonisolated
        // init lets isCommand build toggles off the main actor.
        nonisolated init(name: String, keys: [String],
                         launchBound: Bool = false,
                         apply: @escaping (inout VMConfig) -> Void,
                         value: @escaping (VMConfig) -> Bool) {
            self.name = name
            self.keys = keys
            self.launchBound = launchBound
            self.apply = apply
            self.value = value
        }
    }

    nonisolated private static func settingToggle(_ text: String) -> Toggle? {
        let on = text.contains("включи") || text.contains("включить")
        let off = text.contains("выключи") || text.contains("выключить")
            || text.contains("отключи")
        guard on != off else { return nil }
        let v = on
        let table: [Toggle] = [
            Toggle(name: "Звук", keys: ["звук"],
                   launchBound: true,
                   apply: { $0.soundEnabled = v },
                   value: { $0.soundEnabled }),
            Toggle(name: "Сеть", keys: ["сеть"],
                   launchBound: true,
                   apply: { $0.enableNetwork = v },
                   value: { $0.enableNetwork }),
            Toggle(name: "Графика", keys: ["графику", "графика"],
                   launchBound: true,
                   apply: { $0.enableGraphics = v },
                   value: { $0.enableGraphics }),
            Toggle(name: "Общая папка", keys: ["общую папку", "общая папка"],
                   launchBound: true,
                   apply: { $0.enableSharedFolder = v },
                   value: { $0.enableSharedFolder }),
            Toggle(name: "SSH", keys: ["ssh", "ссш"],
                   launchBound: true,
                   apply: { $0.sshForwarding = v },
                   value: { $0.sshForwarding }),
            Toggle(name: "Буфер обмена", keys: ["буфер"],
                   apply: { $0.clipboardSync = v },
                   value: { $0.clipboardSync }),
            Toggle(name: "Призрак", keys: ["призрак", "ghost"],
                   launchBound: true,
                   apply: { $0.ghostMode = v },
                   value: { $0.ghostMode }),
            Toggle(name: "Безопасный режим", keys: ["безопасный режим"],
                   launchBound: true,
                   apply: { $0.safeMode = v },
                   value: { $0.safeMode }),
            Toggle(name: "Динамическое разрешение",
                   keys: ["динамическое разрешение"],
                   apply: { $0.dynamicResolution = v },
                   value: { $0.dynamicResolution }),
            Toggle(name: "Целочисленное масштабирование",
                   keys: ["целочисленн", "integer"],
                   apply: { $0.integerScaling = v },
                   value: { $0.integerScaling }),
            Toggle(name: "Автопауза", keys: ["автопауз"],
                   apply: { $0.autoPauseEnabled = v },
                   value: { $0.autoPauseEnabled }),
            Toggle(name: "Экономия при простое", keys: ["простое", "idle"],
                   apply: { $0.idleSaverEnabled = v },
                   value: { $0.idleSaverEnabled }),
            Toggle(name: "Приоритет FPS",
                   keys: ["приоритет fps", "приоритет фпс"],
                   apply: { $0.fpsPriority = v; if v { $0.fpsTarget = 60 } },
                   value: { $0.fpsPriority }),
            Toggle(name: "Полный экран", keys: ["полный экран", "fullscreen", "полноэкранный"],
                   apply: { $0.fullscreenDefault = v },
                   value: { $0.fullscreenDefault }),
            Toggle(name: "Всегда без JIT", keys: ["всегда без jit"],
                   launchBound: true,
                   apply: { $0.allowNoJITLaunch = v },
                   value: { $0.allowNoJITLaunch }),
            Toggle(name: "Авто-режим", keys: ["авто-режим", "авторежим"],
                   apply: { $0.autoModeEnabled = v },
                   value: { $0.autoModeEnabled }),
        ]
        return table.first { t in t.keys.contains { text.contains($0) } }
    }

    // MARK: - Helpers

    private static func configJSON(_ config: VMConfig) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(config),
              let text = String(data: data, encoding: .utf8) else {
            return "Конфиг не читается."
        }
        return text
    }

    private static func tail(_ text: String, lines: Int,
                             empty: String) -> String {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard !all.isEmpty, !text.isEmpty else { return empty }
        return all.suffix(lines).joined(separator: "\n")
    }

    private static func number(in text: String) -> Int? {
        text.split(whereSeparator: { !$0.isNumber })
            .compactMap { Int($0) }.first
    }

    private static func numberAfterSetting(in text: String)
        -> Int? {
        for marker in ["ядр", "память", "ram", "диск", "fps",
                       "фпс", "кэш", "кеш", "tb-size"] {
            guard let range = text.range(of: marker) else {
                continue
            }
            if let n = number(in: String(text[range.upperBound...])) {
                return n
            }
        }
        return nil
    }

    private static func after(_ marker: String, in raw: String) -> String {
        // Search raw itself: lowercased() can change character
        // lengths (İ), shifting indices into other scalars.
        guard let range = raw.range(of: marker,
                                    options: .caseInsensitive)
        else { return "" }
        return String(raw[range.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func guestCommand(from raw: String) -> String {
        for marker in ["выполни в госте:", "выполни в госте",
                       "команда в гость:", "команда в гость", "гость:"] {
            let rest = after(marker, in: raw)
            if !rest.isEmpty { return rest }
        }
        return ""
    }

    private static func snapshot(in text: String,
                                 vm: VMController) -> Snapshot? {
        if let n = number(in: text), vm.snapshots.indices.contains(n - 1) {
            return vm.snapshots[n - 1]
        }
        return vm.snapshots.first {
            text.contains($0.name.lowercased())
        }
    }

    // MARK: - App container files (sandbox: own container only)

    private static var documents: URL {
        FileManager.default.urls(for: .documentDirectory,
                                 in: .userDomainMask)[0]
    }

    private static func fileList() -> String {
        let fm = FileManager.default
        guard let walker = fm.enumerator(
            at: documents,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else {
            return "Файлов нет."
        }
        var lines: [String] = []
        for case let url as URL in walker {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey])
                .fileSize) ?? 0
            let rel = url.path.replacingOccurrences(
                of: documents.path + "/", with: "")
            lines.append("\(rel) · \(size / 1024) КБ")
            if lines.count >= 200 { break }
        }
        return lines.isEmpty ? "Файлов нет." : lines.joined(separator: "\n")
    }

    /// Resolve a user-named file strictly inside Documents:
    /// no `..`, no absolute paths, no escaping the container.
    private static func resolve(_ name: String) -> URL? {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !clean.contains(".."),
              !clean.hasPrefix("/") else { return nil }
        // Resolve symlinks: guest writes Shared/, a symlink
        // there must not escape Documents into the container.
        let base = documents.resolvingSymlinksInPath()
        let url = documents.appendingPathComponent(clean)
            .resolvingSymlinksInPath()
        guard url.path.hasPrefix(base.path + "/") else { return nil }
        return url
    }

    private static func readFile(named name: String) -> String {
        // Read only the cap: reading a multi-GB disk image
        // whole, then prefixing 64 KB, was a jetsam button.
        guard let url = resolve(name),
              let handle = try? FileHandle(forReadingFrom: url),
              let data = try? handle.read(upToCount: 65_537)
        else {
            return "Файл не найден: \(name)"
        }
        let capped = data.prefix(65_536)
        guard let text = String(data: capped, encoding: .utf8) else {
            return "\(name): бинарный файл, \(data.count) байт."
        }
        return text + (data.count > capped.count
            ? "\n…обрезано на 64 КБ." : "")
    }

    private static func deleteFile(named name: String) -> String {
        // Regular files only: deleting a folder here was a
        // recursive tree wipe under a generic title.
        guard let url = resolve(name),
              (try? url.resourceValues(forKeys: [.isRegularFileKey])
                .isRegularFile) == true else {
            return "Файл не найден: \(name)"
        }
        do {
            try FileManager.default.removeItem(at: url)
            return "Файл удалён: \(name)"
        } catch {
            return "Не удалось удалить: \(error.localizedDescription)"
        }
    }
}
