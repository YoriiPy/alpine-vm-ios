import SwiftUI
import UniformTypeIdentifiers

/// 📂 Файлы Linux: зайти в файловую систему гостя одной
/// кнопкой, перекинуть туда файл с iPhone в открытую папку,
/// забрать файл обратно в инбокс, создать папку, удалить.
/// Всё через serial-консоль: SSH и сеть не нужны.
struct GuestFilesView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss

    @State private var path = "/root"
    @State private var entries: [GuestFiles.Entry] = []
    @State private var busy = false
    @State private var notice = ""
    @State private var showImporter = false
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var selected: GuestFiles.Entry?
    @State private var pendingDelete: GuestFiles.Entry?
    @State private var downloadedURL: URL?
    @State private var loadedOnce = false

    private var running: Bool { vm.state == .running }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                pathBar
                quickChips
                if !running {
                    stoppedState
                } else if busy && entries.isEmpty {
                    Spacer()
                    ProgressView("Спрашиваю Linux…")
                    Spacer()
                } else {
                    fileList
                }
                if !notice.isEmpty || downloadedURL != nil {
                    noticeBar
                }
            }
            .navigationTitle("Файлы Linux")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("С iPhone сюда",
                              systemImage: "square.and.arrow.down")
                    }
                    .tint(.green)
                    .fontWeight(.semibold)
                    .disabled(!running || busy)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            newFolderName = ""
                            showNewFolder = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .disabled(!running || busy)
                        .accessibilityLabel("Новая папка")
                        Button {
                            Task { await reload() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(!running || busy)
                        .accessibilityLabel("Обновить")
                        Button("Готово") { dismiss() }
                    }
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result, !urls.isEmpty {
                    Task { await upload(urls) }
                }
            }
            .alert("Новая папка в \(path)", isPresented: $showNewFolder) {
                TextField("Имя папки", text: $newFolderName)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Создать") {
                    Task { await makeFolder() }
                }
                Button("Отмена", role: .cancel) {}
            }
            .confirmationDialog(
                selected?.name ?? "",
                isPresented: Binding(
                    get: { selected != nil },
                    set: { if !$0 { selected = nil } }),
                titleVisibility: .visible
            ) {
                if let entry = selected {
                    if !entry.isOther {
                        Button("📥 Скачать на iPhone") {
                            selected = nil
                            Task { await download(entry) }
                        }
                        Button("🐧 Открыть в Linux") {
                            GuestFiles.openInGuest(entry, in: path, vm: vm)
                            notice = "Открываю «\(entry.name)» в Linux…"
                            selected = nil
                        }
                    }
                    Button("🗑️ Удалить", role: .destructive) {
                        pendingDelete = entry
                        selected = nil
                    }
                }
                Button("Отмена", role: .cancel) { selected = nil }
            }
            .alert("Удалить из Linux?",
                   isPresented: Binding(
                       get: { pendingDelete != nil },
                       set: { if !$0 { pendingDelete = nil } })) {
                Button("Удалить", role: .destructive) {
                    if let entry = pendingDelete {
                        pendingDelete = nil
                        Task { await delete(entry) }
                    }
                }
                Button("Отмена", role: .cancel) { pendingDelete = nil }
            } message: {
                if let entry = pendingDelete {
                    Text(GuestFiles.join(path, entry.name)
                         + (entry.isDirectory
                            ? " — папка со всем содержимым." : ""))
                }
            }
            .onAppear {
                if running && !loadedOnce {
                    loadedOnce = true
                    Task { await reload() }
                }
            }
            .onChange(of: vm.state) { _, state in
                if state == .running && !loadedOnce {
                    loadedOnce = true
                    Task { await reload() }
                }
            }
        }
    }

    // MARK: - Pieces

    private var pathBar: some View {
        HStack(spacing: 10) {
            Button {
                path = GuestFiles.parent(of: path)
                Task { await reload() }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
            }
            .disabled(path == "/" || busy || !running)
            .accessibilityLabel("Папка выше")
            Image(systemName: "folder.fill")
                .foregroundStyle(.green)
            Text(path)
                .font(.footnote.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if busy {
                ProgressView().controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .liquidGlass(cornerRadius: 0)
    }

    private var quickChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["/root", "/root/Inbox", "/home/gasan",
                         "/tmp", "/etc", "/"], id: \.self) { dir in
                    Button(dir == "/" ? "Корень /" : dir) {
                        path = dir
                        Task { await reload() }
                    }
                    .font(.footnote.monospaced())
                    .buttonStyle(.bordered)
                    .tint(path == dir ? .green : .secondary)
                    .disabled(busy || !running)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var stoppedState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "folder.fill")
                .font(.system(size: 44))
                .foregroundStyle(.green)
            Text("Файлы появятся, когда Linux работает.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if vm.state == .stopped || vm.state == .error {
                Button {
                    Task { await vm.start() }
                } label: {
                    Label("Запуск Linux", systemImage: "play.fill")
                        .font(.headline)
                }
                .buttonStyle(AccentPillButtonStyle(color: .green))
            } else {
                ProgressView("Linux запускается…")
            }
            Spacer()
        }
        .padding(.horizontal, 24)
    }

    private var fileList: some View {
        List {
            if entries.isEmpty && !busy {
                Text("Папка пустая. Нажми «С iPhone сюда» — файл "
                     + "упадёт прямо в \(path).")
                    .foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                Button {
                    if entry.isDirectory {
                        path = GuestFiles.join(path, entry.name)
                        Task { await reload() }
                    } else {
                        selected = entry
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: entry.isDirectory
                              ? "folder.fill"
                              : entry.isOther
                                  ? "questionmark.folder"
                                  : "doc.fill")
                            .foregroundStyle(entry.isDirectory
                                             ? .green : .blue)
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !entry.isDirectory {
                                Text(entry.isOther
                                     ? "служебный файл"
                                     : entry.sizeText)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if entry.isDirectory {
                            Image(systemName: "chevron.right")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .disabled(busy)
                .swipeActions {
                    Button(role: .destructive) {
                        pendingDelete = entry
                    } label: {
                        Label("Удалить", systemImage: "trash")
                    }
                }
            }
            if entries.count >= GuestFiles.maxEntries {
                Text("Показаны первые \(GuestFiles.maxEntries) — "
                     + "папка больше, зайди глубже.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section {
                Text("С iPhone сюда — до 2 МБ в открытую папку, "
                     + "без SSH и сети. Обратно на iPhone — до "
                     + "256 КБ, файл ляжет в инбокс. Больше — "
                     + "через SCP после SSH-пресета.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.plain)
        .refreshable { await reload() }
    }

    private var noticeBar: some View {
        HStack(spacing: 10) {
            if !notice.isEmpty {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            Spacer()
            if let url = downloadedURL {
                ShareLink(item: url) {
                    Label("Поделиться",
                          systemImage: "square.and.arrow.up")
                        .font(.footnote.weight(.semibold))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .liquidGlass(cornerRadius: 0)
    }

    // MARK: - Actions (serial console is one channel: busy
    // guard keeps listing/upload/download from interleaving)

    private func reload() async {
        guard running, !busy else { return }
        busy = true
        defer { busy = false }
        let result = await GuestFiles.list(path, vm: vm)
        entries = result.entries
        if let error = result.error {
            notice = error
        } else if vm.bootProgress < 1 {
            notice = "Linux ещё запускается — если пусто, обнови чуть позже."
        }
    }

    private func upload(_ urls: [URL]) async {
        guard running, !busy else { return }
        busy = true
        defer { busy = false }
        var sent: [String] = []
        var failed: [String] = []
        for url in urls {
            guard let lines = GuestFiles.uploadLines(
                from: url, toDir: path) else {
                failed.append(url.lastPathComponent)
                continue
            }
            notice = "Перекидываю «\(url.lastPathComponent)» в \(path)…"
            guard vm.sendLines(lines) else {
                // Paused/shutting down: refused, not queued —
                // do not burn the 120 s verify wait either.
                failed.append(url.lastPathComponent)
                continue
            }
            // The verify command queues behind the heredoc on
            // the serial line, so its answer proves the file
            // really landed before we claim success.
            let dest = GuestFiles.join(
                path, url.lastPathComponent
                    .replacingOccurrences(of: "'", with: "_"))
            let check = await GuestControl.run(
                "ls -l \(GuestFiles.quote(dest))",
                vm: vm, timeout: 120, maxLines: 5, pollMs: 200)
            if check.contains(url.lastPathComponent
                                .replacingOccurrences(of: "'", with: "_")) {
                sent.append(url.lastPathComponent)
            } else {
                failed.append(url.lastPathComponent)
            }
        }
        if !sent.isEmpty {
            notice = "✅ В Linux (\(path)): "
                + sent.joined(separator: ", ")
        }
        if !failed.isEmpty {
            notice = (sent.isEmpty ? "" : notice + " · ")
                + "Не ушло (больше 2 МБ или гость занят): "
                + failed.joined(separator: ", ")
        }
        let result = await GuestFiles.list(path, vm: vm)
        entries = result.entries
    }

    private func download(_ entry: GuestFiles.Entry) async {
        guard running, !busy else { return }
        busy = true
        defer { busy = false }
        downloadedURL = nil
        notice = "Скачиваю «\(entry.name)» на iPhone…"
        let result = await GuestFiles.download(
            entry, fromDir: path, vm: vm) { done, total in
            if total > 1 {
                notice = "Скачиваю «\(entry.name)»: кусок "
                    + "\(min(done + 1, total))/\(total)…"
            }
        }
        if let url = result.url {
            downloadedURL = url
            notice = "✅ «\(entry.name)» на iPhone, лежит в инбоксе."
        } else {
            notice = result.error ?? "Не скачалось."
        }
    }

    private func makeFolder() async {
        guard running, !busy else { return }
        busy = true
        defer { busy = false }
        if let error = await GuestFiles.makeFolder(
            named: newFolderName, in: path, vm: vm) {
            notice = error
        } else {
            notice = "✅ Папка создана в \(path)."
        }
        let result = await GuestFiles.list(path, vm: vm)
        entries = result.entries
    }

    private func delete(_ entry: GuestFiles.Entry) async {
        guard running, !busy else { return }
        busy = true
        defer { busy = false }
        if let error = await GuestFiles.delete(
            entry, in: path, vm: vm) {
            notice = error
        } else {
            notice = "🗑️ Удалено из Linux: \(entry.name)"
        }
        let result = await GuestFiles.list(path, vm: vm)
        entries = result.entries
    }
}
