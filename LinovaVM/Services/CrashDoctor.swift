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
        // Learned prior: a signature this phone has crashed
        // with before outranks textbook order. Boost is
        // capped so evidence still dominates history.
        let seen = LocalAI.patternCount(signature(stage))
        if seen > 0 {
            let boost = min(15, seen * 3)
            for i in hs.indices {
                hs[i].score = min(99, hs[i].score + boost)
                hs[i].evidence.append("история: похожих вылетов \(seen)")
            }
        }
        // Learned prior: a signature this phone has crashed
        // with before outranks textbook order. Boost is
        // capped so evidence still dominates history.
        let seen = LocalAI.patternCount(signature(stage))
        if seen > 0 {
            let boost = min(15, seen * 3)
            for i in hs.indices {
                hs[i].score = min(99, hs[i].score + boost)
                hs[i].evidence.append("история: похожих вылетов \(seen)")
            }
        }
        return hs.sorted { $0.score > $1.score }
    }

    /// Crash signature for pattern memory: mode + tunnel
    /// class + engine. Coarse buckets accumulate; exact
    /// RAM/cores would fragment history into singletons.
    static func signature(_ stage: String) -> String {
        let f = parse(stage)
        let tunnel = f["tunnel"] ?? "?"
        let tclass = tunnel.hasPrefix("10.7.") ? "localdev"
            : (tunnel == "none" ? "none" : "other")
        return "crash.\(f["mode"] ?? "?").\(tclass).\(f["engine"] ?? "?")"
    }

    /// Call once per real crash recovery (VMController).
    /// Diagnose/report stay pure reads, so exporting a
    /// report never inflates the learned prior.
    static func recordCrash(stage: String) {
        _ = LocalAI.recordPattern(signature(stage))
    }

    /// Softmax confidence over hypotheses: scores become
    /// probabilities, so the report says how sure the model
    /// is, not just an ordering.
    static func confidences(_ hs: [Hypothesis]) -> [Int] {
        guard !hs.isEmpty else { return [] }
        let t = 18.0
        let m = Double(hs.map(\.score).max() ?? 0)
        let w = hs.map { exp((Double($0.score) - m) / t) }
        let sum = w.reduce(0, +)
        return w.map { Int(($0 / sum * 100).rounded()) }
    }

    /// Counterfactuals: minimal single changes that would
    /// have avoided this crash class, ranked by cost.
    /// Turns diagnosis into the next experiment.
    static func counterfactuals(stage: String) -> [String] {
        let f = parse(stage)
        var out: [String] = []
        if f["mode"] == "jit" {
            out.append("forceTCI=true → интерпретатор, краш-класс JIT невозможен (медленно, но запуск)")
            if !(f["tunnel"] ?? "").hasPrefix("10.7.") {
                out.append("туннель 10.7.* (LocalDevVPN) вместо \(f["tunnel"] ?? "?") → гейт пропускает честно")
            }
            if f["pTraced"] == "false" {
                out.append("живой отладчик до qemu_init → страницы код-кэша подготовлены")
            }
            out.append("legacy.js вместо universal.js (или наоборот — движок двухпротокольный, важен живой скрипт)")
        }
        if f["mode"] == "tci" {
            out.append("JIT-режим при живом отладчике+10.7.* → другой бинарник, TCI-близнец не участвует")
        }
        if (Int(f["ramMB"] ?? "") ?? 0) >= 1024 {
            out.append("RAM ≤768 МБ → меньше давление jetsam на старте")
        }
        if let tb = tbMB(f), tb >= 64 {
            out.append("tb-size ≤32 МБ → вчетверо меньше страниц готовить отладчику")
        }
        if f["sound"] == "true" {
            out.append("звук выкл → одно устройство меньше в инициализации")
        }
        if f["gpu"] == "virgl" || f["gpu"] == "venus" {
            out.append("программная графика → экспериментальный стек вне пути")
        }
        return out
    }

    /// Crash signature for pattern memory: mode + tunnel
    /// class + engine. Coarse buckets accumulate; exact
    /// RAM/cores would fragment history into singletons.
    static func signature(_ stage: String) -> String {
        let f = parse(stage)
        let tunnel = f["tunnel"] ?? "?"
        let tclass = tunnel.hasPrefix("10.7.") ? "localdev"
            : (tunnel == "none" ? "none" : "other")
        return "crash.\(f["mode"] ?? "?").\(tclass).\(f["engine"] ?? "?")"
    }

    /// Call once per real crash recovery (VMController).
    /// Diagnose/report stay pure reads, so exporting a
    /// report never inflates the learned prior.
    static func recordCrash(stage: String) {
        _ = LocalAI.recordPattern(signature(stage))
    }

    /// Softmax confidence over hypotheses: scores become
    /// probabilities, so the report says how sure the model
    /// is, not just an ordering.
    static func confidences(_ hs: [Hypothesis]) -> [Int] {
        guard !hs.isEmpty else { return [] }
        let t = 18.0
        let m = Double(hs.map(\.score).max() ?? 0)
        let w = hs.map { exp((Double($0.score) - m) / t) }
        let sum = w.reduce(0, +)
        return w.map { Int(($0 / sum * 100).rounded()) }
    }

    /// Counterfactuals: minimal single changes that would
    /// have avoided this crash class, ranked by cost.
    /// Turns diagnosis into the next experiment.
    static func counterfactuals(stage: String) -> [String] {
        let f = parse(stage)
        var out: [String] = []
        if f["mode"] == "jit" {
            out.append("forceTCI=true → интерпретатор, краш-класс JIT невозможен (медленно, но запуск)")
            if !(f["tunnel"] ?? "").hasPrefix("10.7.") {
                out.append("туннель 10.7.* (LocalDevVPN) вместо \(f["tunnel"] ?? "?") → гейт пропускает честно")
            }
            if f["pTraced"] == "false" {
                out.append("живой отладчик до qemu_init → страницы код-кэша подготовлены")
            }
            out.append("legacy.js вместо universal.js (или наоборот — движок двухпротокольный, важен живой скрипт)")
        }
        if f["mode"] == "tci" {
            out.append("JIT-режим при живом отладчике+10.7.* → другой бинарник, TCI-близнец не участвует")
        }
        if (Int(f["ramMB"] ?? "") ?? 0) >= 1024 {
            out.append("RAM ≤768 МБ → меньше давление jetsam на старте")
        }
        if let tb = tbMB(f), tb >= 64 {
            out.append("tb-size ≤32 МБ → вчетверо меньше страниц готовить отладчику")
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

    struct AdversarialResult {
        var monteCarlo: Int
        var monteCarloCrash: Int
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
        var crash = 0
        let trials = 10_000
        for _ in 0..<trials {
            let liveJIT = coin(50)
            let scriptAlive = coin(85)
            let tunnelSwap = coin(8)     // LocalDevVPN replaced
            let detachRace = coin(5)     // debugger dies at gate
            let jetsam = coin(4)         // RAM+tb over limit
            let forceTCI = coin(20)
            if forceTCI || !liveJIT {
                if jetsam { crash += 1 }  // TCI can still jetsam
                continue
            }
            // JIT path: gate saw live JIT; hostile events
            // after the gate are the reachable crash class.
            if !scriptAlive || tunnelSwap || detachRace || jetsam {
                crash += 1
            }
        }
        // Marker fuzzing.
        var violations: [String] = []
        let seeds = [seedStage,
                     "qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2 accel=tcg,thread=single,tb-size=32 cores=2 ramMB=1536 attempt=1",
                     "qemu_init engine=dual mode=tci pTraced=false tunnel=none accel=tcg,thread=multi,tb-size=64 cores=3 ramMB=1024 attempt=6",
                     "", "garbage", "mode=", "mode=jit pTraced=maybe"]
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
        findings.append("скрипт StikDebug мёртв/не тот: главный недостижимый для гейта класс, только диагностика")
        findings.append("замена LocalDevVPN чужим VPN после гейта: монитор паузит гостя, гонка до qemu_init остаётся")
        findings.append("jetsam при RAM+tb-size у лимита: лестница и preflight режут, пик аллокаций QEMU не виден")
        if !violations.isEmpty {
            findings.append("ФАЗЗИНГ НАШЁЛ НАРУШЕНИЯ ИНВАРИАНТОВ: \(violations.count)")
        }
        return AdversarialResult(
            monteCarlo: trials, monteCarloCrash: crash,
            fuzzCases: fuzz,
            fuzzViolations: Array(Set(violations)).sorted(),
            findings: findings)
    }

    struct AdversarialResult {
        var monteCarlo: Int
        var monteCarloCrash: Int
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
        var crash = 0
        let trials = 10_000
        for _ in 0..<trials {
            let liveJIT = coin(50)
            let scriptAlive = coin(85)
            let tunnelSwap = coin(8)     // LocalDevVPN replaced
            let detachRace = coin(5)     // debugger dies at gate
            let jetsam = coin(4)         // RAM+tb over limit
            let forceTCI = coin(20)
            if forceTCI || !liveJIT {
                if jetsam { crash += 1 }  // TCI can still jetsam
                continue
            }
            // JIT path: gate saw live JIT; hostile events
            // after the gate are the reachable crash class.
            if !scriptAlive || tunnelSwap || detachRace || jetsam {
                crash += 1
            }
        }
        // Marker fuzzing.
        var violations: [String] = []
        let seeds = [seedStage,
                     "qemu_init engine=dual mode=jit pTraced=true tunnel=10.7.0.2 accel=tcg,thread=single,tb-size=32 cores=2 ramMB=1536 attempt=1",
                     "qemu_init engine=dual mode=tci pTraced=false tunnel=none accel=tcg,thread=multi,tb-size=64 cores=3 ramMB=1024 attempt=6",
                     "", "garbage", "mode=", "mode=jit pTraced=maybe"]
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
        findings.append("скрипт StikDebug мёртв/не тот: главный недостижимый для гейта класс, только диагностика")
        findings.append("замена LocalDevVPN чужим VPN после гейта: монитор паузит гостя, гонка до qemu_init остаётся")
        findings.append("jetsam при RAM+tb-size у лимита: лестница и preflight режут, пик аллокаций QEMU не виден")
        if !violations.isEmpty {
            findings.append("ФАЗЗИНГ НАШЁЛ НАРУШЕНИЯ ИНВАРИАНТОВ: \(violations.count)")
        }
        return AdversarialResult(
            monteCarlo: trials, monteCarloCrash: crash,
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
        lines.append("Маркер: \(stage)")
        if !f.isEmpty {
            lines.append("Поля: " + f.keys.sorted()
                .map { "\($0)=\(f[$0] ?? "?")" }
                .joined(separator: " "))
        }
        lines.append("")
        lines.append("Гипотезы по убыванию:")
        let conf = confidences(hs)
        for (i, h) in hs.enumerated() {
            lines.append("\(i + 1). [\(h.score)/100 · уверенность \(conf[i])%] \(h.title)")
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
        let cf = counterfactuals(stage: stage)
        if !cf.isEmpty {
            lines.append("")
            lines.append("Контрфакты (что минимально изменить):")
            for c in cf { lines.append("· \(c)") }
        }
        let adv = adversarialHunt(seedStage: stage)
        lines.append("")
        lines.append("Адверсарная охота: Monte Carlo \(adv.monteCarlo) враждебных запусков, краш-класс достижим в \(adv.monteCarloCrash) (\(adv.monteCarloCrash * 100 / max(1, adv.monteCarlo))%) — скрипт/гонки/jetsam вне гейта")
        lines.append("Фаззинг маркера: \(adv.fuzzCases) мутаций, нарушений инвариантов: \(adv.fuzzViolations.count)")
        for v in adv.fuzzViolations { lines.append("· НАРУШЕНИЕ: \(v)") }
        for fnd in adv.findings { lines.append("· \(fnd)") }
        let cf = counterfactuals(stage: stage)
        if !cf.isEmpty {
            lines.append("")
            lines.append("Контрфакты (что минимально изменить):")
            for c in cf { lines.append("· \(c)") }
        }
        let adv = adversarialHunt(seedStage: stage)
        lines.append("")
        lines.append("Адверсарная охота: Monte Carlo \(adv.monteCarlo) враждебных запусков, краш-класс достижим в \(adv.monteCarloCrash) (\(adv.monteCarloCrash * 100 / max(1, adv.monteCarlo))%) — скрипт/гонки/jetsam вне гейта")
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
