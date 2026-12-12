import Foundation
import UIKit

/// 📨 Ready-to-send error report for Shopi, prepared by
/// the local AI (CrashDoctor) itself: what happened, the
/// ranked causes with evidence, how to eliminate the
/// error completely, and what each side does next.
/// Nothing is ever sent automatically — the user shares
/// or copies it manually. No passwords/tokens inside.
enum ShopiErrorReport {
    private static let key = "shopiErrorReport"
    private static let dateKey = "shopiErrorReportDate"

    /// Build, store and return the report. Called by the
    /// share/copy buttons; safe to call any time.
    @discardableResult
    static func prepare() -> String {
        let text = build()
        UserDefaults.standard.set(text, forKey: key)
        UserDefaults.standard.set(Date(), forKey: dateKey)
        return text
    }

    static func message() -> String { prepare() }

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
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let stage = lastStage()
        var lines: [String] = []
        lines.append("Шопи, привет. Это отчёт локального ИИ LinovaVM об ошибке — сам разобрал, ниже причина, как устранить полностью и что делать.")
        lines.append("")
        lines.append("LinovaVM \(version) (\(build)) · \(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion)")
        lines.append("Дата: \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("")

        guard let stage, !stage.isEmpty,
              stage != "нет записанного вылета" else {
            lines.append("Записанного вылета нет. Если ошибка была, пришли скрин экрана ошибки и опиши шаги — маркер появится после следующего вылета.")
            lines.append("")
            lines.append(CrashDoctor.lastReport())
            return lines.joined(separator: "\n")
        }

        let hs = CrashDoctor.diagnose(stage: stage)
        let conf = CrashDoctor.confidences(hs)
        lines.append("Ошибка: вылет в qemu_init.")
        lines.append("Маркер: \(stage)")
        lines.append("")
        lines.append("Главная причина по ИИ:")
        if let top = hs.first {
            lines.append("\(top.title) — уверенность \(conf.first ?? 0)%.")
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
        lines.append("Как устранить полностью:")
        lines.append(contentsOf: eliminationPlan(
            stage: stage, top: hs.first?.title ?? ""))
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
        lines.append("")
        lines.append("Паролей и токенов в отчёте нет. Отправлен вручную Гасаном.")
        return lines.joined(separator: "\n")
    }

    /// Concrete elimination steps for the user, by the
    /// top hypothesis class. Short: the detailed why is
    /// in the mechanism above.
    private static func eliminationPlan(
        stage: String, top: String) -> [String] {
        let f = CrashDoctor.parse(stage)
        var steps: [String] = []
        steps.append("Сразу: включи «Всегда без JIT (TCI)» в настройках «Стабильность» — Linux запустится медленно, но без вылета и без VPN.")
        if f["mode"] == "jit" {
            steps.append("Для быстрого JIT: другой VPN выключи, LocalDevVPN включи (туннель 10.7.*).")
            steps.append("В LiveContainer: настройки LinovaVM → Launch with JIT, скрипт legacy.js, Use LiveContainer Bundle ID. Запуск — из LiveContainer, не вручную в StikDebug.")
            steps.append("В StikDebug: Silent Audio и Always Run Scripts включены, приложение не закрывать до загрузки Linux.")
            steps.append("На паузе после загрузки нажми «JIT включён — продолжить» только когда LocalDevVPN уже включён.")
        }
        if top.contains("TCI") {
            steps.append("Падение TCI чинится только новой сборкой: проверь обновление LinovaVM, до него запускай с JIT по шагам выше.")
        }
        if top.contains("памяти") || top.contains("код-кэша") {
            steps.append("Выбери профиль полегче (меньше RAM/ядер) до новой сборки.")
        }
        if top.contains("устройство") {
            steps.append("Выключи звук и экспериментальную графику в настройках до новой сборки.")
        }
        steps.append("Пришли этот отчёт Шопи — дальше он чинит код и выпускает сборку.")
        return steps.enumerated().map { "\($0.offset + 1). \($0.element)" }
    }
}
