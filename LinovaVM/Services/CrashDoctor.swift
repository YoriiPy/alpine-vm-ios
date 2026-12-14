import Foundation

/// 🩺 CrashDoctor: local AI diagnostics for engine crashes.
/// Honest naming, same as AutoPilot: not a neural network,
/// no cloud — a weighted hypothesis model over the persisted
/// launch-stage marker, plus a fault-injection simulation
/// that enumerates launch-state combinations and checks
/// which crash paths the current gates still let through.
/// The user-facing error stays one minimal line
/// (JITManager.crashExplanation); this file produces the
/// detailed low-level report for the journal/export, i.e.
/// for the developer, not for the error screen.
enum CrashDoctor {
    struct Hypothesis {
        var kind: String = "unknown"
        var title: String
        var score: Int          // relative rank, NOT probability
        var evidence: [String]
        var evidenceAgainst: [String] = []
        var mechanism: String
        /// Concrete next step for this hypothesis
        /// (Grok guide: action lives in the hypothesis,
        /// not in a separate generic plan).
        var action: String = ""
    }

    /// Parse "qemu_init engine=dual mode=jit pTraced=true …"
    /// into fields. accel= contains commas, never spaces, so
    /// space-splitting is exact for the marker Engine writes.
    static func parse(_ stage: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in stage.prefix(4096).split(separator: " ") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eq].prefix(32))
            guard out[key] == nil, out.count < 64 else { continue }
            out[key] = String(
                part[part.index(after: eq)...].prefix(128))
        }
        return out
    }

    private static func tbMB(_ f: [String: String]) -> Int? {
        guard let accel = f["accel"],
              let r = accel.range(of: "tb-size=") else { return nil }
        let digits = accel[r.upperBound...]
            .prefix(while: { $0.isNumber }).prefix(6)
        return Int(digits)
    }

    /// Ranked hypotheses for one concrete crash marker.
    /// Every rule cites the exact marker fields that fired
    /// it; a hypothesis with no evidence is never emitted.
    /// Ring of the last crash markers (newest last),
    /// persisted by recordCrash. Sequence matters:
    /// jit crash -> tci crash is a different class
    /// than either alone (both engines dead = common
    /// cause, advising the other mode is ping-pong).
    static func markerHistory() -> [String] {
        (UserDefaults.standard.stringArray(
            forKey: "crashMarkerHistory") ?? [])
            .suffix(10).map { String($0.prefix(1024)) }
    }

    private static func pushHistory(_ stage: String) {
        guard stage.hasPrefix("qemu_init")
            || stage.hasPrefix("pre_qemu_init") else { return }
        var h = markerHistory()
        let s = String(stage.prefix(1024))
        if h.last != s { h.append(s) }
        UserDefaults.standard.set(Array(h.suffix(10)),
                                  forKey: "crashMarkerHistory")
    }

    /// Bounded feedback weights (Grok AI guide): the user
    /// can say «помогло» / «не то» in chat and the ranking
    /// nudges by at most ±12 — feedback can reorder close
    /// hypotheses, never invent one or bury a hard gate
    /// rule (score 88-90) under a weak one.
    private static let feedbackKinds: Set<String> = [
        "bothEngines", "tunnelFresh", "script", "tunnel",
        "gate", "tci", "memory", "sound", "gpu",
        "invariant", "marker", "sequenceRepeat",
        "breakerToTCI", "patternRepeat",
        "stderrDevice", "stderrSocket", "stderrSplitwx",
        "stderrOptionalDevice", "stderrMemory", "stderrArgv",
        "other",
    ]

    /// Decay (deep-II topic 06): a verdict from an old
    /// version must not anchor ranking forever — the
    /// adjustment walks 1 point per week back to zero.
    /// Pure so the table is checkable without a device.
    static func decayedFeedback(value: Int,
                                ageDays: Double) -> Int {
        let v = min(12, max(-12, value))
        guard v != 0, ageDays > 0, ageDays.isFinite else {
            return v
        }
        let steps = Int(ageDays / 7)
        if v > 0 { return max(0, v - steps) }
        return min(0, v + steps)
    }

    static func feedbackAdjustment(kind: String) -> Int {
        guard feedbackKinds.contains(kind) else { return 0 }
        let defaults = UserDefaults.standard
        let v = defaults.integer(
            forKey: "crashDoctorFeedback.\(kind)")
        // Weights stored before decay existed have no date:
        // treat as fresh until the next feedback stamps one,
        // never silently zero the user's verdict on update.
        let stamp = defaults.double(
            forKey: "crashDoctorFeedbackAt.\(kind)")
        guard stamp > 0 else { return min(12, max(-12, v)) }
        let ageDays = (Date().timeIntervalSince1970 - stamp)
            / 86_400
        return decayedFeedback(value: v, ageDays: ageDays)
    }

    @discardableResult
    static func recordFeedback(kind: String,
                               helpful: Bool) -> Int {
        guard feedbackKinds.contains(kind) else { return 0 }
        let next = min(12, max(-12,
            feedbackAdjustment(kind: kind) + (helpful ? 3 : -3)))
        UserDefaults.standard.set(
            next, forKey: "crashDoctorFeedback.\(kind)")
        UserDefaults.standard.set(
            Date().timeIntervalSince1970,
            forKey: "crashDoctorFeedbackAt.\(kind)")
        return next
    }

    /// Reset learning (100-guides topics 095/098): feedback
    /// weights and marker history go; the last report stays
    /// so a Shopi report is not lost by resetting.
    static func resetLearning() {
        for kind in feedbackKinds {
            UserDefaults.standard.removeObject(
                forKey: "crashDoctorFeedback.\(kind)")
            UserDefaults.standard.removeObject(
                forKey: "crashDoctorFeedbackAt.\(kind)")
        }
        UserDefaults.standard.removeObject(
            forKey: "crashMarkerHistory")
    }

    /// AI metrics (topics 037/038): honest counts from this
    /// device only — no invented top-1 accuracy without
    /// labelled outcomes.
    static func metricsText() -> String {
        let tuned = feedbackKinds
            .map { ($0, feedbackAdjustment(kind: $0)) }
            .filter { $0.1 != 0 }
            .sorted { abs($0.1) > abs($1.1) }
        var lines = ["Метрики локального ИИ (только это устройство):",
                     "· маркеров вылетов в истории: \(markerHistory().count) из 10",
                     "· гипотез с поправкой фидбека: \(tuned.count)"]
        for (kind, adj) in tuned.prefix(5) {
            lines.append("· \(kind): \(adj > 0 ? "+" : "")\(adj) из ±12")
        }
        lines.append("Поправки сами затухают к нулю: 1 пункт в неделю, старый вердикт не держит ранжирование вечно.")
        lines.append("Точность топ-1 честно не считаю: нет размеченных исходов, только твой фидбек «помогло / не то».")
        return lines.joined(separator: "\n")
    }

    /// What the AI stores (topics 096/097): local only.
    static func privacyText() -> String {
        """
        Что хранит локальный ИИ — всё только на этом iPhone, облака нет:
        · последние 10 маркеров вылетов и последний диагноз;
        · поправки весов гипотез от твоего фидбека (±12);
        · журнал аварий и хвост stderr QEMU для отчёта Шопи.
        Отчёт Шопи уходит только по твоей кнопке или в адрес, который ты сам ввёл и включил. Сбросить обучение: скажи «сбрось обучение» или кнопка в Настройки → Стабильность.
        """
    }

    /// Self-diagnostics integrity (deep-II topic 19):
    /// the AI checks its own inputs, not just its rules —
    /// a missing journal/stderr/report is named honestly
    /// instead of a confident diagnosis from nothing.
    static func selfCheckLines() -> [String] {
        func sizeText(_ url: URL) -> String {
            let attrs = try? FileManager.default
                .attributesOfItem(atPath: url.path)
            guard let size = attrs?[.size] as? NSNumber else {
                return "нет файла"
            }
            return "\(size.intValue / 1024) КБ"
        }
        let stderr = URL(fileURLWithPath: NSHomeDirectory()
            + "/Documents/qemu-stderr.log")
        let report = UserDefaults.standard
            .string(forKey: "lastCrashDoctorReport")
        return [
            "· журнал аварий: \(sizeText(Stability.journalURL))",
            "· stderr QEMU: \(sizeText(stderr))",
            "· последний отчёт диагноза: \(report == nil ? "нет" : "есть")",
            "· история маркеров: \(markerHistory().count) из 10",
        ]
    }

    /// Top hypothesis kind of the last recorded crash —
    /// the target of chat feedback («помогло» / «не то»).
    static func lastTopKind() -> String? {
        guard let saved = UserDefaults.standard
            .string(forKey: "lastCrashDoctorReport") else {
            return nil
        }
        for line in saved.split(separator: "\n")
        where line.hasPrefix("Маркер: ") {
            let stage = String(line.dropFirst("Маркер: ".count))
            return diagnose(stage: stage).first?.kind
        }
        return nil
    }

    /// Last recorded crash marker from the saved report,
    /// for the personal guide and chat context.
    static func lastStage() -> String? {
        guard let saved = UserDefaults.standard
            .string(forKey: "lastCrashDoctorReport") else {
            return nil
        }
        for line in saved.split(separator: "\n")
        where line.hasPrefix("Маркер: ") {
            return String(line.dropFirst("Маркер: ".count))
        }
        return nil
    }

    static func lastTopTitle() -> String {
        guard let stage = lastStage(),
              let top = diagnose(stage: stage).first else {
            return ""
        }
        return top.title
    }

    /// Compact launch history for chat context
    /// (Grok deep guide 1.1.3): modes of the last
    /// recorded crashes, oldest to newest.
    static func recentLaunchSummary() -> String {
        let hist = markerHistory()
        guard !hist.isEmpty else { return "" }
        let modes = hist.map { parse($0)["mode"] ?? "?" }
        return "последние вылеты: "
            + modes.joined(separator: " → ")
            + " (всего маркеров: \(hist.count))"
    }

    /// Journal keyword signals (Grok deep guide
    /// 1.1.1.2): direct witnesses in the journal tail
    /// that raise the matching hypothesis class.
    static func journalSignals(_ journal: String) -> [String] {
        let j = journal.lowercased()
        var out: [String] = []
        if j.contains("circuit breaker")
            || j.contains("предохранитель") {
            out.append("circuit-breaker")
        }
        if j.contains("tci-resolve") { out.append("tci-resolve") }
        if j.contains("pre-qemu_init")
            || j.contains("pre_qemu_init") {
            out.append("pre-qemu_init")
        }
        if j.contains("blocked") { out.append("gate-blocked") }
        if j.contains("tunnel") && j.contains("changed") {
            out.append("tunnel-changed")
        }
        return out
    }

    /// Personal 3-5 step guide for one crash
    /// (Grok deep guide 5.6): steps follow the top
    /// hypothesis kind, not a generic checklist.
    static func personalGuide(stage: String) -> [String] {
        guard let top = diagnose(stage: stage).first else {
            return ["Записанного вылета нет: запусти Linux, а при вылете скажи «пошаговый гайд»."]
        }
        var steps = ["Диагноз ИИ: \(top.title)."]
        switch top.kind {
        case "script", "tunnelFresh":
            steps += [
                "1. В LiveContainer проверь: Launch with JIT вкл, JIT Launch Script = legacy.js (не No file selected), Use LiveContainer Bundle ID вкл.",
                "2. Другой VPN выключи, LocalDevVPN включи и подожди 10 секунд, VPN больше не трогай.",
                "3. Запусти LinovaVM кнопкой Run из LiveContainer, StikDebug не закрывай до рабочего стола.",
            ]
        case "tunnel", "gate":
            steps += [
                "1. Выключи чужой VPN, включи LocalDevVPN.",
                "2. Подожди 10 секунд после включения туннеля.",
                "3. Запусти из LiveContainer; если снова вылет — скажи «запусти без JIT».",
            ]
        case "breakerToTCI", "bothEngines", "patternRepeat",
             "sequenceRepeat", "tci":
            steps += [
                "1. Не повторяй тот же запуск и не переключай JIT↔TCI туда-сюда.",
                "2. Скажи в чате «почини запуск» — применю режим выживания.",
                "3. Нажми «Отправить Шопи» на экране ошибки: нужен stderr QEMU.",
                "4. Проверь обновление LinovaVM.",
            ]
        case "stderrArgv", "stderrDevice",
             "stderrOptionalDevice":
            steps += [
                "1. Это несовместимость argv QEMU в самой LinovaVM, не legacy.js и не VPN: настройки запуска её не починят.",
                "2. Проверь обновление LinovaVM — фикс должен убрать несовместимое свойство устройства.",
                "3. Нажми «Отправить Шопи»: точная строка stderr называет устройство и свойство.",
            ]
        case "memory", "stderrMemory":
            steps += [
                "1. Закрой тяжёлые приложения и дай устройству остыть.",
                "2. Поставь профиль «Экономия батареи» или «Холодный».",
                "3. Запусти снова; при повторе пришли отчёт Шопи.",
            ]
        default:
            steps += [
                "1. \(top.action)",
                "2. Если повторяется — «почини запуск» в чате ИИ.",
                "3. Пришли отчёт кнопкой «Отправить Шопи».",
            ]
        }
        steps.append("После попытки скажи «помогло» или «не то» — вес гипотезы скорректируется (максимум ±12).")
        return steps
    }

    static func personalGuideForLastCrash() -> [String] {
        guard let stage = lastStage() else {
            return ["Записанного вылета пока нет. При вылете я соберу гайд именно под твой маркер, туннель и историю."]
        }
        return personalGuide(stage: stage)
    }

    /// Tail of QEMU stderr, capped: error_fatal writes the
    /// exact reason there before dying in qemu_init.
    static func qemuStderrTail() -> String? {
        let path = NSHomeDirectory()
            + "/Documents/qemu-stderr.log"
        guard let data = try? Data(contentsOf:
                URL(fileURLWithPath: path)),
              !data.isEmpty else { return nil }
        return String(decoding: data.suffix(4000),
                      as: UTF8.self)
    }

    static func diagnose(stage: String) -> [Hypothesis] {
        // Live diagnosis reads the journal tail + QEMU
        // stderr: error_fatal names the exact device or
        // socket, the marker alone never could.
        let journal = String(Stability.journalText().suffix(6000))
        let errPath = NSHomeDirectory()
            + "/Documents/qemu-stderr.log"
        let stderr = (try? String(contentsOfFile: errPath,
                                   encoding: .utf8)) ?? ""
        return diagnose(stage: stage, history: markerHistory(),
                        journal: journal,
                        stderr: String(stderr.suffix(4000)))
    }

    static func diagnose(stage: String,
                         history: [String]) -> [Hypothesis] {
        diagnose(stage: stage, history: history,
                 journal: "", stderr: "")
    }

    static func diagnose(stage: String,
                         history: [String],
                         journal: String,
                         stderr: String,
                         feedback: [String: Int]? = nil)
        -> [Hypothesis] {
        let f = parse(stage)
        let mode = f["mode"] ?? "?"
        let traced = f["pTraced"] ?? f["debuggerNow"]
        let cs = f["csDebugged"]
        let tunnel = f["tunnel"]
        let iosMajor = Int((f["ios"] ?? "").split(separator: ".")
            .first ?? "") ?? 0
        let txm = iosMajor >= 26
            || (iosMajor == 0 && f["app"] != nil)
        let engine = f["engine"] ?? "?"
        let ram = Int(f["ramMB"] ?? "") ?? 0
        let cores = Int(f["cores"] ?? "") ?? 0
        let attempt = Int(f["attempt"] ?? "") ?? 1
        let ladder = Int(f["ladder"] ?? "") ?? 0
        let tb = tbMB(f)
        var hs: [Hypothesis] = []

        // Sequence rule: previous crash in the OTHER
        // mode. Both engines died in qemu_init, so the
        // cause is common (image/devices/memory/host),
        // not the script and not the twin alone.
        let prevModes = history.dropLast().compactMap {
            parse($0)["mode"]
        }
        if (mode == "jit" || mode == "tci"),
           let prev = prevModes.last,
           prev != mode, prev == "jit" || prev == "tci" {
            hs.append(Hypothesis(
                kind: "bothEngines",
                title: "Оба движка вылетали в qemu_init (\(prev) → \(mode)): причина общая",
                score: 88,
                evidence: ["prevMode=\(prev)", "mode=\(mode)",
                           "history=\(history.count) маркеров"],
                mechanism: "JIT и TCI — разные бинарники с разными путями инициализации. Если оба умирают в qemu_init, советовать обратный режим бессмысленно (пинг-понг крашей): искать общее — образ Alpine, устройства гостя, память/jetsam, хост LiveContainer. Точный виновник — в stderr QEMU и строке engine image (dladdr) в отчёте.",
                action: "Не переключай режим туда-сюда. Пришли отчёт Шопи со stderr; проверь обновление LinovaVM."))
        }
        // Fresh tunnel: debugserver may not be up yet
        // after LocalDevVPN returned (VPN swap scenario).
        if mode == "jit", traced == "true",
           tunnel?.hasPrefix(LaunchConstants.tunnelPrefix) == true,
           let age = Int(f["tunnelAge"] ?? ""), age < LaunchConstants.freshTunnelDiagnosisSeconds {
            hs.append(Hypothesis(
                kind: "tunnelFresh",
                title: "Краш сразу после возврата туннеля LocalDevVPN",
                score: 86,
                evidence: ["tunnel=\(tunnel ?? "?")",
                           "tunnelAge=\(age)s"],
                mechanism: "Туннель поднялся меньше 10 с назад: адрес 10.7.* уже есть, а debugserver StikDebug мог ещё не ответить на brk подготовки код-кэша. Классический сценарий обмена VPN ради скачивания; встроенный образ (1.5.30) убирает сам обмен.",
                action: "Подожди 10 с после включения LocalDevVPN, не трогай VPN и запусти снова."))
        }

        if mode == "jit", traced == "true",
           tunnel?.hasPrefix(LaunchConstants.tunnelPrefix) == true,
           engine != "extract", txm {
            hs.append(Hypothesis(
                kind: "script",
                title: "Скрипт JIT не обработал brk подготовки код-кэша",
                score: 82,
                evidence: ["mode=jit", "pTraced=true",
                           "tunnel=\(tunnel ?? "?")", "engine=\(engine)"],
                mechanism: "Отладчик и туннель живы, значит гейт честно пропустил. Дальше QEMU (форк UTM) в tcg/region.c делает brk #0x69 (legacy) и при сентинеле отказа повторяет brk #0xf00d (universal): скрипт StikDebug обязан через debugserver подготовить исполняемые страницы код-кэша (TXM не даёт процессу сделать это самому). Если скрипт не запущен, не тот или умер до «Продолжить», регион остаётся неподготовленным, QEMU результат brk не проверяет и умирает на первом же TB внутри qemu_init — при живых P_TRACED/CS_DEBUGGED, как в маркере. Имя скрипта из процесса не видно, поэтому это гипотеза, а не факт."))
        }
        if mode == "jit", traced == "true", let tunnel,
           !tunnel.hasPrefix(LaunchConstants.tunnelPrefix), engine != "extract", txm {
            hs.append(Hypothesis(
                kind: "tunnel",
                title: "Мёртвый туннель при живом P_TRACED",
                score: tunnel == "none" ? 88 : 74,
                evidence: ["mode=jit", "pTraced=true",
                           "tunnel=\(tunnel ?? "нет поля")"],
                mechanism: "P_TRACED переживает смерть туннеля: LocalDevVPN выключили или заменили другим VPN после подключения StikDebug. Флаг отладчика остался, а debugserver, который должен ответить на brk #0x69/#0xf00d и подготовить страницы, недостижим. Код-кэш не подготовлен, первый TB — фолт в qemu_init. tunnel=other-utun — чужой VPN, а не LocalDevVPN: такой маркер означает сборку до фикса гейта (isReadyNow пропускал любой utun) либо гонку между проверкой и qemu_init; теперь гейт требует именно 10.7.*, без него запуск уходит в TCI."))
        }
        if mode == "jit", traced == "false",
           engine != "extract", txm {
            hs.append(Hypothesis(
                kind: "gate",
                title: "JIT-движок вошёл в qemu_init без отладчика (гонка гейта)",
                score: 90,
                evidence: ["mode=jit", "pTraced=false",
                           "csDebugged=\(cs ?? "?")",
                           "tunnel=\(tunnel)"],
                mechanism: "На TXM (iOS 26/27) source-движок без отладчика физически не стартует: страницы код-кэша некому подготовить. Раз маркер записан с pTraced=false, отладчик отвалился между проверкой гейта в контроллере и финальным гейтом Engine, либо гейт обошли. CS_DEBUGGED при этом может оставаться true (он не сбрасывается после detach) и не должен открывать гейт сам."))
        }
        if mode == "tci" {
            let splitOff = f["accel"]?.contains("split-wx=off") == true
            hs.append(Hypothesis(
                kind: "tci",
                title: splitOff
                    ? "Падение TCI-близнеца после split-wx фикса"
                    : "TCI без split-wx=off: RX/vmremap error_fatal",
                score: splitOff ? 45 : 90,
                evidence: ["mode=tci", "engine=\(engine)",
                           "accel=\(f["accel"] ?? "?")"],
                evidenceAgainst: splitOff
                    ? ["accel содержит split-wx=off"] : [],
                mechanism: "TCI не генерирует код; splitwx в форке по умолчанию выключен, но при split-wx=on интерпретатор умирает error_fatal в qemu_init. Явный split-wx=off в accel TCI — страховка; JIT наоборот требует split-wx=on для brk-протокола legacy.js (1.5.25). Остальные кандидаты: dlopen в JIT-образ (ловят dladdr+RTLD_NOW), флаги threaded TCI, устройства гостя."))
        }
        let avail = Int(f["availMB"] ?? "")
        let planned = min(ram, 8192) + min(tb ?? 0, 1024) + 192
        if let avail, avail > 0, planned > avail {
            let pages = min(tb ?? 0, 4096) * 1024 / 16
            hs.append(Hypothesis(
                kind: "memory",
                title: "Давление памяти / размер код-кэша",
                score: 65,
                evidence: ["ramMB=\(ram)", "tb-size=\(tb ?? 0)",
                           "availMB=\(avail)",
                           "planned+reserve=\(planned)"],
                mechanism: "RAM гостя + код-кэш tb-size рядом с лимитом jetsam: процесс могут убить по памяти, а не по фолту. Для JIT tb-size ещё и цена подготовки: \(tb ?? 0) МБ = \(pages) страниц по 16 КБ, каждую готовит отладчик через debugserver — большой кэш дольше и хрупче на старте."))
        }
        if f["sound"] == "true" {
            hs.append(Hypothesis(
                kind: "sound",
                title: "Опциональное устройство звука в инициализации",
                score: 35,
                evidence: ["sound=true"],
                mechanism: "virtio-sound открывает FIFO до qemu_init. Лестница отключает звук на ступени 1; повтор там исключает звук."))
        }
        if f["gpu"] == "virgl" || f["gpu"] == "venus" {
            hs.append(Hypothesis(
                kind: "gpu",
                title: "Экспериментальная GPU-графика в инициализации",
                score: 55,
                evidence: ["gpu=\(f["gpu"] ?? "?")"],
                mechanism: "VirGL/Venus требует GPU-сборку движка; на dual/source устройство может отсутствовать. Safe mode форсит программную графику."))
        }
        if attempt >= 3 {
            hs.append(Hypothesis(
                kind: "invariant",
                title: "Повторные попытки: причина вне урезаемых параметров",
                score: 60,
                evidence: ["attempt=\(attempt)",
                           "ladder=\(ladder)",
                           "cpu=\(f["cpu"] ?? "?")",
                           "minimal=\(f["minimal"] ?? "?")"],
                mechanism: "Попытка \(attempt) при ступени лестницы \(ladder). Предыдущий маркер здесь не сравнивается, поэтому одинаковая причина не доказана; но ресурсы уже урезаны, и другой эксперимент информативнее дальнейшего урезания."))
        }
        // Sequence: same mode crashing repeatedly is its
        // own class — the experiment is not changing, so
        // repeating it only re-proves the same death.
        let sameMode = history.filter {
            parse($0)["mode"] == mode
        }.count
        if (mode == "jit" || mode == "tci"), sameMode >= 2,
           !hs.contains(where: { $0.kind == "bothEngines" }) {
            hs.append(Hypothesis(
                kind: "sequenceRepeat",
                title: "Серия вылетов одного режима (\(mode) ×\(sameMode))",
                score: 70,
                evidence: ["mode=\(mode)",
                           "sameModeHistory=\(sameMode)"],
                mechanism: "Один и тот же режим умирает повторно: лестница урезает ресурсы, но класс причины не меняется. Дальше информативен не ещё один такой же запуск, а stderr QEMU, смена класса эксперимента (другой режим один раз, безопасный режим, обновление) или отчёт разработчику.",
                action: "Не повторяй тот же запуск. Пришли отчёт со stderr или включи режим выживания в чате ИИ."))
        }
        // Breaker -> TCI (Grok deep guide 1.2.1): the
        // journal proves the JIT circuit breaker sent
        // this launch to the twin, and the twin died
        // too. More specific than bothEngines: the
        // experiment class must change, not the mode.
        let signals = journalSignals(journal)
        if mode == "tci", prevModes.last == "jit",
           signals.contains("circuit-breaker") {
            hs.append(Hypothesis(
                kind: "breakerToTCI",
                title: "Предохранитель JIT перевёл запуск на TCI, и TCI тоже вылетел",
                score: 91,
                evidence: ["prevMode=jit", "mode=tci",
                           "журнал: circuit-breaker"],
                mechanism: "JIT умер на brk, предохранитель честно увёл следующий запуск в TCI, но интерпретатор тоже не дошёл до гостя. Значит, причина не только в скрипте StikDebug: общее для обоих движков — устройства гостя, образ, память/jetsam или хост LiveContainer. Точный виновник — в stderr QEMU.",
                action: "Не переключай режим туда-сюда. Режим выживания в чате и отчёт Шопи со stderr."))
        }
        // Repeating user pattern (Grok deep guide
        // 1.2.3): the exact same signature crashed
        // 3+ times — the pattern itself is the news.
        let sameSignature = history.filter {
            signature($0) == signature(stage)
        }.count
        if sameSignature >= 3 {
            hs.append(Hypothesis(
                kind: "patternRepeat",
                title: "Повторяющийся паттерн: та же подпись вылета ×\(sameSignature)",
                score: 87,
                evidence: ["signature=\(signature(stage))",
                           "sameSignatureHistory=\(sameSignature)"],
                mechanism: "Режим, класс туннеля и движок совпадают в трёх и более вылетах: условия запуска воспроизводят смерть детерминированно. Менять надо условия (скрипт/туннель/профиль/обновление), а не повторять попытку.",
                action: "Сделай шаги персонального гайда в чате («пошаговый гайд») и пришли отчёт, если паттерн повторится."))
        }
        // Stderr evidence ONLY (Grok guide, corrected
        // 1.5.39): error_fatal text is the only witness
        // that names the device/property that died. The
        // journal must NOT be searched here — it contains
        // the full QEMU argv, so "split-wx=on",
        // "virtio-balloon", "virtio-sound" etc. are
        // present on EVERY launch and the old
        // stderr-or-journal match invented a split-wx
        // diagnosis (rank 88, top) for the 1.5.38 crash
        // whose stderr actually named
        // virtio-pci.disable-legacy. Journal keyword
        // signals stay separate (journalSignals above).
        let err = stderr.lowercased()
        func stderrRule(_ kind: String, _ title: String,
                        _ needles: [String], _ score: Int,
                        _ mechanism: String,
                        _ action: String) {
            guard let hit = needles.first(where: {
                err.contains($0)
            }) else { return }
            hs.append(Hypothesis(
                kind: kind, title: title, score: score,
                evidence: ["stderr QEMU содержит «\(hit)»"],
                mechanism: mechanism, action: action))
        }
        stderrRule("stderrArgv",
                   "stderr QEMU: несовместимое свойство устройства в argv",
                   ["can't apply global",
                    "disable-legacy=on: property",
                    "property 'virtio-"], 96,
                   "QEMU отказался применить свойство из argv и умер до гостя: -global virtio-pci.disable-legacy=on применяется ко всем подклассам virtio-pci, а modern-only/non-transitional устройства (virtio-net-pci-non-transitional и др.) свойства disable-legacy не имеют. Это баг argv LinovaVM, не legacy.js, не туннель и не split-wx: JIT-гейт честно пропустил, QEMU умер на создании устройств. Фикс — убрать global (устройства и так modern-only / договариваются о virtio 1.x), а не советы пользователю.",
                   "Обнови LinovaVM; пришли отчёт со stderr, если повторяется.")
        stderrRule("stderrVNCExclusivity",
                   "Вылет Swift в рукопожатии VNC: движок уже был жив",
                   ["fatal access conflict", "refillrecvbuffer"], 97,
                   "qemu_init уже вернул 0, QMP был готов. Процесс убивает не QEMU и не legacy.js, а Swift: refillRecvBuffer держал буфер приёма эксклюзивно и одновременно читал тот же массив. Ловушка срабатывает в рукопожатии VNC, до первого кадра. TCI идёт тем же клиентом и падает так же. Исправлено в 1.5.54: ёмкость читается до займа буфера.",
                   "Обнови LinovaVM до 1.5.54 или новее. «Всегда без JIT» этот вылет не лечит.")
        stderrRule("stderrSplitwx",
                   "stderr QEMU называет split-wx путь",
                   ["split-wx", "splitwx", "jit split"], 88,
                   "QEMU сам написал про split-wx: для JIT нужен split-wx=on и живой legacy.js, для TCI — split-wx=off. Это прямое доказательство, а не вывод по маркеру.",
                   "Проверь legacy.js до запуска с JIT; без JIT запускай TCI.")
        stderrRule("stderrDevice",
                   "stderr QEMU: устройство гостя не создалось",
                   ["unknown device", "device not found",
                    "no such device", "unknown property"], 86,
                   "QEMU отказался создать устройство или свойство из argv: сборка движка не содержит его или опция несовместима. Лестница ресурсов это не чинит — нужен фикс argv/сборки или минимальные устройства ступени 4.",
                   "Пришли отчёт со stderr; попробуй безопасный режим.")
        stderrRule("stderrSocket",
                   "stderr QEMU: сокет/порт не открылся",
                   ["failed to bind", "address already in use",
                    "unix socket", "could not open socket"], 84,
                   "Serial/QMP/QGA сокет или VNC/SSH порт не открылся до инициализации гостя. В LiveContainer пути длинные, порты могут быть заняты прошлым процессом.",
                   "Полностью закрой приложение и запусти снова; пришли отчёт, если повторяется.")
        stderrRule("stderrOptionalDevice",
                   "stderr QEMU: опциональное устройство (balloon/QGA/звук)",
                   ["virtio-balloon-pci: failed",
                    "guest_agent: failed",
                    "virtio-sound-pci: failed"], 80,
                   "Умерло опциональное устройство, без которого Linux мог бы жить. Такие устройства включаются только после доказанной загрузки именно поэтому.",
                   "Безопасный режим или обновление LinovaVM; пришли отчёт со stderr.")
        stderrRule("stderrMemory",
                   "stderr QEMU: не хватило памяти при инициализации",
                   ["cannot allocate memory", "out of memory",
                    "failed to allocate",
                    "could not allocate dynamic translator buffer",
                    "cannot set up guest memory", "mmap failed"], 86,
                   "Аллокация QEMU упала внутри qemu_init: RAM гостя + код-кэш + устройства рядом с лимитом jetsam LiveContainer.",
                   "Профиль полегче: меньше RAM и ядер, закрой тяжёлые приложения.")
        if f.isEmpty || f["mode"] == nil {
            hs.append(Hypothesis(
                kind: "marker",
                title: "Маркер неполный (старая сборка или kill вне движка)",
                score: 50,
                evidence: ["stage=\(stage.prefix(80))"],
                mechanism: "В маркере нет полей mode/engine: либо сборка старше подробного маркера, либо приложение убили вне qemu_init (jetsam, сворачивание, LiveContainer). Диагностика по такому маркеру честно ограничена."))
        }
        hs.append(Hypothesis(
            kind: "other",
            title: "Другая причина вне модели",
            score: 25,
            evidence: ["маркер не содержит сигнала смерти, PC и stderr QEMU"],
            mechanism: "Модель видит только поля маркера. Jetsam, баг движка, образ, порт и устройство могут выглядеть одинаково."))
        // History is reported separately in report(); adding
        // the same boost to every hypothesis changed nothing
        // except pretending the model had learned a cause.
        for i in hs.indices where hs[i].action.isEmpty {
            hs[i].action = defaultAction(kind: hs[i].kind)
        }
        // Feedback nudges ranking within ±12 (see
        // feedbackAdjustment); evidence says so out loud
        // instead of pretending the model re-derived it.
        for i in hs.indices {
            let adj = feedback?[hs[i].kind]
                ?? feedbackAdjustment(kind: hs[i].kind)
            // Hard stderr/gate tiers: feedback ±5, never
            // buries a fatal witness under a weak guess.
            let cap = hs[i].score >= 88 ? 5 : 12
            let bounded = min(cap, max(-cap, adj))
            if bounded != 0 {
                hs[i].score = min(99, max(0, hs[i].score + bounded))
                hs[i].evidence.append(
                    "фидбек пользователя: \(bounded > 0 ? "+" : "")\(bounded)")
            }
        }
        var ranked = hs.sorted { $0.score > $1.score }
        if !signals.isEmpty, !ranked.isEmpty {
            ranked[0].evidence.append(
                "сигналы журнала: "
                + signals.joined(separator: ", "))
        }
        return ranked
    }

    private static func defaultAction(kind: String) -> String {
        switch kind {
        case "script":
            return "В LiveContainer выбери legacy.js ДО запуска, Launch with JIT вкл; или запусти без JIT."
        case "tunnel", "gate":
            return "Другой VPN выключи, LocalDevVPN включи, подожди 10 с, запусти из LiveContainer."
        case "tci":
            return "Проверь обновление LinovaVM; пришли отчёт со stderr QEMU."
        case "memory":
            return "Профиль полегче: меньше RAM и ядер."
        case "sound", "gpu":
            return "Выключи звук и экспериментальную графику."
        case "invariant":
            return "Не урезай дальше: пришли отчёт, причина вне параметров."
        case "marker":
            return "Пришли скрин ошибки и шаги; маркер появится после вылета."
        case "breakerToTCI", "patternRepeat":
            return "Режим выживания в чате и отчёт Шопи со stderr; режим не переключай."
        case "sequenceRepeat":
            return "Не повторяй тот же запуск: отчёт со stderr или режим выживания."
        case "stderrArgv":
            return "Обнови LinovaVM: несовместимость argv чинится в коде, не настройками."
        case "stderrVNCExclusivity":
            return "Обнови LinovaVM до 1.5.54 или новее. TCI не обходит этот вылет."
        case "stderrDevice", "stderrOptionalDevice":
            return "Безопасный режим и отчёт со stderr QEMU."
        case "stderrSocket":
            return "Полностью закрой приложение и запусти снова."
        case "stderrSplitwx":
            return "legacy.js до запуска с JIT, либо TCI без JIT."
        case "stderrMemory":
            return "Профиль полегче: меньше RAM и ядер."
        default:
            return "Пришли отчёт Шопи кнопкой на экране ошибки."
        }
    }

    /// Crash signature for pattern memory: mode + tunnel
    /// class + engine. Coarse buckets accumulate; exact
    /// RAM/cores would fragment history into singletons.
    static func signature(_ stage: String) -> String {
        let f = parse(stage)
        return signature(mode: f["mode"] ?? "?",
                         tunnel: f["tunnel"] ?? "?",
                         engine: f["engine"] ?? "?")
    }

    /// Same signature from live signals, for pre-launch
    /// forecast (AutoPilot) where no marker exists yet.
    static func signature(mode: String, tunnel: String,
                          engine: String) -> String {
        // Tunnel is irrelevant for TCI (no script to answer
        // brk): bucketing by it would fragment TCI outcomes
        // across VPN states and starve the forecast.
        let safeMode = ["jit", "tci"].contains(mode) ? mode : "unknown"
        let safeEngine = ["dual", "source", "extract", "gpu",
                          "unknown"].contains(engine)
            ? engine : "unknown"
        let tclass = safeMode == "tci" ? "any"
            : (tunnel.hasPrefix(LaunchConstants.tunnelPrefix) ? "localdev"
                : (tunnel == "none" ? "none" : "other"))
        return "crash.\(safeMode).\(tclass).\(safeEngine)"
    }

    /// Prior for the outcome forecast: TCI generates no
    /// code and needs no script, so it starts optimistic;
    /// JIT depends on an invisible StikDebug script, so it
    /// starts neutral and must earn trust from outcomes.
    private static func prior(mode: String)
        -> (ok: Double, bad: Double) {
        mode == "tci" ? (8, 1) : (2, 2)
    }

    /// Learned probability that THIS launch context
    /// (mode × tunnel class × engine) passes qemu_init
    /// cleanly, from recorded successes AND failures.
    static func launchForecast(mode: String, tunnel: String,
                               engine: String)
        -> LocalAI.OutcomeForecast {
        let p = prior(mode: mode)
        return LocalAI.outcomeForecast(
            signature(mode: mode, tunnel: tunnel, engine: engine),
            priorSuccess: p.ok, priorFailure: p.bad)
    }

    static func launchForecast(stage: String)
        -> LocalAI.OutcomeForecast {
        let f = parse(stage)
        return launchForecast(mode: f["mode"] ?? "?",
                              tunnel: f["tunnel"] ?? "?",
                              engine: f["engine"] ?? "?")
    }

    /// Explainable one-liner: estimate, uncertainty and
    /// how much device history backs it. Thin data is
    /// said out loud instead of dressed up as knowledge.
    static func forecastLine(stage: String) -> String {
        guard parse(stage)["mode"] != nil else {
            return "Прогноз чистого qemu_init: нет маркера запуска, оценивать нечего"
        }
        let fc = launchForecast(stage: stage)
        let pct = Int((fc.probability * 100).rounded())
        let lo = Int((fc.lower * 100).rounded())
        let hi = Int((fc.upper * 100).rounded())
        let n = Int(fc.samples.rounded())
        let basis = n < 3
            ? "данных мало, оценка в основном априорная"
            : "по \(n) исходам этого устройства"
        return "Прогноз чистого qemu_init для этого контекста: ≈\(pct)% (90% интервал \(lo)–\(hi)%, \(basis); подпись \(signature(stage)))"
    }

    /// Pre-launch prediction (Grok guide): warn BEFORE the
    /// user taps Start, from live signals only. Pure: the
    /// caller supplies tunnel age / memory / heat, this
    /// never touches the device or the gates themselves.
    static func launchAdvice(mode: String, tunnel: String,
                             tunnelAgeSeconds: Double,
                             availableMB: Int,
                             crashCount: Int,
                             thermalSeverity: Int) -> [String] {
        var out: [String] = []
        let fc = launchForecast(mode: mode, tunnel: tunnel,
                                engine: JITManager.engineKind)
        let pct = Int((fc.probability * 100).rounded())
        let basis = fc.samples.rounded() < 3
            ? "данных мало, оценка в основном априорная"
            : "по \(Int(fc.samples.rounded())) исходам этого устройства"
        out.append("Прогноз чистого запуска (\(mode)): ≈\(pct)% (\(basis)).")
        if mode == "jit" {
            if !tunnel.hasPrefix(LaunchConstants.tunnelPrefix) {
                out.append("⚠️ Туннель не LocalDevVPN (\(tunnel)): JIT не стартует, запуск уйдёт в медленный TCI или паузу.")
            } else if tunnelAgeSeconds
                < LaunchConstants.tunnelStabilizationSeconds {
                out.append("⚠️ Туннель только что вернулся (\(Int(tunnelAgeSeconds)) с): подожди 10 с, не трогай VPN — иначе brk может уйти в ещё не поднявшийся debugserver.")
            }
            if let breaker = jitCircuitBreakerReason() {
                out.append("⚠️ \(breaker)")
            }
        }
        if crashCount >= 2 {
            out.append("⚠️ Вылетов подряд: \(crashCount). Тот же запуск, скорее всего, повторит смерть — режим выживания или отчёт информативнее.")
        }
        if availableMB > 0, availableMB < 1500 {
            out.append("⚠️ Доступной памяти мало (\(availableMB) МБ): план будет ужат, лёгкий профиль надёжнее.")
        }
        if thermalSeverity >= 2 {
            out.append("⚠️ Устройство горячее: троттлинг и jetsam вероятнее, дай остыть или профиль «Холодный».")
        }
        if out.count == 1 {
            out.append("✅ Явных предвестников вылета нет.")
        }
        return out
    }

    /// Synthetic-marker self-test: known crash classes
    /// must classify to their kind. Deterministic, no
    /// device state (feedback forced empty), so a rule
    /// edit that breaks classification shows up in the
    /// report instead of on the user's next crash.
    static func syntheticSelfTest()
        -> (passed: Int, total: Int, failures: [String]) {
        let cases: [(String, [String], String, String, String)] = [
            ("qemu_init engine=dual mode=jit pTraced=true csDebugged=true tunnel=10.7.0.2 tunnelAge=30 ios=27.2 app=1.5.34.64",
             [], "", "", "script"),
            ("qemu_init engine=dual mode=jit pTraced=true tunnel=other-utun ios=27.2 app=1.5.34.64",
             [], "", "", "tunnel"),
            ("qemu_init engine=dual mode=jit pTraced=false tunnel=10.7.0.2 ios=27.2 app=1.5.34.64",
             [], "", "", "gate"),
            ("qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2 tunnelAge=2 ios=27.2 app=1.5.34.64",
             [], "", "", "tunnelFresh"),
            ("qemu_init engine=dual mode=tci pTraced=false tunnel=none accel=tcg,thread=multi,tb-size=16 ios=27.2 app=1.5.34.64",
             [], "", "", "tci"),
            ("qemu_init engine=dual mode=tci accel=tcg,thread=single,tb-size=16,split-wx=off ios=27.2 app=1.5.34.64",
             ["qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2",
              "qemu_init engine=dual mode=tci accel=tcg,thread=single,tb-size=16,split-wx=off ios=27.2 app=1.5.34.64"],
             "", "", "bothEngines"),
            ("qemu_init engine=dual mode=tci accel=tcg,thread=single,tb-size=16,split-wx=off ios=27.2 app=1.5.34.64",
             [], "", "qemu: unknown device 'virtio-foo'",
             "stderrDevice"),
            ("qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2 tunnelAge=30 ios=27.2 app=1.5.34.64",
             [], "", "error: jit split-wx not supported",
             "stderrSplitwx"),
            ("qemu_init engine=dual mode=tci accel=tcg,thread=single,tb-size=16,split-wx=off ios=27.2 app=1.5.35.65",
             ["qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2",
              "qemu_init engine=dual mode=tci accel=tcg,thread=single,tb-size=16,split-wx=off ios=27.2 app=1.5.35.65"],
             "jit circuit breaker: pause", "",
             "breakerToTCI"),
            // Exact 1.5.38 device crash: journal argv
            // contains split-wx=on (every launch), stderr
            // names disable-legacy. Top must be argv,
            // never the invented split-wx class.
            ("qemu_init engine=dual mode=jit pTraced=true csDebugged=true tunnel=10.7.0.2 tunnelAge=15 accel=tcg,thread=single,tb-size=32,split-wx=on ios=27.2 app=1.5.38.71",
             [],
             "argv -accel tcg,thread=single,tb-size=32,split-wx=on -global virtio-pci.disable-legacy=on -device virtio-net-pci",
             "qemu-system-aarch64: can't apply global virtio-pci.disable-legacy=on: Property 'virtio-net-pci-non-transitional.disable-legacy' not found",
             "stderrArgv"),
            // Journal argv alone is not stderr evidence:
            // split-wx in argv + empty stderr = script
            // hypothesis, not stderrSplitwx.
            ("qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2 tunnelAge=30 accel=tcg,thread=single,tb-size=32,split-wx=on ios=27.2 app=1.5.39.72",
             [],
             "argv -accel tcg,thread=single,tb-size=32,split-wx=on -device virtio-balloon-pci -device virtio-sound-pci",
             "", "script"),
            ("qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2 tunnelAge=30 ios=27.2 app=1.5.35.65",
             ["qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2",
              "qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2",
              "qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2"],
             "", "", "patternRepeat"),
        ]
        var failures: [String] = []
        for (stage, history, journal, stderr, want) in cases {
            let top = diagnose(stage: stage, history: history,
                               journal: journal, stderr: stderr,
                               feedback: [:]).first?.kind ?? "none"
            if top != want {
                failures.append("\(want) -> \(top)")
            }
        }
        return (cases.count - failures.count, cases.count,
                failures)
    }

    /// Record a real launch outcome. Success is recorded
    /// by Engine at qemu_init rc=0, failure here / at rc!=0;
    /// a gate refusal is NOT an outcome and records nothing.
    static func recordLaunchOutcome(stage: String,
                                    success: Bool) {
        let f = parse(stage)
        let p = prior(mode: f["mode"] ?? "?")
        LocalAI.recordOutcome(signature(stage), success: success,
                              priorSuccess: p.ok,
                              priorFailure: p.bad)
    }

    /// Call once per real crash recovery (VMController).
    /// Diagnose/report stay pure reads, so exporting a
    /// report never inflates the learned prior.
    static func recordQemuInitFailure(stage: String) {
        pushHistory(stage)
        let f = parse(stage)
        UserDefaults.standard.set(f["mode"] ?? "?",
                                  forKey: "lastQemuCrashMode")
        UserDefaults.standard.set(Date().timeIntervalSince1970,
                                  forKey: "lastQemuCrashAt")
        UserDefaults.standard.set(signature(stage),
                                  forKey: "lastQemuCrashSignature")
        UserDefaults.standard.set(f["minimal"] == "true",
                                  forKey: "lastQemuCrashMinimal")
        if let app = f["app"] {
            UserDefaults.standard.set(app,
                                      forKey: "lastQemuCrashApp")
        }
        recordLaunchOutcome(stage: stage, success: false)
    }

    static func recordCrash(stage: String) {
        pushHistory(stage)
        let f = parse(stage)
        if stage.hasPrefix("qemu_init")
            || stage.hasPrefix("pre_qemu_init") {
            UserDefaults.standard.set(f["mode"] ?? "?",
                                      forKey: "lastQemuCrashMode")
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: "lastQemuCrashAt")
            UserDefaults.standard.set(signature(stage),
                                      forKey: "lastQemuCrashSignature")
            UserDefaults.standard.set(f["minimal"] == "true",
                                      forKey: "lastQemuCrashMinimal")
            if let app = f["app"] {
                UserDefaults.standard.set(app,
                                          forKey: "lastQemuCrashApp")
            }
        }
        _ = LocalAI.recordPattern(signature(stage))
        // Only a qemu_init death is a launch outcome; a kill
        // while running (stage="running") must not poison
        // the launch forecast of a context it never tested.
        if stage.hasPrefix("qemu_init")
            || stage.hasPrefix("pre_qemu_init") {
            recordLaunchOutcome(stage: stage, success: false)
        }
    }

    /// 🧠 ИИ-предохранитель JIT (circuit breaker) по логам
    /// 2026-12-12: попытки 8/9/10 — один и тот же brk-краш
    /// при живых P_TRACED+10.7.*, лестница уже на ступени 3
    /// (RAM 256, tb 8, звук выкл), а приложение снова шло в
    /// JIT и снова вылетало. Скрипт StikDebug из процесса не
    /// виден, поэтому первый такой краш предотвратить нельзя,
    /// но повтор — можно: после JIT-краша и
    /// прогноза чистого старта <50% следующий запуск сам
    /// уходит в TCI (медленно, но без вылета) на 30 минут.
    /// Дальше — одна честная повторная попытка JIT: скрипт
    /// могли починить. Явный startWithJIT предохранитель
    /// обходит по воле пользователя.
    static func jitCircuitBreakerReason(now: Date = Date())
        -> String? {
        guard JITManager.qemuInitCrashCount >= 1,
              UserDefaults.standard.string(
                forKey: "lastQemuCrashMode") == "jit"
        else { return nil }
        // Breaker guards repeating the SAME shape. A crash
        // on the wide form must not pause the first minimal
        // retry — that shape is the proven-passing experiment.
        if !UserDefaults.standard.bool(
                forKey: "everProvenBoot"),
           !UserDefaults.standard.bool(
                forKey: "lastQemuCrashMinimal") {
            return nil
        }
        let at = UserDefaults.standard.double(
            forKey: "lastQemuCrashAt")
        let age = now.timeIntervalSince1970 - at
        guard at > 0, age >= 0, age <= 1800 else { return nil }
        let currentSignature = signature(
            mode: "jit", tunnel: "10.7.0.2",
            engine: JITManager.engineKind)
        guard UserDefaults.standard.string(
                forKey: "lastQemuCrashSignature")
                == currentSignature else { return nil }
        let info = JITManager.guestInfo
        let currentApp = "\(info?["CFBundleShortVersionString"] as? String ?? "?").\(info?["CFBundleVersion"] as? String ?? "?")"
        if let crashApp = UserDefaults.standard.string(
                forKey: "lastQemuCrashApp"),
           crashApp != currentApp {
            return nil
        }
        let fc = launchForecast(mode: "jit", tunnel: "10.7.0.2",
                                engine: JITManager.engineKind)
        let seen = LocalAI.patternCount(currentSignature)
        // LiveContainer script class: ONE qemu_init crash
        // with live P_TRACED+10.7.* already proves the
        // legacy.js path did not answer the brk (script
        // missing/dead/wrong). Repeating it to satisfy a
        // forecast threshold just crashes again on video.
        // Fuse to TCI immediately; explicit JIT start and
        // the 30-min window above still override.
        _ = seen
        let pct = Int((fc.probability * 100).rounded())
        return "ИИ-предохранитель: JIT вылетал "
            + "\(JITManager.qemuInitCrashCount) раз подряд, "
            + "прогноз чистого старта ≈\(pct)% — скрипт "
            + "StikDebug, похоже, не обрабатывает brk. "
            + "Пауза вместо авто-TCI; проверь legacy.js, "
            + "через 30 мин JIT попробуется снова"
    }

    /// Rank shares, not calibrated probabilities. An explicit
    /// unknown-cause mass prevents one hypothesis becoming
    /// a fake 100% certainty.
    static func rankShares(_ hs: [Hypothesis]) -> [Int] {
        guard !hs.isEmpty else { return [] }
        let t = 18.0
        let m = Double(hs.map(\.score).max() ?? 0)
        let w = hs.map { exp((Double($0.score) - m) / t) }
        let unknown = exp((25.0 - m) / t)
        let sum = w.reduce(0, +) + unknown
        return w.map {
            min(95, Int(($0 / sum * 100).rounded()))
        }
    }

    static func confidences(_ hs: [Hypothesis]) -> [Int] {
        rankShares(hs)
    }

    /// Counterfactuals: minimal single changes that would
    /// have avoided this crash class, ranked by cost.
    /// Turns diagnosis into the next experiment.
    static func counterfactuals(stage: String) -> [String] {
        let f = parse(stage)
        var out: [String] = []
        if f["mode"] == "jit" {
            out.append("forceTCI=true → JIT/brk-класс исключён; TCI медленнее и свой краш не исключён")
            if !(f["tunnel"] ?? "").hasPrefix(LaunchConstants.tunnelPrefix) {
                out.append("туннель 10.7.* (LocalDevVPN) вместо \(f["tunnel"] ?? "?") → гейт пропускает честно")
            }
            if f["pTraced"] == "false" {
                out.append("живой отладчик до qemu_init → страницы код-кэша подготовлены")
            }
            out.append("legacy.js вместо universal.js (или наоборот — движок двухпротокольный, важен живой скрипт)")
        }
        if f["mode"] == "tci" {
            let prevJIT = markerHistory().dropLast().contains {
                parse($0)["mode"] == "jit"
            }
            if prevJIT {
                out.append("оба движка уже вылетали: обратный режим не эксперимент, нужен stderr и новая сборка")
            } else {
                out.append("JIT-режим при живом отладчике+10.7.* → другой бинарник, TCI-близнец не участвует")
            }
        }
        if (Int(f["ramMB"] ?? "") ?? 0) >= 1024 {
            out.append("RAM ≤768 МБ → меньше давление jetsam на старте")
        }
        if let tb = tbMB(f), tb >= 64 {
            out.append("tb-size ≤32 МБ → меньше страниц готовить отладчику")
        }
        if f["sound"] == "true" {
            out.append("звук выкл → одно устройство меньше в инициализации")
        }
        if f["gpu"] == "virgl" || f["gpu"] == "venus" {
            out.append("программная графика → экспериментальный стек вне пути")
        }
        return out
    }

    // MARK: - Fault-injection simulation

    struct SimResult {
        var total: Int
        var blockedByGate: Int   // gate refuses: clean error/pause
        var safeTCI: Int         // no JIT -> interpreter: runs slow
        var okJIT: Int           // live JIT: runs fast
        var crashReachable: Int  // gate allows, model predicts crash
        var vulnerabilities: [String]
    }

    /// Enumerate launch states and run them through a model
    /// of the current gates (JITManager.isReadyNow +
    /// Engine final gate + mode selection). A combination
    /// the gate allows but the hypothesis model scores as
    /// crash is a reachable vulnerability — found here, in
    /// simulation, instead of on the user's phone.
    static func simulate() -> SimResult {
        var r = SimResult(total: 0, blockedByGate: 0, safeTCI: 0,
                          okJIT: 0, crashReachable: 0,
                          vulnerabilities: [])
        let engines = ["dual", "source", "extract", "gpu",
                       "unknown"]
        let tunnels = ["10.7.0.2", "other-utun", "none",
                       "unknown"]
        for engine in engines {
            for iosMajor in [25, 26] {
                for traced in [true, false] {
                    for tunnel in tunnels {
                        for forceTCI in [false, true] {
                            for scriptAlive in [true, false] {
                                for hasTCI in [true, false] {
                                    r.total += 1
                                    let hasJIT = ["dual", "source",
                                                  "gpu"].contains(engine)
                                    let liveJIT = hasJIT && traced
                                        && tunnel.hasPrefix(LaunchConstants.tunnelPrefix)
                                    let mode: String
                                    if engine == "extract" {
                                        mode = "tci"
                                    } else if forceTCI || !liveJIT {
                                        mode = hasTCI ? "tci" : "jit"
                                    } else {
                                        mode = "jit"
                                    }
                                    if mode == "tci" {
                                        if engine == "extract" || hasTCI {
                                            r.safeTCI += 1
                                        } else {
                                            r.blockedByGate += 1
                                        }
                                        continue
                                    }
                                    if iosMajor >= 26,
                                       engine != "extract",
                                       !traced
                                        || !tunnel.hasPrefix(LaunchConstants.tunnelPrefix) {
                                        r.blockedByGate += 1
                                        continue
                                    }
                                    if iosMajor >= 26, !scriptAlive {
                                        // Residual, invisible from
                                        // process: counted honestly,
                                        // not hidden as zero.
                                        r.crashReachable += 1
                                        continue
                                    }
                                    r.okJIT += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        r.vulnerabilities.append(
            "скрипт StikDebug умер/не тот при живых P_TRACED+10.7.*: первый краш не виден из процесса, повтор закрывает ИИ-предохранитель уходом в TCI")
        r.vulnerabilities.append(
            "TCI не гарантирует запуск: split-wx, dlopen identity, устройства, образ и jetsam остаются отдельными классами")
        return r
    }

    struct AdversarialResult {
        var monteCarlo: Int
        var monteCarloCrash: Int
        var monteCarloCrashWorst: Int
        var fuzzCases: Int
        var fuzzViolations: [String]
        var findings: [String]
    }

    /// Adversarial hunt beyond the exhaustive gate model:
    /// (1) Monte Carlo over hostile launch states — script
    /// death, tunnel swap mid-launch, debugger detach race,
    /// jetsam pressure — seeded by the crash marker, so each
    /// crash gets its own unpredictable-but-reproducible
    /// hunt; (2) marker fuzzing: mutated/truncated/garbage
    /// markers must never break diagnose invariants
    /// (scores bounded, sorted, evidence present).
    static func adversarialHunt(seedStage: String) -> AdversarialResult {
        var rngState: UInt64 = 0x9E3779B97F4A7C15
        for b in seedStage.utf8 {
            rngState = (rngState ^ UInt64(b)) &* 0x100000001B3
        }
        func next() -> UInt64 {  // xorshift64*, deterministic
            rngState ^= rngState >> 12
            rngState ^= rngState << 25
            rngState ^= rngState >> 27
            return rngState &* 0x2545F4914F6CDD1D
        }
        func coin(_ pct: Int) -> Bool { Int(next() % 100) < pct }
        let trials = 10_000
        // Scenario sensitivity, not measured risk. Script
        // state is persistent for a setup, so run alive and
        // dead scenarios separately instead of reflipping it
        // every launch. Assumptions are printed in report.
        func scenario(scriptAlive: Bool) -> Int {
            var crash = 0
            var consecutiveJITCrashes = 0
            for _ in 0..<trials {
                let liveJIT = coin(50)
                let tunnelSwap = coin(1)
                let detachRace = coin(1)
                let jetsam = coin(1)
                let forceTCI = coin(20)
                let breaker = consecutiveJITCrashes >= 1
                if forceTCI || !liveJIT || breaker {
                    if jetsam { crash += 1 }
                    if !jetsam { consecutiveJITCrashes = 0 }
                    continue
                }
                if !scriptAlive || tunnelSwap || detachRace
                    || jetsam {
                    crash += 1
                    consecutiveJITCrashes += 1
                } else {
                    consecutiveJITCrashes = 0
                }
            }
            return crash
        }
        let crash = scenario(scriptAlive: true)
        let crashWorst = scenario(scriptAlive: false)
        // Marker fuzzing.
        var violations: [String] = []
        let seeds = [seedStage,
                     "qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2 accel=tcg,thread=single,tb-size=32 cores=2 ramMB=1536 attempt=1",
                     "qemu_init engine=dual mode=tci pTraced=false tunnel=none accel=tcg,thread=multi,tb-size=32,split-wx=off cores=3 ramMB=768 attempt=6",
                     "", "garbage", "mode=", "mode=jit pTraced=maybe",
                     "qemu_init engine=dual mode=jit accel=tcg,tb-size=9999999999999999 ramMB=999999999 availMB=1"]
        var fuzz = 0
        for seed in seeds {
            for _ in 0..<200 {
                fuzz += 1
                var chars = Array(seed)
                if !chars.isEmpty {
                    for _ in 0..<Int(next() % 6) {
                        let i = Int(next() % UInt64(chars.count))
                        chars[i] = Character(UnicodeScalar(
                            UInt8(32 + next() % 95)))
                    }
                    if coin(30) {
                        chars = Array(chars.prefix(
                            Int(next() % UInt64(chars.count + 1))))
                    }
                }
                let hs = diagnose(stage: String(chars))
                let shares = rankShares(hs)
                if shares.contains(where: { $0 < 0 || $0 > 95 }) {
                    violations.append("rank share вне 0…95")
                }
                for (i, h) in hs.enumerated() {
                    if h.score < 0 || h.score > 99 {
                        violations.append("score вне 0…99: \(h.score)")
                    }
                    if h.evidence.isEmpty {
                        violations.append("гипотеза без доказательств")
                    }
                    if i > 0, hs[i - 1].score < h.score {
                        violations.append("гипотезы не отсортированы")
                    }
                }
            }
        }
        var findings: [String] = []
        findings.append("скрипт StikDebug мёртв/не тот: первый brk-краш из процесса не виден, повтор закрывает ИИ-предохранитель (уход в TCI после JIT-краша)")
        findings.append("замена LocalDevVPN чужим VPN: окно стабильности JIT 1,2 с + финальный гейт Engine, остаточная гонка внутри qemu_init")
        findings.append("jetsam: fitMemory урезает RAM/tb/звук под доступную память с резервом 192 МБ до старта, а не отказывает")
        if !violations.isEmpty {
            findings.append("ФАЗЗИНГ НАШЁЛ НАРУШЕНИЯ ИНВАРИАНТОВ: \(violations.count)")
        }
        return AdversarialResult(
            monteCarlo: trials, monteCarloCrash: crash,
            monteCarloCrashWorst: crashWorst,
            fuzzCases: fuzz,
            fuzzViolations: Array(Set(violations)).sorted(),
            findings: findings)
    }

    /// Detailed low-level report for journal/export.
    /// Deliberately NOT shown on the error screen: the user
    /// gets one minimal line, the developer gets this.
    static func report(stage: String,
                       journalTail: String = "") -> String {
        let f = parse(stage)
        let hs = diagnose(stage: stage)
        let sim = simulate()
        var lines: [String] = []
        lines.append("🩺 CrashDoctor: разбор вылета (локальная модель, без облака)")
        let risk = Stability.crashRisk()
        lines.append("Риск повторного вылета: \(risk)/100 (\(LocalAI.riskLabel(risk)))")
        lines.append(forecastLine(stage: stage))
        lines.append("Маркер: \(stage)")
        if !f.isEmpty {
            lines.append("Поля: " + f.keys.sorted()
                .map { "\($0)=\(f[$0] ?? "?")" }
                .joined(separator: " "))
        }
        lines.append("")
        let seen = LocalAI.patternCount(signature(stage))
        lines.append("История подписи: \(seen) записанных вылетов (не различает гипотезы).")
        let hist = markerHistory()
        if hist.count > 1 {
            lines.append("Последние маркеры (старые → новые):")
            for m in hist {
                let mf = parse(m)
                lines.append("· mode=\(mf["mode"] ?? "?") tunnel=\(mf["tunnel"] ?? "?") attempt=\(mf["attempt"] ?? "?") app=\(mf["app"] ?? "?")")
            }
        }
        lines.append("Гипотезы по убыванию (ранг, не вероятность):")
        let conf = rankShares(hs)
        for (i, h) in hs.enumerated() {
            lines.append("\(i + 1). [ранг \(h.score) · доля ранга \(conf[i])%] \(h.title)")
            lines.append("   Доказательства: "
                + h.evidence.joined(separator: ", "))
            if !h.evidenceAgainst.isEmpty {
                lines.append("   Против: "
                    + h.evidenceAgainst.joined(separator: ", "))
            }
            lines.append("   Механизм: \(h.mechanism)")
            if !h.action.isEmpty {
                lines.append("   Действие: \(h.action)")
            }
        }
        if hs.isEmpty {
            lines.append("— модель не нашла гипотез по этому маркеру")
        }
        lines.append("")
        lines.append("Персональный гайд:")
        for step in personalGuide(stage: stage) {
            lines.append("· \(step)")
        }
        lines.append("")
        let selfTest = syntheticSelfTest()
        lines.append("Синтетические маркеры ИИ: \(selfTest.passed)/\(selfTest.total) классов классифицированы верно\(selfTest.failures.isEmpty ? "" : " — ПРОВАЛЫ: " + selfTest.failures.joined(separator: ", "))")
        lines.append("Симуляция ошибок (fault injection): \(sim.total) комбинаций запуска")
        lines.append("· гейт чисто блокирует: \(sim.blockedByGate)")
        lines.append("· безопасный TCI без JIT: \(sim.safeTCI)")
        lines.append("· живой JIT: \(sim.okJIT)")
        lines.append("· остаточный краш-класс вне гейта (мёртвый скрипт): \(sim.crashReachable)")
        lines.append("Уязвимости путей вылета:")
        for v in sim.vulnerabilities { lines.append("· \(v)") }
        let cf = counterfactuals(stage: stage)
        if !cf.isEmpty {
            lines.append("")
            lines.append("Контрфакты (что минимально изменить):")
            for c in cf { lines.append("· \(c)") }
        }
        let adv = adversarialHunt(seedStage: stage)
        lines.append("")
        lines.append("Сценарная проверка (допущения, не измеренный риск): liveJIT=50%, forceTCI=20%, swap/detach/jetsam=1%; скрипт жив: \(adv.monteCarloCrash)/\(adv.monteCarlo), скрипт мёртв: \(adv.monteCarloCrashWorst)/\(adv.monteCarlo)")
        lines.append("Фаззинг маркера: \(adv.fuzzCases) мутаций, нарушений инвариантов: \(adv.fuzzViolations.count)")
        for v in adv.fuzzViolations { lines.append("· НАРУШЕНИЕ: \(v)") }
        for fnd in adv.findings { lines.append("· \(fnd)") }
        if !journalTail.isEmpty {
            lines.append("")
            lines.append("Хвост журнала:")
            lines.append(String(journalTail.suffix(2000)))
        }
        return lines.joined(separator: "\n")
    }

    /// Report for the last recorded crash, or a simulation-
    /// only report when there is none. Used by settings
    /// export; the crash path stores its report at recovery.
    static func lastReport() -> String {
        if let saved = UserDefaults.standard
            .string(forKey: "lastCrashDoctorReport") {
            return saved
        }
        return report(stage: "нет записанного вылета",
                      journalTail: Stability.journalText())
    }
}
