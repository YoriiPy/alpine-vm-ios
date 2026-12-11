import SwiftUI
import UniformTypeIdentifiers

/// Saved Messages-style inbox: import from Files, send into the
/// guest in one tap, share back out to iOS.
struct InboxView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss
    @StateObject private var inbox = InboxStore()
    @State private var showImporter = false
    @State private var notice = ""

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
                        Button("В Linux") { send(item) }
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.state != .running)
                        ShareLink(item: item.url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) { inbox.delete(item) } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                    }
                }
                if !notice.isEmpty {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    Text("Файлы до 2 МБ уходят в гостя через консоль в ~/Inbox без сети и SSH. Больше — через SCP после установки SSH-пресета.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Инбокс")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Импорт") { showImporter = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    urls.forEach { inbox.importFile(from: $0) }
                }
            }
            .onAppear { inbox.reload() }
        }
    }

    private func send(_ item: Item) {
        guard let lines = inbox.guestTransferLines(for: item) else {
            notice = "Файл больше 2 МБ — передай через SCP: scp -P \(vm.config.sshPort) файл root@localhost:/root/Inbox/"
            return
        }
        vm.sendLines(lines)
        notice = "Отправляю «\(item.name)» в ~/Inbox гостя…"
        dismiss()
    }
}
