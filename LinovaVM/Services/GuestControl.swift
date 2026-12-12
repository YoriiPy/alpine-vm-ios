import Foundation

/// 🐧 AI control of the Linux guest + guest logs.
///
/// The assistant drives the guest over the serial console and
/// reads real output back: it wraps the command in unique
/// markers, polls the console store until the end marker (or a
/// timeout), and returns only what the guest printed between
/// them. Logs: dmesg, /var/log/messages, boot log, services,
/// processes, memory, disk, network, packages, errors.
/// Control: reboot/poweroff, kill, OpenRC services, apk
/// add/del/update/upgrade, launch apps. Dangerous actions go
/// through the chat confirmation bar (see AssistantAccess).
/// Nothing leaves the device.
@MainActor
enum GuestControl {

    // Pure text classification: nonisolated so the synchronous
    // LocalAssistant.reply can call it off the main actor.
    nonisolated static let markers = [
        "логи гостя", "лог гостя", "dmesg", "ядро лог",
        "системный лог", "лог загрузки", "службы гостя",
        "процессы гостя", "память гостя", "диск гостя",
        "сеть гостя", "пакеты гостя", "ошибки гостя",
        "перезагрузи linux", "перезагрузи гостя",
        "выключи linux", "выключи гостя", "убей процесс",
        "службу ", "установи пакет", "удали пакет",
        "обнови пакеты", "обнови систему гостя",
        "открой в госте", "запусти в госте",
        "состояние linux", "состояние гостя",
        "файлы linux", "файлы гостя",
    ]

    nonisolated static func isCommand(_ normalized: String) -> Bool {
        markers.contains { normalized.contains($0) }
    }

    nonisolated static func dangerTitle(_ normalized: String) -> String? {
        if normalized.contains("перезагрузи linux")
            || normalized.contains("перезагрузи гостя") {
            return "Перезагрузить Linux"
        }
        if normalized.contains("выключи linux")
            || normalized.contains("выключи гостя") {
            return "Выключить Linux"
        }
        if normalized.contains("убей процесс") {
            return "Убить процесс в госте"
        }
        if normalized.contains("установи пакет")
            || normalized.contains("удали пакет")
            || normalized.contains("обнови пакеты")
            || normalized.contains("обнови систему гостя") {
            return "Пакеты в госте"
        }
        if normalized.contains("службу ")
            && (normalized.contains("останови")
                || normalized.contains("перезапусти")) {
            return "Служба в госте"
        }
        return nil
    }

    /// Run one guest command, capture its real output.
    /// maxLines/pollMs: file listing and chunked download
    /// need more lines and faster polling than chat logs.
    static func run(_ command: String, vm: VMController,
                    timeout: TimeInterval = 20,
                    maxLines: Int = 60,
                    pollMs: UInt64 = 400) async -> String {
        guard vm.state == .running else { return "Linux не работает." }
        let tag = "LINOVA\(Int(Date().timeIntervalSince1970) % 100000)"
        let start = vm.consoleStore.text.count
        vm.send("echo \(tag)-BEGIN; \(command); echo \(tag)-END-$?")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: pollMs * 1_000_000)
            let text = vm.consoleStore.text
            // Console history is trimmed to a suffix, so
            // `start` can point past the end after a flood —
            // then search the whole (unique-tagged) window
            // instead of never seeing END. Cap the copied
            // window so a 180 s apk run does not recopy an
            // ever-growing tail 2.5x/s.
            let fresh = text.count > start
                ? String(text.dropFirst(start).suffix(32_000))
                : String(text.suffix(32_000))
            if let end = fresh.range(of: "\(tag)-END-") {
                let body = fresh[..<end.lowerBound]
                let lines = body.split(separator: "\n")
                    .map(String.init)
                    .filter { !$0.contains(tag) }
                let out = lines.suffix(maxLines).joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return out.isEmpty ? "Гость ответил пусто." : out
            }
        }
        return "Гость не ответил за \(Int(timeout)) с. "
            + "Спроси «консоль»."
    }

    static func perform(_ raw: String, vm: VMController) async -> String {
        let text = raw.lowercased()
            .replacingOccurrences(of: "ё", with: "е")

        // ---- Guest logs, every letter ----
        if text.contains("dmesg") || text.contains("ядро лог") {
            return await run("dmesg | tail -n 60", vm: vm)
        }
        if text.contains("системный лог") || text.contains("логи гостя")
            || text.contains("лог гостя") {
            return await run(
                "tail -n 60 /var/log/messages 2>/dev/null "
                + "|| logread 2>/dev/null | tail -n 60 "
                + "|| dmesg | tail -n 60", vm: vm)
        }
        if text.contains("лог загрузки") {
            return await run("dmesg | head -n 60", vm: vm)
        }
        if text.contains("ошибки гостя") {
            return await run(
                "dmesg | grep -iE 'error|fail|warn' | tail -n 40; "
                + "tail -n 200 /var/log/messages 2>/dev/null "
                + "| grep -iE 'error|fail' | tail -n 20", vm: vm)
        }
        if text.contains("службы гостя") {
            return await run("rc-status -a 2>/dev/null | head -n 60",
                             vm: vm)
        }
        if text.contains("процессы гостя") {
            return await run("ps aux 2>/dev/null | head -n 40 "
                             + "|| ps | head -n 40", vm: vm)
        }
        if text.contains("память гостя") {
            return await run("free -m; cat /proc/meminfo | head -n 5",
                             vm: vm)
        }
        if text.contains("диск гостя") {
            return await run("df -h", vm: vm)
        }
        if text.contains("сеть гостя") {
            return await run("ip -brief addr; ip route", vm: vm)
        }
        if text.contains("пакеты гостя") {
            return await run("apk info | wc -l; apk info | head -n 40",
                             vm: vm)
        }
        if text.contains("состояние linux")
            || text.contains("состояние гостя") {
            return await run(
                "uname -a; uptime; free -m | head -n 2; df -h / | tail -n 1",
                vm: vm)
        }

        if text.contains("файлы linux")
            || text.contains("файлы гостя") {
            let result = await GuestFiles.list("/root", vm: vm)
            if let error = result.error { return error }
            if result.entries.isEmpty {
                return "📂 /root пустая. Кнопка «Linux» на "
                    + "главном экране откроет все папки."
            }
            let lines = result.entries.prefix(40).map {
                ($0.isDirectory ? "📁 " : "📄 ") + $0.name
                    + ($0.isDirectory ? "" : " · \($0.sizeText)")
            }
            return "📂 /root:\n" + lines.joined(separator: "\n")
                + "\nКнопка «Linux» — все папки и загрузка с iPhone."
        }

        // ---- Guest control ----
        if text.contains("перезагрузи linux")
            || text.contains("перезагрузи гостя") {
            vm.send("reboot")
            return "Перезагружаю Linux."
        }
        if text.contains("выключи linux")
            || text.contains("выключи гостя") {
            vm.send("poweroff")
            return "Выключаю Linux."
        }
        if text.contains("убей процесс") {
            let name = word(after: "убей процесс", in: raw)
            guard !name.isEmpty else { return "Какой процесс?" }
            return await run("pkill -f \(shellSafe(name)); echo killed",
                             vm: vm)
        }
        if text.contains("службу ") {
            let name = word(after: "службу", in: raw)
            guard !name.isEmpty else { return "Какую службу?" }
            let verb = text.contains("останови") ? "stop"
                : text.contains("перезапусти") ? "restart" : "start"
            return await run(
                "rc-service \(shellSafe(name)) \(verb) 2>&1 | tail -n 20",
                vm: vm, timeout: 30)
        }
        if text.contains("установи пакет") {
            let name = word(after: "установи пакет", in: raw)
            guard !name.isEmpty else { return "Какой пакет?" }
            return await run(
                "apk add \(shellSafe(name)) 2>&1 | tail -n 30",
                vm: vm, timeout: 120)
        }
        if text.contains("удали пакет") {
            let name = word(after: "удали пакет", in: raw)
            guard !name.isEmpty else { return "Какой пакет?" }
            return await run(
                "apk del \(shellSafe(name)) 2>&1 | tail -n 30",
                vm: vm, timeout: 60)
        }
        if text.contains("обнови пакеты")
            || text.contains("обнови систему гостя") {
            return await run("apk update 2>&1 | tail -n 20; "
                             + "apk upgrade 2>&1 | tail -n 30",
                             vm: vm, timeout: 180)
        }
        if text.contains("открой в госте")
            || text.contains("запусти в госте") {
            let app = word(after: "в госте", in: raw)
            guard !app.isEmpty else { return "Что открыть?" }
            vm.send("DISPLAY=:0 \(shellSafe(app)) >/dev/null 2>&1 &")
            return "Открываю в госте: \(app)."
        }
        return "Не поняла команду гостю. Спроси «все команды»."
    }

    static let help = """
    Linux и логи: «состояние linux», «логи гостя», «dmesg», \
    «ошибки гостя», «службы гостя», «процессы гостя», \
    «память гостя», «диск гостя», «сеть гостя», «пакеты гостя», «файлы linux». \
    Управление: «перезагрузи linux», «выключи linux», \
    «убей процесс firefox», «запусти службу sshd», \
    «останови службу sshd», «установи пакет htop», \
    «удали пакет htop», «обнови пакеты», «открой в госте firefox».
    """

    // MARK: - Helpers

    private static func word(after marker: String, in raw: String) -> String {
        let lower = raw.lowercased()
        guard let range = lower.range(of: marker) else { return "" }
        let rest = raw[range.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.split(separator: " ").first.map(String.init) ?? ""
    }

    /// One shell word only: letters, digits, - _ . +
    private static func shellSafe(_ word: String) -> String {
        String(word.filter {
            $0.isLetter || $0.isNumber || "-_.+".contains($0)
        })
    }
}
