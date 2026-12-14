import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var vm: VMController
    /// Simple screen by default; this opens the hood.
    @AppStorage("advancedUI") private var advancedUI = false
    @AppStorage(GamepadMonitor.deadZoneKey)
    private var padDeadZone = Double(GamepadMonitor.defaultDeadZone)
    @AppStorage("padAutoHideTouch")
    private var padAutoHideTouch = true
    @AppStorage(GamepadMonitor.rightStickMouseKey)
    private var padRightStickMouse = true
    @AppStorage(GamepadMonitor.mouseSpeedKey)
    private var padMouseSpeed =
        Double(GamepadMonitor.defaultMouseSpeed)
    @AppStorage(ShopiAutoReport.enabledKey)
    private var autoReport = false
    @AppStorage(ShopiAutoReport.endpointKey)
    private var autoReportEndpoint = ""
    @State private var autoReportStatus = ShopiAutoReport.status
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
    @State private var exportStatus = ""
    @State private var readiness: VMReadiness.Report?
    @State private var showAddShortcut = false
    @State private var shortcutName = ""
    @State private var shortcutCommand = ""
    @State private var shareURL: URL?
    @State private var shareText: String?
    @State private var showSkinImporter = false
    @State private var skinStatus = ""
    @State private var skinRefresh = 0
    @State private var editingSkin: PadSkin?
    /// Cached body inputs: this Form re-evaluates on every
    /// VMController publish (download/boot progress), and
    /// body used to run JIT probes (sysctl + getifaddrs),
    /// the governor recommendation and a UserDefaults JSON
    /// decode of pad skins on each one — visible as scroll
    /// stutter while Linux downloads/boots behind Settings.
    /// Refreshed on appear / foreground / skin edits.
    @State private var jitAvailable = false
    @State private var jitStatusText = ""
    @State private var recommendedText = ""
    @State private var padSkins: [PadSkin] = []
    @State private var padRemap: [String: UInt32] = [:]
    @Environment(\.scenePhase) private var scenePhase

    private func presetReceipt(_ r: PresetReceipt) -> String {
        let minutes: Int = jitAvailable ? r.minutesJIT : r.minutesNoJIT
        let jit: String = jitAvailable ? "с JIT" : "без JIT"
        return "Пакеты: " + r.packages + "\nРазмер: ≈" + String(r.sizeMB) + " МБ\nВремя: ≈" + String(minutes) + " мин " + jit + " (оценка)\nПеред установкой делается контрольная точка."
    }

    /// GPU toggle is honest about the packaged engine: only an
    /// engine=gpu IPA carries virglrenderer, so on dual/source/
    /// extract builds the toggle is disabled instead of letting
    /// the user arm a mode Engine must silently downgrade.
    /// First hardware step is VirGL (stable stage); Venus is a
    /// separate picker choice, never the default.
    private var hardwareGraphics: Binding<Bool> {
        Binding(get: { vm.config.graphicsMode.isHardware },
                set: { vm.config.graphicsMode = $0 ? .virgl : .software })
    }
    private var gpuEnginePackaged: Bool {
        JITManager.engineKind == "gpu"
    }
    private var networkMode: Binding<Int> {
        Binding(get: {
                    if !vm.config.enableNetwork { return 2 }
                    return vm.config.sshForwarding ? 0 : 1
                },
                set: { mode in
                    vm.config.enableNetwork = mode != 2
                    vm.config.sshForwarding = mode == 0
                })
    }
    private var presetDialog: Binding<Bool> {
        Binding(get: { pendingPreset != nil },
                set: { if !$0 { pendingPreset = nil } })
    }
    private var restoreDialog: Binding<Bool> {
        Binding(get: { pendingRestore != nil },
                set: { if !$0 { pendingRestore = nil } })
    }
    private var renameDialog: Binding<Bool> {
        Binding(get: { renaming != nil },
                set: { if !$0 { renaming = nil } })
    }
    private var sortedSnapshots: [Snapshot] {
        vm.snapshots.sorted { $0.date > $1.date }
    }
    private func scoreColor(_ score: Int) -> Color {
        if score >= 65 { return .green }
        if score >= 40 { return .orange }
        return .red
    }
    private func installedText(_ bytes: Int64) -> String {
        "Установлен · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    private func factorTitle(_ f: VMReadiness.Factor) -> String {
        "−" + String(f.points) + " · " + f.label
    }
    @ViewBuilder private var section0: some View {
        Section(header: SectionTitle(text: "Активность", icon: "flame.fill", color: .orange)) {
            UsageRingsView(usage: vm.usage)
        }
    }
    @ViewBuilder private var section1: some View {
        Section(header: SectionTitle(text: "Готовность VM", icon: "gauge.with.needle.fill", color: .green)) {
            if let r = readiness {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(r.score)")
                        .font(.system(size: 44, weight: .bold,
                                      design: .rounded))
                        .foregroundStyle(scoreColor(r.score))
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
                        Text(factorTitle(f))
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
            Button("🔄 Пересчитать готовность") {
                readiness = VMReadiness.current(config: vm.config)
            }
        }
    }
    @ViewBuilder private var section2: some View { ProfilesSection() }
    @ViewBuilder private var section3: some View {
        Section(header: SectionTitle(text: "Своя настройка и файл профиля", icon: "person.crop.circle.fill", color: .indigo)) {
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
            Button {
                shareURL = vm.exportProfileURL()
                exportStatus = shareURL == nil
                    ? "Экспорт не записался, файл не создан. Причина в консоли."
                    : ""
            } label: {
                Label("Экспорт профиля JSON",
                      systemImage: "square.and.arrow.up")
            }
            if !exportStatus.isEmpty {
                Text(exportStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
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
    }
    @ViewBuilder private var section4: some View {
        Section(header: SectionTitle(text: "Ресурсы", icon: "cpu.fill", color: .blue)) {
            Stepper("Ядра CPU: \(vm.config.cpuCores)",
                    value: $vm.config.cpuCores, in: 1...6)
            Stepper("Память гостя: \(vm.config.memoryMB) МБ",
                    value: $vm.config.memoryMB, in: 256...4096, step: 128)
            Stepper("Диск: \(vm.config.diskGB) ГБ",
                    value: $vm.config.diskGB, in: 1...32)
            Stepper("JIT-кэш (tb-size): \(vm.config.jitCacheMB) МБ",
                    value: $vm.config.jitCacheMB, in: 64...512, step: 64)
            if vm.config.memoryMB + vm.config.jitCacheMB > 2048 {
                Text("Память гостя + JIT-кэш больше 2 ГБ: проверка перед стартом может заблокировать запуск, если iOS не даст столько памяти.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Text("Применяется при следующем запуске Linux. Диск только растёт, уменьшение размер файла не трогает.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var section5: some View {
        Section(header: SectionTitle(text: "Графика и FPS", icon: "display", color: .purple)) {
            Toggle("Графика (XFCE)",
                   isOn: $vm.config.enableGraphics)
            Toggle("⚡ Приоритет FPS", isOn: $vm.config.fpsPriority)
            if vm.config.fpsPriority {
                Picker("Цель FPS", selection: $vm.config.fpsTarget) {
                    Text("30").tag(30)
                    Text("45").tag(45)
                    Text("60").tag(60)
                }
                Text("Кадр в приоритете: губернатор, авто-режим и экономия при простое не режут FPS ниже цели, кроме критического перегрева. Реальный FPS сейчас: \(Int(vm.measuredFPS.rounded())) — в TCI гость может честно давать меньше цели.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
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
            Text("Весь экран.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Toggle("🎮 Аппаратная графика гостя (эксперимент)", isOn: hardwareGraphics)
                .disabled(!gpuEnginePackaged)
            Text("Рендерер: \(vm.config.graphicsMode.rendererTitle) · движок IPA: \(JITManager.engineKind)")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if !gpuEnginePackaged {
                Text("Требуется отдельная сборка с GPU-движком (CI engine=gpu: virglrenderer + ANGLE + MoltenVK). В этой сборке аппаратная графика недоступна, гость честно запустится на программном рендере.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            } else if vm.config.graphicsMode.isHardware {
                Picker("Аппаратный рендерер", selection: $vm.config.graphicsMode) {
                    Text("VirGL OpenGL — стабильнее").tag(GraphicsMode.virgl)
                    Text("VirGL + Venus Vulkan — эксперимент").tag(GraphicsMode.venus)
                }
                Text(vm.config.graphicsMode == .venus
                     ? "Venus добавляет Vulkan-capset поверх MoltenVK. Если гость не стартует или vulkaninfo показывает Lavapipe — вернись на VirGL."
                     : "VirGL: OpenGL гостя через ANGLE в Metal. Проверка в госте после пресета «Лёгкое 3D»: alpine-gpu-check")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                Button("🎮 Профиль «Игры GPU»: 960×540, динамическое разрешение") {
                    let mode = vm.config.graphicsMode
                    vm.applyProfile(.games) { cfg in
                        cfg.graphicsMode = mode
                        cfg.resolution = .r960
                        cfg.dynamicResolution = true
                    }
                }
            }
            Text("Сейчас: \(vm.config.displayWidth)×\(vm.config.displayHeight). Динамическое разрешение — потолок выбранное, вниз по лестнице при просадке FPS и обратно при запасе, в любом профиле. Рендер — Metal.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var section6: some View {
        Section(header: SectionTitle(text: "Оптимизация и тепло", icon: "thermometer.sun.fill", color: .red)) {
            Toggle("🤖 Авто-режим (локальный ИИ)",
                   isOn: $vm.config.autoModeEnabled)
            if vm.config.autoModeEnabled {
                Text(vm.autoText.isEmpty
                     ? "Локальная модель на устройстве выбирает производительность, FPS и разрешение по нагрузке гостя, теплу, батарее и JIT/TCI. Без облака; честно — это взвешенная эвристика, а не нейросеть."
                     : vm.autoText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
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
            if !recommendedText.isEmpty {
                Text(recommendedText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
    @ViewBuilder private var section7: some View {
        Section(header: SectionTitle(text: "Сеть, диск и файлы", icon: "network", color: .teal)) {
            Picker("Сеть", selection: networkMode) {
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
            Text("SSH: ssh gasan@localhost -p \(vm.sshHintPort) после первой установки (openssh ставит SetupScript; root по паролю sshd не пускает). Без сети первая установка и apk не скачают пакеты.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("VS Code в браузере (пресет code-server): http://127.0.0.1:\(vm.codeHintPort) в Safari на этом iPhone; порт проброшен только на loopback, в локальную сеть гость не виден.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var section8: some View {
        Section(header: SectionTitle(text: "Звук, мышь и буфер обмена", icon: "speaker.wave.3.fill", color: .pink)) {
            Toggle("Звук гостя (48 кГц стерео)", isOn: $vm.config.soundEnabled)
            if vm.config.soundEnabled {
                Text("48 кГц.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Picker("Режим мыши", selection: $vm.config.mouseMode) {
                ForEach(MouseModeSetting.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            Toggle("Буфер обмена iOS ↔ Linux",
                   isOn: $vm.config.clipboardSync)
        }
    }
    @ViewBuilder private var section9: some View {
        Section(header: SectionTitle(text: "Авто-снапшоты", icon: "camera.fill", color: .cyan)) {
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
    }
    @ViewBuilder private var section10: some View {
        Section(header: SectionTitle(text: "Пресеты программ", icon: "shippingbox.fill", color: .brown)) {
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
    }
    @ViewBuilder private var section11: some View {
        Section(header: SectionTitle(text: "Стабильность", icon: "shield.fill", color: .green)) {
            Toggle("Безопасный режим запуска", isOn: $vm.config.safeMode)
            Toggle("Всегда без JIT (TCI, медленно)", isOn: $vm.config.allowNoJITLaunch)
            Text("JIT — быстро. Без JIT — TCI.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Сбросить счётчик вылетов и лестницу") {
                JITManager.resetCrashState()
            }
            Button("Экспорт журнала аварий") {
                shareText = Stability.journalText()
            }
            Button("🩺 Отчёт ИИ-диагностики вылета") {
                shareText = CrashDoctor.lastReport()
            }
            Button("📨 Отчёт Шопи: ошибка и устранение") {
                shareText = ShopiErrorReport.message()
            }
            Button("🤖 Сбросить обучение ИИ") {
                CrashDoctor.resetLearning()
            }
            Button("📨 Короткий отчёт Шопи") {
                shareText = ShopiErrorReport.shortMessage()
            }
            Button("📋 Копировать отчёт Шопи") {
                ShopiErrorReport.copyToPasteboard()
            }
            Toggle("📨 Отправлять отчёт Шопи автоматически",
                   isOn: $autoReport)
            if autoReport {
                TextField("Адрес: https://ntfy.sh/длинная-случайная-тема",
                          text: $autoReportEndpoint)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                Text("Токенов в приложении нет и не будет: адрес вводишь ты сам. Кто знает тему ntfy, тот читает её — делай длинной и случайной. Без адреса отправки нет.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Проверить отправку") {
                    ShopiAutoReport.sendTest()
                    autoReportStatus = "Проверка отправлена в очередь…"
                }
                Text(autoReportStatus)
                    .font(.footnote).foregroundStyle(.secondary)
                    .onAppear {
                        autoReportStatus = ShopiAutoReport.status
                    }
            }
        }
    }
    @ViewBuilder private var section12: some View {
        Section(header: SectionTitle(text: "Снапшоты", icon: "photo.stack.fill", color: .blue)) {
            Button("📸 Сделать снапшот диска") {
                Task { await vm.makeSnapshot() }
            }
            .disabled(!vm.guestStoppedForDisk)
            ForEach(sortedSnapshots) { snap in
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
                    Button("⏪ Откат") { pendingRestore = snap }
                        .buttonStyle(.borderless)
                        .disabled(!vm.guestStoppedForDisk)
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
    }
    @ViewBuilder private var section13: some View {
        Section(header: SectionTitle(text: "JIT", icon: "bolt.fill", color: .yellow)) {
            // Running guest: its frozen engineMode.
            // Before launch: tunnel availability only,
            // named as availability, not as a running JIT.
            StatusPill(text: (vm.state == .running
                              || vm.state == .booting)
                           ? (vm.engineMode == .jit
                              ? "⚡ JIT включён (гость)"
                              : "Гость без JIT (TCI)")
                           : (vm.jitLive
                              ? "JIT доступен (туннель жив)"
                              : "JIT не подключён"),
                       color: ((vm.state == .running
                                || vm.state == .booting)
                               ? vm.engineMode == .jit
                               : vm.jitLive)
                           ? .green : .orange)
            Text(jitStatusText)
                .font(.footnote)
                .foregroundStyle(vm.jitLive ? .green : .orange)
            Text("JIT / TCI.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var section14: some View {
        Section(header: SectionTitle(text: "Капсула сессии", icon: "capsule.fill", color: .purple)) {
            Button {
                shareURL = vm.sessionCapsule()
                exportStatus = shareURL == nil
                    ? "Капсула не записалась, файл не создан. Причина в консоли."
                    : ""
            } label: {
                Label("Поделиться настройками и прогрессом",
                      systemImage: "capsule")
            }
            if !exportStatus.isEmpty {
                Text(exportStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("Профиль, ресурсы, список снапшотов и прогресс уроков одним маленьким файлом — вместо экспорта гигабайтов диска.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var section15: some View {
        Section(header: SectionTitle(text: "Магазин образов", icon: "arrow.down.circle.fill", color: .mint)) {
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
                            Text(installedText(bytes))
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
            Button("🛡 Проверить SHA-256 активного образа") {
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
            Text("QEMU ARM64.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var section16: some View {
        Section(header: SectionTitle(text: "Ярлыки приложений", icon: "square.grid.2x2.fill", color: .orange)) {
            ForEach(GuestShortcut.builtins) { sc in
                shortcutRow(sc, deletable: false)
            }
            ForEach(vm.guestShortcuts) { sc in
                shortcutRow(sc, deletable: true)
            }
            Button {
                shortcutName = ""
                shortcutCommand = ""
                showAddShortcut = true
            } label: {
                Label("Свой ярлык", systemImage: "plus.circle")
            }
            Button {
                shareURL = vm.exportShortcutsURL()
                exportStatus = shareURL == nil
                    ? "Экспорт ярлыков не записался, файл не создан. Причина в консоли."
                    : ""
            } label: {
                Label("Экспорт ярлыков JSON",
                      systemImage: "square.and.arrow.up")
            }
            if !exportStatus.isEmpty {
                Text(exportStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("Один тап: лимит FPS ярлыка применяется сразу, приложение запускается в рабочем столе гостя. Профиль ярлыка применяется, только пока Linux остановлен: память и ядра работающей VM на лету не меняются. Приложение должно быть установлено пресетом или apk.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private func shortcutRow(_ sc: GuestShortcut,
                                          deletable: Bool) -> some View {
        HStack {
            Button {
                vm.launchShortcut(sc)
                if vm.state == .running { dismiss() }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sc.name).foregroundStyle(.primary)
                    Text(shortcutHint(sc))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if deletable {
                Button(role: .destructive) {
                    vm.deleteShortcut(sc)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
            }
        }
    }
    private func shortcutHint(_ sc: GuestShortcut) -> String {
        var parts: [String] = [sc.command]
        if let profile = sc.profile {
            parts.append(profile.rawValue)
        }
        if sc.fpsLimit > 0 {
            parts.append(String(sc.fpsLimit) + " FPS")
        }
        return parts.joined(separator: " · ")
    }
    @ViewBuilder private var presetButtons: some View {
        if let preset = pendingPreset {
            Button("Установить") {
                vm.installPreset(preset)
                pendingPreset = nil
                dismiss()
            }
            .disabled(!vm.guestAcceptsCommands)
            Button("Отмена", role: .cancel) { pendingPreset = nil }
        }
    }
    @ViewBuilder private var presetMessage: some View {
        if let preset = pendingPreset {
            Text(presetReceipt(preset.receipt))
        }
    }
    @ViewBuilder private var restoreButtons: some View {
        if let snap = pendingRestore {
            Button("Откатить") {
                Task { await vm.restoreSnapshot(snap) }
                pendingRestore = nil
            }
            Button("Отмена", role: .cancel) { pendingRestore = nil }
        }
    }

    /// Custom gamepad skins: drag layout editor, duplicate a
    /// builtin, import/export JSON, delete. Editing a builtin
    /// first makes its custom copy — builtins stay reference.
    @ViewBuilder private var section17: some View {
        Section(header: SectionTitle(text: "Скины геймпада",
                                     icon: "gamecontroller.fill",
                                     color: .indigo)) {
            ForEach(padSkins) { skin in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(skin.name)
                        Text("\(skin.elements.count) кнопок"
                             + (skin.id.hasPrefix("custom-")
                                ? " · свой" : " · встроенный"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu {
                        Button("Редактировать раскладку") {
                            if skin.id.hasPrefix("custom-") {
                                editingSkin = skin
                            } else if let copy = PadSkinStore.add(skin) {
                                skinStatus = "Копия «\(skin.name)» — правим её, встроенный не трогаем"
                                editingSkin = copy
                            } else {
                                skinStatus = "Лимит своих скинов: \(PadSkinStore.maxCustom)"
                            }
                            skinRefresh += 1
                        }
                        Button("Сделать копию") {
                            if PadSkinStore.add(skin) != nil {
                                skinStatus = "Копия «\(skin.name)» добавлена"
                            } else {
                                skinStatus = "Лимит своих скинов: \(PadSkinStore.maxCustom)"
                            }
                            skinRefresh += 1
                        }
                        Button("Экспорт JSON") {
                            exportSkin(skin)
                        }
                        if skin.id.hasPrefix("custom-") {
                            Button("Удалить", role: .destructive) {
                                PadSkinStore.delete(id: skin.id)
                                skinStatus = "Скин «\(skin.name)» удалён"
                                skinRefresh += 1
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            Button("Импорт скина из JSON") { showSkinImporter = true }
                .id(skinRefresh)
            if !skinStatus.isEmpty {
                Text(skinStatus).font(.footnote)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Мёртвая зона стиков Bluetooth-геймпада: "
                     + "\(Int((padDeadZone * 100).rounded()))%")
                Slider(value: $padDeadZone, in: 0...0.4, step: 0.01)
                Text("Радиальная, с гистерезисом секторов. "
                     + "Дрейфует стик — поднимите; тугой — опустите. "
                     + "Применяется сразу, без переподключения.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Скрывать сенсорный геймпад при подключении "
                   + "физического", isOn: $padAutoHideTouch)
            Toggle("Правый стик — мышь (R3 — левый клик, "
                   + "удерживать = перетаскивание)",
                   isOn: $padRightStickMouse)
            if padRightStickMouse {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Скорость мыши правым стиком: "
                         + "\(Int(padMouseSpeed)) px/с")
                    Slider(value: $padMouseSpeed,
                           in: 300...1800, step: 50)
                    Text("У края стика — полная скорость, "
                         + "у центра — точное наведение. "
                         + "Выключено — правый стик даёт стрелки, "
                         + "как крестовина.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Text("Свой скин выбирается в Quick Menu на экране Linux. "
                     + "Раскладка правится перетаскиванием; файл скина — JSON.")
                .font(.footnote).foregroundStyle(.secondary)
            DisclosureGroup("🎮 Кнопки Bluetooth-геймпада") {
                ForEach(PadButtonRemap.entries) { entry in
                    HStack {
                        Text(entry.label)
                        Spacer()
                        Menu {
                            Button("По умолчанию ("
                                   + PadKeyCatalog.name(
                                       of: entry.defaultKeysym)
                                   + ")") {
                                PadButtonRemap.set(entry.id,
                                                   keysym: nil)
                                padRemap = PadButtonRemap.load()
                            }
                            ForEach(PadKeyCatalog.groups,
                                    id: \.name) { group in
                                Section(group.name) {
                                    ForEach(group.keys) { key in
                                        Button(key.name) {
                                            PadButtonRemap.set(
                                                entry.id,
                                                keysym: key.keysym)
                                            padRemap =
                                                PadButtonRemap.load()
                                        }
                                    }
                                }
                            }
                        } label: {
                            Text(PadKeyCatalog.name(
                                of: PadButtonRemap.keysym(
                                    for: entry.id, in: padRemap))
                                + (padRemap[entry.id] == nil
                                   ? "" : " ✎"))
                        }
                    }
                }
                if !PadButtonRemap.conflicts(in: padRemap)
                    .isEmpty {
                    Text("⚠️ Одна клавиша назначена нескольким "
                         + "кнопкам — работать будут все, "
                         + "отпускание не залипнет.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if !padRemap.isEmpty {
                    Button("Сбросить все кнопки",
                           role: .destructive) {
                        PadButtonRemap.resetAll()
                        padRemap = [:]
                    }
                }
                Text("Применяется сразу, без переподключения; "
                     + "кнопка, удерживаемая в момент смены, "
                     + "отпустится корректно. R3 — клик мыши / "
                     + "Super, не переназначается.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
    private func exportSkin(_ skin: PadSkin) {
        guard let data = PadSkinStore.exportJSON(skin) else {
            skinStatus = "Не удалось собрать файл скина"
            return
        }
        let safe = skin.name.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-"
        }
        let name = "LinovaVM-skin-"
            + (safe.isEmpty ? skin.id : String(String.UnicodeScalarView(safe)))
            + ".json"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            shareURL = url
        } catch {
            skinStatus = "Не удалось записать файл скина"
        }
    }
    private func handleSkinImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let data = (try? FileHandle(forReadingFrom: url))
                .flatMap { try? $0.read(
                    upToCount: PadSkinStore.maxImportBytes + 1) }
            if let data,
               let skin = PadSkinStore.importJSON(data) {
                skinStatus = "Импортирован скин «\(skin.name)»"
            } else {
                skinStatus = "Не удалось импортировать: не файл скина LinovaVM или лимит своих скинов"
            }
            skinRefresh += 1
        case .failure(let error):
            skinStatus = "Импорт отменён: \(error.localizedDescription)"
        }
    }
    @ViewBuilder private var groupA: some View {
        section0
        section1
        section2
        section3
    }
    @ViewBuilder private var groupB: some View {
        section4
        section5
        section6
        section7
    }
    @ViewBuilder private var groupC: some View {
        section8
        section9
        section10
        section11
    }
    @ViewBuilder private var groupD: some View {
        section12
        section13
        section14
        section15
        section16
        section17
    }
    @ViewBuilder private var interfaceSection: some View {
        Section(header: SectionTitle(text: "Интерфейс",
                                     icon: "sparkles",
                                     color: .green)) {
            Toggle("Для продвинутых", isOn: $advancedUI)
            Text(advancedUI
                 ? "Терминал, команды и технические детали видны."
                 : "Простой экран. Всё техническое — под капотом.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
    @ViewBuilder private var formContent: some View {
        Form {
            interfaceSection
            groupA
            groupB
            groupC
            groupD
        }
    }
    private func withChrome<V: View>(_ v: V) -> some View {
        v.navigationTitle("Настройки")
            .sheetChrome()
            .macOpen()
            .tint(.green)
            .onAppear {
                if readiness == nil {
                    readiness = VMReadiness.current(config: vm.config)
                }
                refreshCachedInputs()
            }
            .onChange(of: scenePhase) { _, phase in
                // JIT may have been enabled in StikDebug while
                // Settings was open behind another app.
                if phase == .active { refreshCachedInputs() }
            }
            .onChange(of: skinRefresh) { _, _ in
                padSkins = PadSkinStore.all
            }
            .task { await vm.refreshImageState() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
    }
    private func refreshCachedInputs() {
        jitAvailable = JITManager.isAvailable
        jitStatusText = JITManager.statusText
        let rec = DeviceGovernor.recommendedProfile()
        recommendedText = "Рекомендуемый профиль: "
            + rec.profile.rawValue + " — " + rec.reason
        padSkins = PadSkinStore.all
        padRemap = PadButtonRemap.load()
    }
    private var presetTitle: String {
        pendingPreset.map { "Установить «\($0.rawValue)»?" } ?? ""
    }
    private var restoreTitle: String {
        pendingRestore.map { "Откатить к «\($0.name)»?" } ?? ""
    }
    private func withDialogs<V: View>(_ v: V) -> some View {
        v.confirmationDialog(presetTitle, isPresented: presetDialog, titleVisibility: .visible) {
                presetButtons
            } message: {
                presetMessage
            }
            .confirmationDialog(restoreTitle, isPresented: restoreDialog, titleVisibility: .visible) {
                restoreButtons
            } message: {
                Text("Текущее состояние диска сначала сохранится авто-бэкапом — ошибочный откат можно будет отменить.")
            }
    }
    @ViewBuilder private var renameButtons: some View {
        TextField("Название", text: $renameText)
        Button("Сохранить") {
            if let snap = renaming {
                vm.renameSnapshot(snap, to: renameText)
            }
            renaming = nil
        }
        Button("Отмена", role: .cancel) { renaming = nil }
    }
    @ViewBuilder private var customButtons: some View {
        TextField("Название профиля", text: $customNameText)
        Button("Сохранить") {
            vm.saveCurrentAsCustomProfile(name: customNameText)
        }
        Button("Отмена", role: .cancel) {}
    }
    private func withAlerts<V: View>(_ v: V) -> some View {
        v.alert("Переименовать снапшот", isPresented: renameDialog) {
                renameButtons
            }
            .alert("Свой ярлык", isPresented: $showAddShortcut) {
                TextField("Название", text: $shortcutName)
                TextField("Команда в госте, напр. firefox",
                          text: $shortcutCommand)
                Button("Сохранить") {
                    vm.addShortcut(name: shortcutName,
                                   command: shortcutCommand)
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Команда одной строкой, запускается в рабочем столе гостя (DISPLAY=:0).")
            }
            .alert("Свой профиль", isPresented: $showSaveCustom) {
                customButtons
            } message: {
                Text("Текущие детальные настройки сохранятся отдельным профилем и переживут применение пресетов.")
            }
    }
    private func handleImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            // Cap by bytes actually read, not metadata: some
            // providers report no fileSize, and the file can
            // change between stat and read (TOCTOU).
            let data = (try? FileHandle(forReadingFrom: url))
                .flatMap { try? $0.read(upToCount: 1_000_001) }
            if let data, data.count <= 1_000_000,
               let message = vm.importProfile(data: data) {
                importStatus = message
            } else {
                importStatus = "Не удалось импортировать: не файл профиля LinovaVM"
            }
        case .failure(let error):
            importStatus = "Импорт отменён: \(error.localizedDescription)"
        }
    }
    private var shareURLPresented: Binding<Bool> {
        Binding(get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } })
    }
    private var shareTextPresented: Binding<Bool> {
        Binding(get: { shareText != nil },
                set: { if !$0 { shareText = nil } })
    }
    @ViewBuilder private var shareURLSheet: some View {
        if let url = shareURL {
            VStack(spacing: 16) {
                HStack {
                    Spacer()
                    CloseButton { shareURL = nil }
                }
                Text(url.lastPathComponent).font(.headline)
                ShareLink(item: url) {
                    Label("Поделиться файлом",
                          systemImage: "square.and.arrow.up")
                }
            }
            .padding()
            .presentationDetents([.height(180)])
        }
    }
    @ViewBuilder private var shareTextSheet: some View {
        if let text = shareText {
            VStack(spacing: 16) {
                HStack {
                    Spacer()
                    CloseButton { shareText = nil }
                }
                Text("Журнал аварий").font(.headline)
                ShareLink(item: text) {
                    Label("Поделиться журналом",
                          systemImage: "square.and.arrow.up")
                }
            }
            .padding()
            .presentationDetents([.height(180)])
        }
    }
    private func withImporterReset<V: View>(_ v: V) -> some View {
        v.fileImporter(isPresented: $showImporter, allowedContentTypes: [.json]) { result in
                handleImport(result)
            }
            .fileImporter(isPresented: $showSkinImporter,
                          allowedContentTypes: [.json]) { result in
                handleSkinImport(result)
            }
            .sheet(item: $editingSkin) { skin in
                PadSkinEditorView(skin: skin) { edited in
                    if PadSkinStore.update(edited) {
                        skinStatus = "Раскладка «\(edited.name)» сохранена"
                    } else {
                        skinStatus = "Не удалось сохранить раскладку"
                    }
                    skinRefresh += 1
                }
            }
            .sheet(isPresented: shareURLPresented) { shareURLSheet }
            .sheet(isPresented: shareTextPresented) { shareTextSheet }
            .confirmationDialog("Удалить образ Alpine и диск?", isPresented: $confirmReset) {
                Button("Удалить", role: .destructive) {
                    Task { await vm.resetImage() }
                }
            }
    }
    var body: some View {
        NavigationStack {
            withImporterReset(withAlerts(withDialogs(withChrome(formContent))))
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
            guard let url = await vm.snapshotPreviewURL(snap),
                  !Task.isCancelled else { return }
            // Read + decode off the main actor: up to 4 MB per
            // row on the main thread froze Settings scrolling,
            // and a reused row could receive the previous
            // snapshot's preview after cancellation.
            let loaded = await Task.detached(priority: .utility) {
                guard let handle = try? FileHandle(forReadingFrom: url),
                      let data = try? handle.read(upToCount: 4_000_001),
                      data.count <= 4_000_000,
                      let img = UIImage(data: data) else {
                    return nil as UIImage?
                }
                // Force decode here, not on first render.
                return img.preparingForDisplay() ?? img
            }.value
            guard !Task.isCancelled else { return }
            image = loaded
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
        Section(header: SectionTitle(text: "Профили оптимизации", icon: "slider.horizontal.3", color: .indigo)) {
            LazyVGrid(columns: [GridItem(.flexible()),
                                GridItem(.flexible())],
                      spacing: 10) {
                ForEach(Profile.optimizationCases, id: \.self) { p in
                    Button {
                        withAnimation(MacAnim.list) {
                            _ = vm.applyProfile(p)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: p.icon)
                                Spacer()
                                if vm.config.profile == p {
                                    // Saved ≠ running: launch-bound
                                    // fields of a profile picked
                                    // mid-session wait for the
                                    // next launch (clock), only
                                    // the live half is active.
                                    Image(systemName: vm.profilePendingNextLaunch
                                          ? "clock.circle.fill"
                                          : "checkmark.circle.fill")
                                        .foregroundStyle(vm.profilePendingNextLaunch
                                                         ? .orange : .green)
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
            .listRowBackground(Color(.clear))
            Text(vm.profilePendingNextLaunch
                 ? "🟠 «\(vm.config.profileDisplayName)» сохранён: FPS, тепло и губернатор уже действуют, CPU/память/диск/JIT-кэш — после перезапуска приложения и Linux. Сейчас работает: \(vm.runningProfileText)."
                 : "Один тап. Пока Linux работает, FPS/тепло/губернатор профиля действуют сразу, а CPU/память/диск/JIT-кэш — со следующего запуска.")
                .font(.footnote)
                .foregroundStyle(vm.profilePendingNextLaunch
                                 ? .orange : .secondary)
        }
    }
}
