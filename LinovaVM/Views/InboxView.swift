import SwiftUI
import UniformTypeIdentifiers

/// Saved Messages-style inbox: import from Files, send into the
/// guest in one tap, share back out to iOS.
struct InboxView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss
    @StateObject private var inbox = InboxStore()
    @State private var showImporter = false
    @State private var showHistory = false
    @State private var showGuestFiles = false
    @State private var notice = ""
    @State private var sending = false

    var body: some View {
        NavigationStack {
            List {
                if inbox.items.isEmpty {
                    Text("Пусто. Импортируй файл из «Файлов» или положи его в папку Inbox приложения — он появится здесь.")
                        .foregroundStyle(.secondary)
                }
                ForEach(inbox.items) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.name)
                            Text(item.sizeText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("🐧 В Linux") { send(item) }
                            .tint(.green)
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.state != .running || sending)
                        ShareLink(item: item.url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            notice = inbox.delete(item)
                        } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                    }
                }
                if !notice.isEmpty {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Button {
                        showGuestFiles = true
                    } label: {
                        Label("📂 Открыть файлы Linux",
                              systemImage: "folder.fill")
                            .fontWeight(.semibold)
                    }
                    .tint(.green)
                    Text("История файлов: каждая версия до 10 МБ сохраняется автоматически (до 20 на файл), удаление и откат обратимы — кнопка часов сверху.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("Файлы до 2 МБ уходят в гостя через консоль в /root/Inbox без сети и SSH, гость подтверждает размер и sha256. Больше — через SCP после установки SSH-пресета.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Инбокс")
            .sheetChrome()
            .macOpen()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("📥 Импорт") { showImporter = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showHistory = true } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .accessibilityLabel("История файлов")
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    var lines: [String] = []
                    for url in urls {
                        switch inbox.importFile(from: url) {
                        case .imported(let name):
                            lines.append("✅ «\(name)» в инбоксе.")
                        case .refused(let reason):
                            lines.append("❌ \(reason)")
                        }
                    }
                    notice = lines.joined(separator: "\n")
                case .failure:
                    notice = "❌ Импорт не удался: файлы не выбраны."
                }
            }
            .onAppear { inbox.reload() }
            .sheet(isPresented: $showHistory) {
                LocalHistoryView(inbox: inbox)
            }
            .sheet(isPresented: $showGuestFiles) {
                GuestFilesView().environmentObject(vm)
            }
        }
    }

    private func send(_ item: InboxStore.Item) {
        guard !sending else { return }
        guard let data = inbox.guestTransferData(for: item) else {
            notice = "Файл больше 2 МБ — передай через SCP: scp -P \(vm.sshHintPort) файл gasan@localhost:~/Inbox/"
            return
        }
        // No dismiss-and-hope: the sheet stays until the
        // guest itself confirms size+sha256 (or honestly
        // says it could not). ✅ only on a guest verdict.
        sending = true
        notice = "Отправляю «\(item.name)» в /root/Inbox гостя…"
        Task { @MainActor in
            let outcome = await GuestFiles.transfer(
                data: data, name: item.name,
                toDir: InboxStore.guestDir, vm: vm) { phase in
                notice = phase
            }
            sending = false
            switch outcome {
            case .confirmedSHA:
                notice = "✅ «\(item.name)» в Linux (/root/Inbox), sha256 совпал."
            case .confirmedSize:
                notice = "✅ «\(item.name)» в Linux (/root/Inbox), подтверждён по размеру."
            case .failed:
                notice = "❌ «\(item.name)» не дошёл: гость не подтвердил файл."
            case .unconfirmed(let reason):
                notice = "⚠️ «\(item.name)»: \(reason)"
            case .refused(let reason):
                notice = reason
            }
        }
    }
}

/// Local History sheet: every revision of every inbox file,
/// newest first, one tap to restore (restore itself is undoable).
struct LocalHistoryView: View {
    @ObservedObject var inbox: InboxStore
    @Environment(\.dismiss) var dismiss
    @State private var restored = ""
    @State private var restoreFailed = false

    var body: some View {
        NavigationStack {
            List {
                if inbox.history.revisions.isEmpty {
                    Text("Пока пусто. Версии появятся сами, когда файлы в инбоксе появятся или изменятся.")
                        .foregroundStyle(.secondary)
                }
                ForEach(inbox.history.revisions) { revision in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(revision.originalName)
                            Text("\(revision.date.formatted(date: .abbreviated, time: .shortened)) · \(revision.sizeText)")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("⏪ Откатить") {
                            switch inbox.restore(revision) {
                            case .restored(let undoSaved, let hadCurrent):
                                restoreFailed = false
                                restored = hadCurrent
                                    ? (undoSaved
                                        ? "«\(revision.originalName)» откачен. Предыдущее состояние тоже сохранено в истории."
                                        : "«\(revision.originalName)» откачен, но предыдущее состояние НЕ сохранено (больше 10 МБ или запись не удалась) — обратного отката нет.")
                                    : "«\(revision.originalName)» восстановлен в инбокс."
                            case .failed(let reason):
                                restoreFailed = true
                                restored = "❌ Откат не удался: \(reason)."
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            if !inbox.history.delete(revision) {
                                restoreFailed = true
                                restored = "❌ Версия «\(revision.originalName)» не удалилась, файл истории на месте."
                            }
                        } label: {
                            Label("Удалить версию", systemImage: "trash")
                        }
                    }
                }
                if !restored.isEmpty {
                    Text(restored)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("История файлов")
            .sheetChrome()
            .macOpen()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .onAppear { inbox.history.reload() }
        }
    }
}
