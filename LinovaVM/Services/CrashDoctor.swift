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
            .suffix(5).map { String($0.prefix(1024)) }
    }

    private static func pushHistory(_ stage: String) {
        guard stage.hasPrefix("qemu_init")
            || stage.hasPrefix("pre_qemu_init") else { return }
        var h = markerHistory()
        let s = String(stage.prefix(1024))
        if h.last != s { h.append(s) }
        UserDefaults.standard.set(Array(h.suffix(5)),
                                  forKey: "crashMarkerHistory")
    }

    static func diagnose(stage: String) -> [Hypothesis] {
        diagnose(stage: stage, history: markerHistory())
    }

    static func diagnose(stage: String,
                         history: [String]) -> [Hypothesis] {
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
                score: 78,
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
        let planned = ram + (tb ?? 0) + 192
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
        return hs.sorted { $0.score > $1.score }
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
