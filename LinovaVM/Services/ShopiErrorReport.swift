import Foundation
import UIKit

/// 📨 Ready-to-send error report for Shopi, prepared by
/// the local AI (CrashDoctor) itself: what happened, the
/// ranked causes with evidence, how to eliminate the
/// error completely, and what each side does next.
/// Auto-send is opt-in to a user-entered endpoint
/// (ShopiAutoReport below); share/copy always work.
/// No passwords/tokens inside, none embedded either.
enum ShopiErrorReport {
    private static let key = "shopiErrorReport"
    private static let dateKey = "shopiErrorReportDate"

    /// Build, store and return the report. Called by the
    /// share/copy buttons; safe to call any time.
    @discardableResult
    static func prepare() -> String {
        let text = build()
        if let stage = lastStage(), !stage.isEmpty,
           stage != "нет записанного вылета" {
            ShopiAutoReport.enqueue(stage: stage,
                                   text: shortMessage())
        }
        UserDefaults.standard.set(text, forKey: key)
        UserDefaults.standard.set(Date(), forKey: dateKey)
        return text
    }

    static func message() -> String { prepare() }

    /// Short variant: action + cause + marker +
    /// engine image + stderr tail. Auto-send uses it
    /// so the 24 KB cap never cuts the evidence.
    static func shortMessage() -> String {
        let stage = lastStage() ?? "нет записанного вылета"
        let hs = CrashDoctor.diagnose(stage: stage)
        var lines = ["Действие: \(hs.first?.action ?? "пришли полный отчёт")",
                     "Причина: \(hs.first?.title ?? "неизвестна")",
                     "Маркер: \(stage)"]
        if let img = engineImageLine() {
            lines.append("Образ движка (dladdr): \(img)")
        }
        let errPath = NSHomeDirectory()
            + "/Documents/qemu-stderr.log"
        if let err = try? String(contentsOfFile: errPath,
                                 encoding: .utf8),
           !err.isEmpty {
            lines.append("stderr QEMU: \(String(err.suffix(800)))")
        }
        return redact(lines.joined(separator: "\n"))
    }

    /// Last "engine image …" journal line (dladdr),
    /// extracted explicitly so it cannot fall out of
    /// a character-count journal tail.
    private static func engineImageLine() -> String? {
        Stability.journalText()
            .split(separator: "\n")
            .last { $0.contains("engine image") }
            .map { String($0.suffix(300)) }
    }

    static func copyToPasteboard() {
        UIPasteboard.general.string = prepare()
    }

    /// Stage marker recovered from the stored CrashDoctor
    /// report ("Маркер: …" line); the live marker key is
    /// removed at recovery, the report keeps it.
    private static func lastStage() -> String? {
        guard let saved = UserDefaults.standard
            .string(forKey: "lastCrashDoctorReport") else {
            return nil
        }
        for line in saved.split(separator: "\n") {
            if line.hasPrefix("Маркер: ") {
                return String(line.dropFirst("Маркер: ".count))
            }
        }
        return nil
    }

    private static func build() -> String {
        let info = JITManager.guestInfo
        let version = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let stage = lastStage()
        var lines: [String] = []
        if let stage, stage != "нет записанного вылета",
           let top = CrashDoctor.diagnose(stage: stage).first,
           !top.action.isEmpty {
            lines.append("Действие: \(top.action)")
            lines.append("")
        }
        lines.append("Шопи, привет. Это отчёт локального ИИ LinovaVM об ошибке — сам разобрал, ниже причина, как устранить полностью и что делать.")
        lines.append("")
        lines.append("Текущая LinovaVM \(version) (\(build)) · \(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion)")
        lines.append("Отчёт собран: \(ISO8601DateFormatter().string(from: Date()))")
        // Display link: "stuck at 42%, waiting for first
        // frame" is a VNC problem, not a crash — the
        // marker alone cannot show it, so the last
        // handshake step travels with the report.
        if let vncPhase = UserDefaults.standard.string(
               forKey: "lastVNCPhase"), !vncPhase.isEmpty {
            lines.append(
                "Экран (VNC), последний шаг: \(vncPhase)")
        }
        if let stage, let app = CrashDoctor.parse(stage)["app"] {
            lines.append("Маркер вылета от версии: \(app)")
        }
        lines.append("")

        guard let stage, !stage.isEmpty,
              stage != "нет записанного вылета" else {
            lines.append("Записанного вылета нет. Если ошибка была, пришли скрин экрана ошибки и опиши шаги — маркер появится после следующего вылета.")
            lines.append("")
            lines.append(CrashDoctor.lastReport())
            return lines.joined(separator: "\n")
        }

        let hs = CrashDoctor.diagnose(stage: stage)
        let conf = CrashDoctor.rankShares(hs)
        lines.append(stage.hasPrefix("qemu_init") ? "Ошибка: вылет в qemu_init." : "Ошибка: приложение завершилось.")
        lines.append("Маркер: \(stage)")
        lines.append("")
        if let img = engineImageLine() {
            lines.append("Образ движка (dladdr): \(img)")
            lines.append("")
        }
        lines.append("Главная причина по ИИ:")
        if let top = hs.first {
            lines.append("\(top.title) — доля ранга \(conf.first ?? 0)% (не вероятность).")
            lines.append("Доказательства: "
                + top.evidence.joined(separator: ", "))
            lines.append("Механизм: \(top.mechanism)")
        } else {
            lines.append("Модель гипотез не нашла — нужен разбор по журналу ниже.")
        }
        if hs.count > 1 {
            lines.append("")
            lines.append("Остальные гипотезы:")
            for (i, h) in hs.dropFirst().enumerated() {
                lines.append("\(i + 2). [\(conf[i + 1])%] \(h.title)")
            }
        }

        lines.append("")
        lines.append("Как устранить этот класс ошибки:")
        lines.append(contentsOf: eliminationPlan(
            stage: stage, topKind: hs.first?.kind ?? "other"))
        let cf = CrashDoctor.counterfactuals(stage: stage)
        if !cf.isEmpty {
            lines.append("")
            lines.append("Минимальные изменения, убравшие бы этот класс вылета:")
            for c in cf { lines.append("· \(c)") }
        }

        lines.append("")
        lines.append("Что делать тебе, Шопи:")
        lines.append("1. Сверь маркер выше с гейтами JITManager.isReadyNow/hasLiveTunnel и финальным гейтом Engine перед qemu_init.")
        lines.append("2. Прогони симуляцию CrashDoctor/doctor.py: достижимых крашей через гейт должно быть 0, кроме умершего скрипта StikDebug (из процесса не виден).")
        lines.append("3. Почини причину, а не симптом; не кардинально, обновление поверх сохраняет данные.")
        lines.append("4. Собери, проверь штамп dual в IPA, опубликуй и дай Гасану ссылку и точный порядок запуска.")
        lines.append("5. Критерий закрытия: Гасан запускает с JIT и без JIT, оба раза без вылета, первый кадр VNC есть.")

        lines.append("")
        lines.append("Полный разбор ИИ:")
        lines.append(CrashDoctor.lastReport())
        let journal = Stability.journalText()
        if !journal.isEmpty {
            lines.append("")
            lines.append("Хвост журнала аварий:")
            lines.append(String(journal.suffix(1500)))
        }
        // QEMU stderr tail: error_fatal names the exact
        // device/property/socket that killed qemu_init.
        let errPath = NSHomeDirectory()
            + "/Documents/qemu-stderr.log"
        if let err = try? String(contentsOfFile: errPath,
                                 encoding: .utf8),
           !err.isEmpty {
            lines.append("")
            lines.append("stderr QEMU (хвост):")
            lines.append(String(err.suffix(1500)))
        }
        lines.append("")
        lines.append("Журнал отсканирован на явные токены/пароли; пользовательский контекст в нём всё равно может быть.")
        return redact(lines.joined(separator: "\n"))
    }

    private static func redact(_ text: String) -> String {
        var out = text
        let patterns = [
            "ghp_[A-Za-z0-9]{20,}",
            "sk-[A-Za-z0-9]{20,}",
            "(?i)(password|passwd|token|api[_-]?key)\\s*[:=]\\s*\\S+",
        ]
        for pattern in patterns {
            out = out.replacingOccurrences(
                of: pattern, with: "[скрыто]",
                options: .regularExpression)
        }
        return out
    }

    /// Concrete elimination steps for the user, by the
    /// top hypothesis class. Short: the detailed why is
    /// in the mechanism above.
    private static func eliminationPlan(
        stage: String, topKind: String) -> [String] {
        let f = CrashDoctor.parse(stage)
        var steps: [String] = []
        if topKind == "stderrVNCExclusivity" {
            steps.append("Сразу: обнови LinovaVM до 1.5.54 или новее. Движок уже запустился, процесс убивает Swift в рукопожатии VNC. «Всегда без JIT» падает так же.")
        } else if f["mode"] == "tci" {
            steps.append("Сразу: проверь обновление LinovaVM; звук выключи, профиль полегче — TCI-краш чинится сборкой и лестницей.")
        } else {
            steps.append("Сразу: включи «Всегда без JIT (TCI)» в настройках «Стабильность» — Linux запустится медленно, но без вылета и без VPN. ИИ-предохранитель после JIT-краша сам уходит в TCI.")
        }
        if f["mode"] == "jit" {
            steps.append("Для быстрого JIT: другой VPN выключи, LocalDevVPN включи (туннель 10.7.*).")
            steps.append("В LiveContainer: настройки LinovaVM → Launch with JIT, скрипт legacy.js, Use LiveContainer Bundle ID. Запуск — из LiveContainer, не вручную в StikDebug.")
            steps.append("В StikDebug: Silent Audio и Always Run Scripts включены, приложение не закрывать до загрузки Linux.")
            steps.append("На паузе после загрузки нажми «JIT включён — продолжить» только когда LocalDevVPN уже включён.")
        }
        if topKind == "bothEngines" {
            steps.append("Оба движка вылетали: не переключай режим туда-сюда, пришли отчёт со stderr и проверь обновление.")
        }
        if topKind == "tunnelFresh" {
            steps.append("Подожди 10 секунд после включения LocalDevVPN и запусти снова, VPN не трогай.")
        }
        if topKind == "tci" {
            steps.append("Падение TCI чинится только новой сборкой: проверь обновление LinovaVM, до него запускай с JIT по шагам выше.")
        }
        if topKind == "memory" {
            steps.append("Выбери профиль полегче (меньше RAM/ядер) до новой сборки.")
        }
        if topKind == "sound" || topKind == "gpu" {
            steps.append("Выключи звук и экспериментальную графику в настройках до новой сборки.")
        }
        steps.append("Пришли этот отчёт Шопи — дальше он чинит код и выпускает сборку.")
        return steps.enumerated().map { "\($0.offset + 1). \($0.element)" }
    }
}

/// 📨 Automatic delivery of the error report, opt-in.
///
/// Honest limits: there is no token in the app and there
/// never will be — anything embedded in an IPA can be
/// extracted, and GitHub does not accept anonymous issues.
/// So auto-send goes to an endpoint the user enters
/// himself (an ntfy topic URL or any https webhook that
/// accepts a plain-text POST). No endpoint entered = no
/// sending, ever. The endpoint is a capability: whoever
/// knows an ntfy topic can read/spam it, so it should be
/// long and random, or a private server. Reports queue
/// on disk, dedup by crash stage, retry on next launch.
enum ShopiAutoReport {
    static let enabledKey = "shopiAutoReportEnabled"
    static let endpointKey = "shopiAutoReportEndpoint"
    private static let queueKey = "shopiAutoReportQueue"
    private static let sentKey = "shopiAutoReportSentStages"
    private static let statusKey = "shopiAutoReportStatus"

    private struct Item: Codable {
        var stage: String
        var text: String
    }

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    static var endpoint: URL? {
        let raw = (UserDefaults.standard
            .string(forKey: endpointKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw),
              url.scheme == "https", url.host != nil else {
            return nil
        }
        return url
    }

    static var status: String {
        UserDefaults.standard.string(forKey: statusKey)
            ?? "Авто-отправка не настроена."
    }

    private static let lock = NSLock()

    private static func loadQueue() -> [Item] {
        guard let data = UserDefaults.standard
            .data(forKey: queueKey) else { return [] }
        guard let items = try? JSONDecoder()
                .decode([Item].self, from: data) else {
            // Quarantine corrupt data instead of overwriting
            // unsent reports with an empty queue.
            UserDefaults.standard.set(
                data, forKey: queueKey + ".corrupt")
            return []
        }
        return items
    }

    private static func dedupKey(_ stage: String) -> String {
        stage.split(separator: " ")
            .filter { !$0.hasPrefix("attempt=") }
            .joined(separator: " ")
    }

    private static func saveQueue(_ items: [Item]) {
        // Cap: newest 5 reports, each already bounded.
        let capped = Array(items.suffix(5))
        if let data = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(data, forKey: queueKey)
        }
    }

    private static func setStatus(_ text: String) {
        UserDefaults.standard.set(text, forKey: statusKey)
    }

    /// Queue a crash report and try to send now.
    /// No-op unless the user opted in AND entered an
    /// endpoint. Same crash stage never sends twice.
    static func enqueue(stage: String, text: String) {
        guard isEnabled, endpoint != nil else { return }
        let key = dedupKey(stage)
        lock.lock()
        let sent = UserDefaults.standard
            .stringArray(forKey: sentKey) ?? []
        if sent.contains(key) {
            lock.unlock()
            return
        }
        var queue = loadQueue()
        if queue.contains(where: { dedupKey($0.stage) == key }) {
            lock.unlock()
            flush()
            return
        }
        queue.append(Item(stage: stage,
                          text: String(text.prefix(24000))))
        saveQueue(queue)
        lock.unlock()
        flush()
    }

    /// Send everything queued. Called on launch and
    /// after a crash report is prepared.
    /// One POST at a time: flush() is called from launch,
    /// enqueue and (formerly) every config change; without
    /// this guard a slow endpoint spawned parallel duplicate
    /// POSTs of the same 24 KB report.
    private static var flushInFlight = false

    static func flush() {
        guard isEnabled, let url = endpoint else { return }
        lock.lock()
        guard !flushInFlight else {
            lock.unlock()
            return
        }
        let queue = loadQueue()
        guard let item = queue.first else {
            lock.unlock()
            return
        }
        flushInFlight = true
        lock.unlock()
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("text/plain; charset=utf-8",
                     forHTTPHeaderField: "Content-Type")
        // ntfy reads these; generic webhooks ignore them.
        req.setValue("LinovaVM error report",
                     forHTTPHeaderField: "Title")
        req.setValue("high", forHTTPHeaderField: "Priority")
        req.httpBody = Data(item.text.utf8)
        URLSession.shared.dataTask(with: req) { _, resp, err in
            let code = (resp as? HTTPURLResponse)?
                .statusCode ?? 0
            DispatchQueue.main.async {
                lock.lock()
                flushInFlight = false
                if err == nil, (200..<300).contains(code) {
                    var sent = UserDefaults.standard
                        .stringArray(forKey: sentKey) ?? []
                    sent.append(dedupKey(item.stage))
                    UserDefaults.standard.set(
                        Array(sent.suffix(50)), forKey: sentKey)
                    saveQueue(loadQueue().filter {
                        $0.stage != item.stage
                    })
                    lock.unlock()
                    setStatus("Отчёт отправлен автоматически.")
                    flush()
                } else {
                    lock.unlock()
                    // Stays queued; retried next launch.
                    setStatus("Отчёт в очереди, отправка не прошла. Повтор при следующем запуске.")
                }
            }
        }.resume()
    }

    /// One-tap check that the entered endpoint works.
    static func sendTest() {
        guard isEnabled, endpoint != nil else {
            setStatus("Включи авто-отправку и вставь адрес.")
            return
        }
        enqueue(stage: "test-\(Int(Date().timeIntervalSince1970))",
                text: "LinovaVM: проверка авто-отправки отчёта Шопи. Если видишь это — канал работает.")
    }
}
