import SwiftUI

/// STEAL (Codecademy/Khan Academy): short lessons executed in the
/// real guest terminal, checked against real serial output —
/// not a fake quiz. Progress is stored on device.
struct Lesson: Identifiable {
    let id: String
    let title: String
    let explain: String
    let command: String
    /// Substring expected in console output after running.
    let expect: String

    static let all: [Lesson] = [
        .init(id: "pwd", title: "Где я?",
              explain: "pwd показывает текущую папку.",
              command: "pwd", expect: "/"),
        .init(id: "ls", title: "Что вокруг?",
              explain: "ls показывает файлы в папке, -l — подробно.",
              command: "ls -l", expect: "total"),
        .init(id: "whoami", title: "Кто я?",
              explain: "whoami — имя текущего пользователя.",
              command: "whoami", expect: "root"),
        .init(id: "echo", title: "Первая надпись",
              explain: "echo печатает текст. Так проверяют скрипты.",
              command: "echo privet-alpine", expect: "privet-alpine"),
        .init(id: "mkdir", title: "Своя папка",
              explain: "mkdir создаёт папку, && выполняет вторую команду после первой.",
              command: "mkdir -p ~/urok && ls ~/urok && echo papka-gotova",
              expect: "papka-gotova"),
        .init(id: "df", title: "Сколько места?",
              explain: "df -h показывает диски в человеческих единицах.",
              command: "df -h", expect: "Filesystem"),
        .init(id: "free", title: "Сколько памяти?",
              explain: "free -m — оперативная память в мегабайтах.",
              command: "free -m", expect: "Mem:"),
        .init(id: "ps", title: "Что работает?",
              explain: "ps показывает запущенные процессы.",
              command: "ps", expect: "PID"),
        .init(id: "apk", title: "Пакеты Alpine",
              explain: "apk — пакетный менеджер Alpine. apk info без аргументов перечисляет установленное.",
              command: "apk info | head -5; echo apk-ok", expect: "apk-ok"),
        .init(id: "ip", title: "Сеть",
              explain: "ip a показывает сетевые интерфейсы и адреса.",
              command: "ip a", expect: "inet"),
    ]
}

struct LessonsView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss
    @AppStorage("lessonsDone") private var doneRaw = ""
    @State private var notice = ""
    /// Fresh guest output per lesson, captured between
    /// GuestControl's markers for THIS run only. Checking
    /// the whole console history passed lessons nobody ran:
    /// the echoed command itself contains expect («echo
    /// privet-alpine»), and boot output contains «/»,
    /// «root», «Filesystem» before any lesson starts.
    @State private var freshOutput: [String: String] = [:]
    @State private var runningId: String?

    private var done: Set<String> {
        Set(doneRaw.split(separator: ",").map(String.init))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Пройдено \(done.count) из \(Lesson.all.count). Команды выполняются в настоящем Linux, проверка — по выводу терминала.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if !notice.isEmpty {
                        Text(notice).font(.footnote)
                    }
                }
                ForEach(Lesson.all) { lesson in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: done.contains(lesson.id)
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(done.contains(lesson.id) ? .green : .secondary)
                            Text(lesson.title).font(.headline)
                        }
                        Text(lesson.explain)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text(lesson.command)
                            .font(.footnote.monospaced())
                            .padding(6)
                            .liquidGlass(cornerRadius: 8)
                        HStack {
                            Button(runningId == lesson.id
                                   ? "⏳ Выполняю…" : "▶️ Выполнить") {
                                run(lesson)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.state != .running
                                      || runningId != nil)
                            Button("✅ Проверить") { check(lesson) }
                                .buttonStyle(.bordered)
                                .disabled(runningId != nil)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Уроки Linux")
            .sheetChrome()
            .macOpen()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }

    private func run(_ lesson: Lesson) {
        runningId = lesson.id
        notice = "Выполняю «\(lesson.title)» в госте…"
        Task { @MainActor in
            let output = await GuestControl.run(
                lesson.command, vm: vm, timeout: 30,
                maxLines: 60, pollMs: 150)
            runningId = nil
            // Refusal/timeout is not a checkable answer:
            // the command was not sent, or may still be
            // running — neither «отправлена» nor a pass.
            if output.hasPrefix("Linux не работает")
                || output.hasPrefix("Linux на паузе")
                || output.hasPrefix("Linux выключается")
                || output.hasPrefix("Гость не ответил")
                || output.hasPrefix("Команда отменена") {
                freshOutput[lesson.id] = nil
                notice = output
                return
            }
            freshOutput[lesson.id] = output
            notice = "Гость ответил. Нажми «Проверить»."
        }
    }

    private func check(_ lesson: Lesson) {
        guard let output = freshOutput[lesson.id] else {
            notice = "Сначала нажми «Выполнить»: проверяю только свежий ответ гостя, а не старую консоль."
            return
        }
        if output.contains(lesson.expect) {
            var set = done
            set.insert(lesson.id)
            doneRaw = set.sorted().joined(separator: ",")
            notice = "✅ «\(lesson.title)» пройден."
            vm.usage.recordAction()
        } else {
            notice = "В свежем ответе гостя нет ожидаемого вывода. Нажми «Выполнить» ещё раз."
        }
    }
}
