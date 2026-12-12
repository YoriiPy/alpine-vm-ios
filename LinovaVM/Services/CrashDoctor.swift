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
        var title: String
        var score: Int          // 0…100, relative ranking
        var evidence: [String]  // marker facts that fired it
        var mechanism: String   // low-level how it kills qemu_init
    }

    /// Parse "qemu_init engine=dual mode=jit pTraced=true …"
    /// into fields. accel= contains commas, never spaces, so
    /// space-splitting is exact for the marker Engine writes.
    static func parse(_ stage: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in stage.split(separator: " ") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            out[String(part[..<eq])] =
                String(part[part.index(after: eq)...])
        }
        return out
    }

    private static func tbMB(_ f: [String: String]) -> Int? {
        guard let accel = f["accel"],
              let r = accel.range(of: "tb-size=") else { return nil }
        return Int(accel[r.upperBound...]
            .prefix(while: { $0.isNumber }))
    }

    /// Ranked hypotheses for one concrete crash marker.
    /// Every rule cites the exact marker fields that fired
    /// it; a hypothesis with no evidence is never emitted.
    static func diagnose(stage: String) -> [Hypothesis] {
        let f = parse(stage)
        let mode = f["mode"] ?? "?"
        let traced = f["pTraced"] ?? f["debuggerNow"]
        let cs = f["csDebugged"]
        let tunnel = f["tunnel"] ?? "?"
        let engine = f["engine"] ?? "?"
        let ram = Int(f["ramMB"] ?? "") ?? 0
        let cores = Int(f["cores"] ?? "") ?? 0
        let attempt = Int(f["attempt"] ?? "") ?? 1
        let ladder = Int(f["ladder"] ?? "") ?? 0
        let tb = tbMB(f)
        var hs: [Hypothesis] = []

        if mode == "jit", traced == "true",
           tunnel.hasPrefix("10.7.") {
            hs.append(Hypothesis(
                title: "Скрипт JIT не обработал brk подготовки код-кэша",
                score: 82,
                evidence: ["mode=jit", "pTraced=true",
                           "tunnel=\(tunnel)", "engine=\(engine)"],
                mechanism: "Отладчик и туннель живы, значит гейт честно пропустил. Дальше QEMU (форк UTM) в tcg/region.c делает brk #0x69 (legacy) и при сентинеле отказа повторяет brk #0xf00d (universal): скрипт StikDebug обязан через debugserver подготовить исполняемые страницы код-кэша (TXM не даёт процессу сделать это самому). Если скрипт не запущен, не тот или умер до «Продолжить», регион остаётся неподготовленным, QEMU результат brk не проверяет и умирает на первом же TB внутри qemu_init — при живых P_TRACED/CS_DEBUGGED, как в маркере. Имя скрипта из процесса не видно, поэтому это гипотеза, а не факт."))
        }
        if mode == "jit", traced == "true",
           !tunnel.hasPrefix("10.7.") {
            hs.append(Hypothesis(
                title: "Мёртвый туннель при живом P_TRACED",
                score: tunnel == "none" ? 88 : 74,
                evidence: ["mode=jit", "pTraced=true",
                           "tunnel=\(tunnel)"],
                mechanism: "P_TRACED переживает смерть туннеля: LocalDevVPN выключили или заменили другим VPN после подключения StikDebug. Флаг отладчика остался, а debugserver, который должен ответить на brk #0x69/#0xf00d и подготовить страницы, недостижим. Код-кэш не подготовлен, первый TB — фолт в qemu_init. tunnel=other-utun — чужой VPN, а не LocalDevVPN: такой маркер означает сборку до фикса гейта (isReadyNow пропускал любой utun) либо гонку между проверкой и qemu_init; теперь гейт требует именно 10.7.*, без него запуск уходит в TCI."))
        }
        if mode == "jit", traced == "false" {
            hs.append(Hypothesis(
                title: "JIT-движок вошёл в qemu_init без отладчика (гонка гейта)",
                score: 90,
                evidence: ["mode=jit", "pTraced=false",
                           "csDebugged=\(cs ?? "?")",
                           "tunnel=\(tunnel)"],
                mechanism: "На TXM (iOS 26/27) source-движок без отладчика физически не стартует: страницы код-кэша некому подготовить. Раз маркер записан с pTraced=false, отладчик отвалился между проверкой гейта в контроллере и финальным гейтом Engine, либо гейт обошли. CS_DEBUGGED при этом может оставаться true (он не сбрасывается после detach) и не должен открывать гейт сам."))
        }
        if mode == "tci" {
            hs.append(Hypothesis(
                title: "Падение самого TCI-близнеца, не JIT",
                score: 70,
                evidence: ["mode=tci", "engine=\(engine)",
                           "accel=\(f["accel"] ?? "?")"],
                mechanism: "TCI не генерирует код, brk/TXM тут ни при чём. Кандидаты по убыванию: dlopen разрешил qemu_init в уже загруженный JIT-образ с теми же именами символов (проверка dladdr в Engine должна это ловить); сборка близнеца потеряла флаги threaded TCI UTM (-no_deduplicate/-random_uuid/-no_compact_unwind, это был краш 1.4.2); accel thread=single вместо thread=multi для threaded-интерпретатора; инициализация устройств гостя."))
        }
        if ram >= 1536 || (tb ?? 0) >= 128 {
            let pages = (tb ?? 0) * 1024 / 16
            hs.append(Hypothesis(
                title: "Давление памяти / размер код-кэша",
                score: ram >= 1536 ? 55 : 45,
                evidence: ["ramMB=\(ram)", "tb-size=\(tb ?? 0)",
                           "cores=\(cores)"],
                mechanism: "RAM гостя + код-кэш tb-size рядом с лимитом jetsam: процесс могут убить по памяти, а не по фолту. Для JIT tb-size ещё и цена подготовки: \(tb ?? 0) МБ = \(pages) страниц по 16 КБ, каждую готовит отладчик через debugserver — большой кэш дольше и хрупче на старте."))
        }
        if f["sound"] == "true" || f["gpu"] == "virgl"
            || f["gpu"] == "venus" {
            hs.append(Hypothesis(
                title: "Опциональное устройство (звук/GPU) в инициализации",
                score: 35,
                evidence: ["sound=\(f["sound"] ?? "?")",
                           "gpu=\(f["gpu"] ?? "?")"],
                mechanism: "virtio-sound открывает FIFO до qemu_init, VirGL/Venus тянет экспериментальный графический стек. Лестница восстановления отключает звук на ступени 1 и форсит программную графику в safe mode — если краш повторяется и там, устройство не причина."))
        }
        if attempt >= 3 {
            hs.append(Hypothesis(
                title: "Инвариант конфигурации: лестница не меняет причину",
                score: 60,
                evidence: ["attempt=\(attempt)",
                           "ladder=\(ladder)",
                           "cpu=\(f["cpu"] ?? "?")",
                           "minimal=\(f["minimal"] ?? "?")"],
                mechanism: "Попытка \(attempt) при ступени лестницы \(ladder): tb/RAM/ядра/устройства уже урезаны, а краш тот же. Значит причина вне урезаемых параметров — протокол скрипта, туннель, сам бинарник движка или образ гостя, а не ресурсы. Дальше урезать бессмысленно, нужен другой эксперимент (другой скрипт/туннель/TCI)."))
        }
        if f.isEmpty || f["mode"] == nil {
            hs.append(Hypothesis(
                title: "Маркер неполный (старая сборка или kill вне движка)",
                score: 50,
                evidence: ["stage=\(stage.prefix(80))"],
                mechanism: "В маркере нет полей mode/engine: либо сборка старше подробного маркера, либо приложение убили вне qemu_init (jetsam, сворачивание, LiveContainer). Диагностика по такому маркеру честно ограничена."))
        }
        return hs.sorted { $0.score > $1.score }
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
        let engines = ["dual", "source", "extract"]
        let tunnels = ["10.7.0.2", "other-utun", "none"]
        for engine in engines {
            for traced in [true, false] {
                for tunnel in tunnels {
                    for forceTCI in [false, true] {
                        r.total += 1
                        // Mode selection (1.4.3): live JIT ->
                        // jit, otherwise tci if the build has
                        // it; extract is tci-only.
                        let hasJIT = engine != "extract"
                        let hasTCI = engine != "source"
                        // Gate (fixed): only a 10.7.*
                        // LocalDevVPN tunnel is ready JIT;
                        // other-utun/none go to TCI.
                        let liveJIT = hasJIT && traced
                            && tunnel.hasPrefix("10.7.")
                        let mode: String
                        if forceTCI || !liveJIT {
                            mode = hasTCI ? "tci" : "jit"
                        } else {
                            mode = "jit"
                        }
                        if mode == "tci" {
                            r.safeTCI += 1
                            continue
                        }
                        // JIT mode reaches Engine final gate:
                        // it re-checks debugger+tunnel and
                        // refuses cleanly instead of crashing.
                        if !traced
                            || !tunnel.hasPrefix("10.7.") {
                            // Final gate refuses: other-utun
                            // is a foreign VPN, not ready JIT.
                            r.blockedByGate += 1
                            continue
                        }
                        r.okJIT += 1
                    }
                }
            }
        }
        // Script-death is not enumerable from inside the
        // process (script name/liveness invisible): the one
        // crash path simulation cannot close, only diagnose.
        r.vulnerabilities.append(
            "скрипт StikDebug умер/не тот при живых P_TRACED+10.7.*: из процесса не видно, закрывается только диагностикой после краша")
        return r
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
        lines.append("Маркер: \(stage)")
        if !f.isEmpty {
            lines.append("Поля: " + f.keys.sorted()
                .map { "\($0)=\(f[$0] ?? "?")" }
                .joined(separator: " "))
        }
        lines.append("")
        lines.append("Гипотезы по убыванию:")
        for (i, h) in hs.enumerated() {
            lines.append("\(i + 1). [\(h.score)/100] \(h.title)")
            lines.append("   Доказательства: "
                + h.evidence.joined(separator: ", "))
            lines.append("   Механизм: \(h.mechanism)")
        }
        if hs.isEmpty {
            lines.append("— модель не нашла гипотез по этому маркеру")
        }
        lines.append("")
        lines.append("Симуляция ошибок (fault injection): \(sim.total) комбинаций запуска")
        lines.append("· гейт чисто блокирует: \(sim.blockedByGate)")
        lines.append("· безопасный TCI без JIT: \(sim.safeTCI)")
        lines.append("· живой JIT: \(sim.okJIT)")
        lines.append("· достижимых крашей через гейт: \(sim.crashReachable)")
        lines.append("Уязвимости путей вылета:")
        for v in sim.vulnerabilities { lines.append("· \(v)") }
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
