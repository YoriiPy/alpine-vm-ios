import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    private func profileTitle(_ p: Profile) -> String {
        if p == .custom {
            return vm.customProfile?.customProfileName ?? vm.config.customProfileName
        }
        return p.rawValue
    }
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss
    @State private var confirmReset = false
    @State private var pendingPreset: Preset?
    @State private var pendingRestore: Snapshot?
    @State private var renaming: Snapshot?
    @State private var renameText = ""
    @State private var showSaveCustom = false
    @State private var customNameText = ""
    @State private var showImporter = false
    @State private var importStatus = ""
    @State private var readiness: VMReadiness.Report?

    var body: some View {
        NavigationStack {
            Form {
                Section("Активность") {
                    UsageRingsView(usage: vm.usage)
                }
                Section("Готовность VM") {
                    if let r = readiness {
                        HStack(alignment: .firstTextBaseline) {
                            Text("\(r.score)")
                                .font(.system(size: 44, weight: .bold,
                                              design: .rounded))
                                .foregroundStyle(r.score >= 65 ? .green
                                                 : r.score >= 40 ? .orange
                                                 : .red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("из 100").font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(r.verdict).font(.subheadline)
                            }
                        }
                        Text(r.budgetText).font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(Array(r.factors.prefix(3).enumerated()),
                                id: \.offset) { _, f in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("−\(f.points) · \(f.label)")
                                    .font(.subheadline.bold())
                                Text(f.advice).font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if r.factors.isEmpty {
                            Text("Ни одного штрафа: JIT, тепло, батарея, диск и память в норме.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Button("Пересчитать готовность") {
                        readiness = VMReadiness.current(config: vm.config)
                    }
                }
                ProfilesSection()
                Section("Своя настройка и файл профиля") {
                    Button {
                        customNameText = vm.config.customProfileName
                        showSaveCustom = true
                    } label: {
                        Label("Сохранить текущие настройки как свой профиль",
                              systemImage: "square.and.arrow.down")
                    }
                    if let custom = vm.customProfile {
                        HStack {
                            Text("Сохранён: \(custom.customProfileName) · \(custom.cpuCores) CPU · \(custom.memoryMB) МБ")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Применить") { vm.applyCustomProfile() }
                                .buttonStyle(.borderless)
                            Button(role: .destructive) {
                                vm.deleteCustomProfile()
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    if let url = vm.exportProfileURL() {
                        ShareLink(item: url) {
                            Label("Экспорт профиля JSON",
                                  systemImage: "square.and.arrow.up")
                        }
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label("Импорт профиля JSON",
                              systemImage: "square.and.arrow.down.on.square")
                    }
                    if !importStatus.isEmpty {
                        Text(importStatus)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("Файл профиля — все широкие настройки одним маленьким JSON. Импорт проверяет формат и ужимает значения в безопасные диапазоны; эксперименты GPU/звука из файла не включаются.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Ресурсы") {
                    Stepper("Ядра CPU: \(vm.config.cpuCores)",
                            value: $vm.config.cpuCores, in: 1...6)
                    Stepper("Память гостя: \(vm.config.memoryMB) МБ",
                            value: $vm.config.memoryMB, in: 256...4096, step: 128)
                    Stepper("Диск: \(vm.config.diskGB) ГБ",
                            value: $vm.config.diskGB, in: 1...32)
                    Stepper("JIT-кэш (tb-size): \(vm.config.jitCacheMB) МБ",
                            value: $vm.config.jitCacheMB, in: 64...1024, step: 64)
                    if vm.config.memoryMB + vm.config.jitCacheMB > 2048 {
                        Text("Память гостя + JIT-кэш больше 2 ГБ: проверка перед стартом может заблокировать запуск, если iOS не даст столько памяти.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Text("Применяется при следующем запуске Linux. Диск только растёт, уменьшение размер файла не трогает.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Графика и FPS") {
                    Toggle("Графика (XFCE)",
                           isOn: $vm.config.enableGraphics)
                    Picker("Лимит FPS", selection: $vm.config.fpsLimit) {
                        Text("Авто (губернатор)").tag(0)
                        Text("10").tag(10)
                        Text("15").tag(15)
                        Text("20").tag(20)
                        Text("30").tag(30)
                        Text("45").tag(45)
                        Text("60").tag(60)
                        Text("120").tag(120)
                        Text("Без лимита").tag(240)
                    }
                    Picker("Разрешение гостя", selection: $vm.config.resolution) {
                        ForEach(ResolutionPreset.allCases, id: \.self) { r in
                            Text(r.rawValue).tag(r)
                        }
                    }
                    Toggle("Динамическое разрешение по FPS",
                           isOn: $vm.config.dynamicResolution)
                    Toggle("Целочисленное масштабирование",
                           isOn: $vm.config.integerScaling)
                    Toggle("⛶ Полноэкранный режим по умолчанию",
                           isOn: $vm.config.fullscreenDefault)
                    Text("Экран Linux на весь дисплей без рамок и чёрных полос: разрешение гостя подстраивается под пропорции iPhone, тулбар и статус-бар скрыты. Свайп от верхнего края возвращает кнопки и Quick Menu, выход — там же. Включается и кнопкой в Quick Menu.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Toggle("Аппаратная графика гостя (эксперимент)", isOn: Binding(
                        get: { vm.config.graphicsMode == .hardwareExperimental },
                        set: { vm.config.graphicsMode = $0 ? .hardwareExperimental : .software }))
                    if vm.config.graphicsMode == .hardwareExperimental {
                        Text("Эксперимент: нужна сборка движка с GPU (CI engine=gpu, VirGL/Venus → Metal). На обычном движке Linux не запустится — верни «Программная». Проверка в госте: glxinfo -B, vulkaninfo --summary.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Text("Сейчас: \(vm.config.displayWidth)×\(vm.config.displayHeight). Динамическое разрешение — потолок выбранное, вниз по лестнице при просадке FPS и обратно при запасе, в любом профиле. Рендер — Metal.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Оптимизация и тепло") {
                    Picker("Губернатор", selection: $vm.config.governorAggressiveness) {
                        ForEach(GovernorAggressiveness.allCases, id: \.self) { g in
                            Text(g.rawValue).tag(g)
                        }
                    }
                    Picker("Тепловой лимит", selection: $vm.config.thermalLimit) {
                        ForEach(ThermalLimit.allCases, id: \.self) { t in
                            Text(t.rawValue).tag(t)
                        }
                    }
                    Toggle("Авто-пауза при сворачивании",
                           isOn: $vm.config.autoPauseEnabled)
                    Toggle("Экономия при простое (5 FPS)",
                           isOn: $vm.config.idleSaverEnabled)
                    if vm.config.idleSaverEnabled {
                        Picker("Простой до экономии", selection: $vm.config.idleTimeoutSec) {
                            Text("1 минута").tag(60)
                            Text("3 минуты").tag(180)
                            Text("5 минут").tag(300)
                            Text("10 минут").tag(600)
                            Text("30 минут").tag(1800)
                        }
                    }
                    Text(vm.governorText.isEmpty
                         ? "FPS подстраивается под JIT, нагрев и батарею"
                         : vm.governorText)
                        .font(.footnote)
                    let rec = DeviceGovernor.recommendedProfile()
                    Text("Рекомендуемый профиль: \(rec.profile.rawValue) — \(rec.reason)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Сеть, диск и файлы") {
                    Picker("Сеть", selection: Binding(
                        get: {
                            if !vm.config.enableNetwork { return 2 }
                            return vm.config.sshForwarding ? 0 : 1
                        },
                        set: { mode in
                            vm.config.enableNetwork = mode != 2
                            vm.config.sshForwarding = mode == 0
                        })) {
                        Text("NAT + SSH").tag(0)
                        Text("NAT без SSH").tag(1)
                        Text("Выключена (изоляция)").tag(2)
                    }
                    HStack {
                        Text("SSH-порт на iPhone")
                        Spacer()
                        TextField("2222", value: $vm.config.sshPort,
                                  format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    Toggle("Общая папка с iPhone (через SSH)",
                           isOn: $vm.config.enableSharedFolder)
                    Toggle("Ghost-сессия (откат после выключения)",
                           isOn: $vm.config.ghostMode)
                    Text("SSH: ssh root@localhost -p \(vm.config.sshPort) после установки openssh в Alpine. Без сети первая установка и apk не скачают пакеты.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Звук, мышь и буфер обмена") {
                    Toggle("Звук гостя (эксперимент)", isOn: $vm.config.soundEnabled)
                    if vm.config.soundEnabled {
                        Text("Эксперимент: звуковая карта virtio-sound без вывода звука — движок собран без аудио-бэкендов, Linux может не запуститься. По умолчанию выключено.")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Picker("Режим мыши", selection: $vm.config.mouseMode) {
                        ForEach(MouseModeSetting.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    Toggle("Буфер обмена iOS ↔ Linux",
                           isOn: $vm.config.clipboardSync)
                }
                Section("Авто-снапшоты") {
                    Picker("Когда делать", selection: $vm.config.autoSnapshotMode) {
                        ForEach(AutoSnapshotMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    Stepper("Хранить авто-бэкапов: \(vm.config.autoSnapshotKeep)",
                            value: $vm.config.autoSnapshotKeep, in: 1...10)
                    Text("APFS-клоны диска, старые авто-бэкапы чистятся сами; ручные и заблокированные слоты не трогаются.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Пресеты программ") {
                    ForEach(Preset.allCases, id: \.self) { preset in
                        Button {
                            pendingPreset = preset
                        } label: {
                            HStack {
                                Text(preset.rawValue).foregroundStyle(.primary)
                                Spacer()
                                Text(preset.hint)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(vm.state != .running)
                    }
                }
                Section("Стабильность") {
                    Toggle("Безопасный режим запуска", isOn: $vm.config.safeMode)
                    Text("1 ядро, 512 МБ, программная графика — для восстановления после сбоев профиля или экспериментальной графики. Перед стартом проверяются свободное место, диск и память; обрыв экрана сам переподключается.")
                        .font(.footnote).foregroundStyle(.secondary)
                    ShareLink(item: Stability.journalText()) {
                        Text("Экспорт журнала аварий")
                    }
                }
                Section("Снапшоты") {
                    Button("Сделать снапшот диска") {
                        Task { await vm.makeSnapshot() }
                    }
                    .disabled(vm.state != .stopped)
                    ForEach(vm.snapshots.sorted { $0.date > $1.date }) { snap in
                        HStack(spacing: 10) {
                            SnapshotPreview(snap: snap)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(snap.name)
                                    if snap.autoBackup {
                                        Image(systemName: "arrow.uturn.backward.circle")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(snapshotMeta(snap))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                vm.toggleSnapshotLock(snap)
                            } label: {
                                Image(systemName: snap.locked
                                      ? "lock.fill" : "lock.open")
                            }
                            .buttonStyle(.borderless)
                            Button("Откат") { pendingRestore = snap }
                                .buttonStyle(.borderless)
                                .disabled(vm.state != .stopped)
                            Button(role: .destructive) {
                                Task { await vm.deleteSnapshot(snap) }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .disabled(snap.locked)
                        }
                        .swipeActions(edge: .leading) {
                            Button("Переименовать") {
                                renameText = snap.name
                                renaming = snap
                            }
                        }
                    }
                    Text("Перед откатом текущее состояние само сохраняется авто-бэкапом (хранятся последние 3). Замок защищает слот от удаления.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("JIT") {
                    Text(JITManager.statusText)
                        .font(.footnote)
                        .foregroundStyle(JITManager.isAvailable ? .green : .orange)
                    Text("Как включить: поставь приложение через SideStore или AltStore и нажми Enable JIT, либо запусти через StikDebug. Без JIT графический Linux работает, но заметно медленнее.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Капсула сессии") {
                    if let url = vm.sessionCapsule() {
                        ShareLink(item: url) {
                            Label("Поделиться настройками и прогрессом",
                                  systemImage: "capsule")
                        }
                    }
                    Text("Профиль, ресурсы, список снапшотов и прогресс уроков одним маленьким файлом — вместо экспорта гигабайтов диска.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Магазин образов") {
                    ForEach(ImageStore.catalog) { pack in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(pack.title)
                                Text(pack.badge)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if vm.activeImagePackID == pack.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                            Text(pack.detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 12) {
                                if let bytes = vm.installedImageBytes[pack.id] {
                                    Text("Установлен · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                    if vm.activeImagePackID != pack.id {
                                        Button("Выбрать") {
                                            Task { await vm.activateImagePack(pack) }
                                        }
                                        .buttonStyle(.borderless)
                                        Button(role: .destructive) {
                                            Task { await vm.deleteImagePack(pack) }
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                } else {
                                    Button("Скачать ≈\(pack.approxMB) МБ") {
                                        Task { await vm.installImagePack(pack) }
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(vm.imageBusy)
                                }
                            }
                        }
                    }
                    if vm.imageBusy {
                        ProgressView(value: vm.downloadProgress) {
                            Text("Загрузка образа…")
                                .font(.footnote)
                        }
                    }
                    if !vm.imageStatus.isEmpty {
                        Text(vm.imageStatus)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button("Проверить SHA-256 активного образа") {
                        Task { await vm.verifyActiveImage() }
                    }
                    .disabled(vm.imageBusy)
                    Text("Загрузка возобновляется после обрыва и падает на зеркало, если CDN недоступен. SHA-256 каждого файла записывается в манифест. Диск и снапшоты при смене образа не трогаются.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Удалить активный образ и диск", role: .destructive) {
                        confirmReset = true
                    }
                }
                Section {
                    Text("Движок — QEMU только для ARM64-гостя, поэтому приложение в разы легче универсальных VM-приложений. Настройки применяются при следующем запуске Linux; QEMU запускается один раз на процесс, для повторного запуска перезапусти приложение.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Настройки")
            .onAppear {
                if readiness == nil {
                    readiness = VMReadiness.current(config: vm.config)
                }
            }
            .task { await vm.refreshImageState() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .confirmationDialog(
                pendingPreset.map { "Установить «\($0.rawValue)»?" } ?? "",
                isPresented: Binding(
                    get: { pendingPreset != nil },
                    set: { if !$0 { pendingPreset = nil } }),
                titleVisibility: .visible
            ) {
                if let preset = pendingPreset {
                    Button("Установить") {
                        vm.installPreset(preset)
                        pendingPreset = nil
                        dismiss()
                    }
                    Button("Отмена", role: .cancel) { pendingPreset = nil }
                }
            } message: {
                if let preset = pendingPreset {
                    let r = preset.receipt
                    Text("Пакеты: \(r.packages)\nРазмер: ≈\(r.sizeMB) МБ\nВремя: ≈\(JITManager.isAvailable ? r.minutesJIT : r.minutesNoJIT) мин \(JITManager.isAvailable ? "с JIT" : "без JIT") (оценка)\nПеред установкой делается контрольная точка.")
                }
            }
            .confirmationDialog(
                pendingRestore.map { "Откатить к «\($0.name)»?" } ?? "",
                isPresented: Binding(
                    get: { pendingRestore != nil },
                    set: { if !$0 { pendingRestore = nil } }),
                titleVisibility: .visible
            ) {
                if let snap = pendingRestore {
                    Button("Откатить") {
                        Task { await vm.restoreSnapshot(snap) }
                        pendingRestore = nil
                    }
                    Button("Отмена", role: .cancel) { pendingRestore = nil }
                }
            } message: {
                Text("Текущее состояние диска сначала сохранится авто-бэкапом — ошибочный откат можно будет отменить.")
            }
            .alert("Переименовать снапшот",
                   isPresented: Binding(
                       get: { renaming != nil },
                       set: { if !$0 { renaming = nil } })) {
                TextField("Название", text: $renameText)
                Button("Сохранить") {
                    if let snap = renaming {
                        vm.renameSnapshot(snap, to: renameText)
                    }
                    renaming = nil
                }
                Button("Отмена", role: .cancel) { renaming = nil }
            }
            .alert("Свой профиль", isPresented: $showSaveCustom) {
                TextField("Название профиля", text: $customNameText)
                Button("Сохранить") {
                    vm.saveCurrentAsCustomProfile(name: customNameText)
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Текущие детальные настройки сохранятся отдельным профилем и переживут применение пресетов.")
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { url.stopAccessingSecurityScopedResource() }
                    }
                    if let data = try? Data(contentsOf: url),
                       let name = vm.importProfile(data: data) {
                        importStatus = "Импортирован профиль «\(name)»"
                    } else {
                        importStatus = "Не удалось импортировать: не файл профиля LinovaVM"
                    }
                case .failure(let error):
                    importStatus = "Импорт отменён: \(error.localizedDescription)"
                }
            }
            .confirmationDialog("Удалить образ Alpine и диск?",
                                isPresented: $confirmReset) {
                Button("Удалить", role: .destructive) {
                    Task { await vm.resetImage() }
                }
            }
        }
    }
}

/// Snapshot slot preview: last guest frame thumbnail, or a
/// placeholder when the VM never showed graphics.
private struct SnapshotPreview: View {
    @EnvironmentObject var vm: VMController
    let snap: Snapshot
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "desktopcomputer")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 56, height: 36)
        .background(.quaternary)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: snap.id) {
            image = nil
            if let url = await vm.snapshotPreviewURL(snap),
               let data = try? Data(contentsOf: url) {
                image = UIImage(data: data)
            }
        }
    }
}

private func snapshotMeta(_ snap: Snapshot) -> String {
    var parts = [snap.date.formatted(date: .abbreviated, time: .shortened)]
    if !snap.profileName.isEmpty { parts.append(snap.profileName) }
    if snap.diskBytes > 0 {
        parts.append(ByteCountFormatter.string(
            fromByteCount: snap.diskBytes, countStyle: .file))
    }
    if snap.autoBackup { parts.append("авто-бэкап") }
    return parts.joined(separator: " · ")
}

private struct ProfilesSection: View {
    @EnvironmentObject var vm: VMController
    private func profileTitle(_ p: Profile) -> String {
        if p == .custom {
            return vm.customProfile?.customProfileName ?? vm.config.customProfileName
        }
        return p.rawValue
    }
    var body: some View {
        Section("Профили оптимизации") {
            LazyVGrid(columns: [GridItem(.flexible()),
                                GridItem(.flexible())],
                      spacing: 10) {
                ForEach(Profile.optimizationCases, id: \.self) { p in
                    Button {
                        if p == .custom {
                            vm.applyCustomProfile()
                        } else {
                            vm.config.apply(p)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: p.icon)
                                Spacer()
                                if vm.config.profile == p {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                            Text(profileTitle(p))
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Text(p.hint)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .liquidGlassInteractive(cornerRadius: 16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            Text("Один тап ставит все детальные настройки ниже. Тронешь любую из них — профиль сам станет «Своя», название не врёт. Аппаратная графика и звук профилями никогда не включаются.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
