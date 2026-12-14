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
        if normalized.contains("службу ") {
            return "Служба в госте"
        }
        if normalized.contains("открой в госте")
            || normalized.contains("запусти в госте") {
            return "Программа в госте"
        }
        return nil
    }

    /// Run one guest command, capture its real output.
    /// maxLines/pollMs: file listing and chunked download
    /// need more lines and faster polling than chat logs.
    private static var commandBusy = false

    static func run(_ command: String, vm: VMController,
                    timeout: TimeInterval = 20,
                    maxLines: Int = 60,
                    pollMs: UInt64 = 400) async -> String {
        guard vm.state == .running else { return "Linux не работает." }
        // Paused guest: the command would queue in the
        // chardev and this call would burn its whole
        // timeout (up to 180 s for apk) waiting for an
        // answer that can only come after resume.
        guard vm.guestAcceptsCommands else {
            return vm.commandDoorRefusal
        }
        let timeout = timeout.isFinite
            ? min(300, max(1, timeout)) : 20
        let maxLines = min(500, max(1, maxLines))
        let pollMs = min(1000, max(50, pollMs))
        // One shell, one command at a time. MainActor alone
        // does not serialize across await points.
        while commandBusy {
            if Task.isCancelled { return "Команда отменена." }
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard vm.state == .running else {
                return "Linux не работает."
            }
            guard vm.guestAcceptsCommands else {
                return vm.commandDoorRefusal
            }
        }
        commandBusy = true
        defer { commandBusy = false }
        let tag = "LINOVA" + String(UUID().uuidString
            .replacingOccurrences(of: "-", with: "")
            .prefix(16))
        let start = vm.consoleStore.text.count
        // Line-anchored markers: the echoed command contains
        // the tag inside quotes, but never as a whole line.
        // Old substring search found END in its own echo and
        // returned empty before the guest answered.
        vm.send("printf '\\n\(tag)-BEGIN\\n'; { \(command); }; "
            + "__linova_rc=$?; printf '\\n\(tag)-END-%s\\n' "
            + "\"$__linova_rc\"")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return "Команда отменена." }
            try? await Task.sleep(nanoseconds: pollMs * 1_000_000)
            let text = vm.consoleStore.text
            let fresh = text.count > start
                ? String(text.dropFirst(start).suffix(32_000))
                : String(text.suffix(32_000))
            let lines = fresh.split(separator: "\n",
                                    omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(
                    in: .whitespacesAndNewlines) }
            guard let begin = lines.firstIndex(of: "\(tag)-BEGIN")
            else { continue }
            guard let end = lines[(begin + 1)...].firstIndex(
                where: {
                    $0.hasPrefix("\(tag)-END-")
                        && $0.dropFirst(tag.count + 5)
                            .allSatisfy(\.isNumber)
                }) else { continue }
            let body = lines[(begin + 1)..<end]
                .filter { !$0.contains(tag) }
            let out = body.suffix(maxLines)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return out.isEmpty ? "Гость ответил пусто." : out
        }
        return "Гость не ответил за \(Int(timeout)) с. "
            + "Команда могла продолжить работу в госте."
    }

    static func perform(_ raw: String,
                        normalized: String? = nil,
                        vm: VMController) async -> String {
        let text = normalized ?? raw.lowercased()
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
            guard vm.state == .running else {
                return "Linux не работает."
            }
            vm.reboot()
            return "Перезагружаю Linux. После выхода гостя перезапусти приложение."
        }
        if text.contains("выключи linux")
            || text.contains("выключи гостя") {
            guard vm.state == .running else {
                return "Linux не работает."
            }
            vm.stop()
            return "Выключаю Linux."
        }
        if text.contains("убей процесс") {
            let name = shellSafe(word(after: "убей процесс",
                                      in: text))
            guard !name.isEmpty else { return "Какой процесс?" }
            return await run(
                "for p in $(pidof \(name)); do kill $p; done; echo killed",
                vm: vm)
        }
        if text.contains("службу ") {
            let name = shellSafe(word(after: "службу", in: text))
            guard !name.isEmpty else { return "Какую службу?" }
            let verb = text.contains("останови") ? "stop"
                : text.contains("перезапусти") ? "restart" : "start"
            return await run(
                "rc-service \(name) \(verb) 2>&1 | tail -n 20",
                vm: vm, timeout: 30)
        }
        if text.contains("установи пакет") {
            let name = shellSafe(word(after: "установи пакет",
                                      in: text))
            guard !name.isEmpty else { return "Какой пакет?" }
            return await run(
                "apk add -- \(name) 2>&1 | tail -n 30",
                vm: vm, timeout: 120)
        }
        if text.contains("удали пакет") {
            let name = shellSafe(word(after: "удали пакет",
                                      in: text))
            guard !name.isEmpty else { return "Какой пакет?" }
            return await run(
                "apk del -- \(name) 2>&1 | tail -n 30",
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
            guard vm.state == .running else {
                return "Linux не работает."
            }
            let app = shellSafe(word(after: "в госте", in: text))
            guard !app.isEmpty else { return "Что открыть?" }
            // Confirmed dispatch, not a claimed window:
            // the guest checks the program and the desktop
            // session exist before anything is launched,
            // markers built by concatenation so the echoed
            // command cannot fake them.
            let output = await run(
                "if ! command -v '\(app)' >/dev/null 2>&1; then "
                + "echo LINOVA_OPEN_\"\"NOAPP; "
                + "elif ! id gasan >/dev/null 2>&1; then "
                + "echo LINOVA_OPEN_\"\"NOUSER; "
                + "elif [ ! -S /tmp/.X11-unix/X0 ]; then "
                + "echo LINOVA_OPEN_\"\"NODISPLAY; "
                + "else runuser -u gasan -- env DISPLAY=:0 "
                + "XDG_RUNTIME_DIR=/run/user/1000 '\(app)' "
                + ">/dev/null 2>&1 & echo LINOVA_OPEN_\"\"SENT; fi",
                vm: vm, timeout: 20, maxLines: 5, pollMs: 150)
            if output.contains("LINOVA_OPEN_SENT") {
                return "📤 Команда запуска отправлена гостю: "
                    + "\(app). Окно не подтверждено — смотри "
                    + "экран Linux."
            }
            if output.contains("LINOVA_OPEN_NOAPP") {
                return "В госте нет программы \(app). "
                    + "Установи пакет: «установи пакет \(app)»."
            }
            if output.contains("LINOVA_OPEN_NOUSER") {
                return "В госте нет пользователя gasan — первая "
                    + "установка ещё не завершилась."
            }
            if output.contains("LINOVA_OPEN_NODISPLAY") {
                return "Рабочий стол Linux ещё не запущен — "
                    + "запускать негде. Дождись XFCE на экране."
            }
            if output.hasPrefix("Linux не работает")
                || output.hasPrefix("Linux на паузе")
                || output.hasPrefix("Linux выключается") {
                return output
            }
            return "Не подтверждено гостем: " + output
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
        guard let range = raw.range(of: marker,
                                    options: .caseInsensitive)
        else { return "" }
        let rest = raw[range.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.split(separator: " ").first.map(String.init) ?? ""
    }

    /// One shell word only: letters, digits, - _ . +
    private static func shellSafe(_ word: String) -> String {
        let clean = String(word.filter {
            $0.isLetter || $0.isNumber || "-_.+".contains($0)
        })
        // No option injection: --force is not a package name.
        return clean.hasPrefix("-") ? "" : clean
    }
}
