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
                            Button("▶️ Выполнить") {
                                vm.send(lesson.command)
                                notice = "Команда отправлена. Подожди секунду и нажми «Проверить»."
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.state != .running)
                            Button("✅ Проверить") { check(lesson) }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Уроки Linux")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }

    private func check(_ lesson: Lesson) {
        if vm.consoleStore.text.contains(lesson.expect) {
            var set = done
            set.insert(lesson.id)
            doneRaw = set.sorted().joined(separator: ",")
            notice = "✅ «\(lesson.title)» пройден."
            vm.usage.recordAction()
        } else {
            notice = "Пока не вижу ожидаемый вывод. Linux запущен? Нажми «Выполнить» ещё раз."
        }
    }
}
