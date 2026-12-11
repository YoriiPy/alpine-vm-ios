import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss
    @State private var confirmReset = false
    @State private var pendingPreset: Preset?

    var body: some View {
        NavigationStack {
            Form {
                Section("Активность") {
                    UsageRingsView(usage: vm.usage)
                }
                Section("Профиль") {
                    ForEach(Profile.allCases, id: \.self) { p in
                        Button {
                            vm.config.apply(p)
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(p.rawValue).foregroundStyle(.primary)
                                    Text(p.hint)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if vm.config.profile == p {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Section("Ресурсы") {
                    Stepper("Ядра CPU: \(vm.config.cpuCores)",
                            value: $vm.config.cpuCores, in: 1...4)
                    Stepper("Память: \(vm.config.memoryMB) МБ",
                            value: $vm.config.memoryMB, in: 256...2048, step: 128)
                    Stepper("Диск: \(vm.config.diskGB) ГБ",
                            value: $vm.config.diskGB, in: 1...8)
                }
                Section("Возможности") {
                    Toggle("Сеть и SSH (порт \(vm.config.sshPort))",
                           isOn: $vm.config.enableNetwork)
                    Toggle("Общая папка с iPhone (через SSH)",
                           isOn: $vm.config.enableSharedFolder)
                    Toggle("Графика (XFCE)",
                           isOn: $vm.config.enableGraphics)
                    Toggle("Ghost-сессия (откат после выключения)",
                           isOn: $vm.config.ghostMode)
                }
                Section("Графика") {
                    Picker("Лимит FPS", selection: $vm.config.fpsLimit) {
                        Text("Авто (60 с JIT, 30 без)").tag(0)
                        Text("30").tag(30)
                        Text("60").tag(60)
                        Text("Без лимита").tag(240)
                    }
                    Toggle("Целочисленное масштабирование",
                           isOn: $vm.config.integerScaling)
                    Text("Разрешение гостя: \(vm.config.displayWidth)×\(vm.config.displayHeight) (профиль «Игры» — 960×540 ради FPS). Рендер — Metal, масштабирование на GPU.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Адаптивный режим") {
                    Text(vm.governorText.isEmpty
                         ? "FPS подстраивается под JIT, нагрев и батарею"
                         : vm.governorText)
                        .font(.footnote)
                    let rec = DeviceGovernor.recommendedProfile()
                    Text("Рекомендуемый профиль: \(rec.profile.rawValue) — \(rec.reason)")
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
                Section("Снапшоты") {
                    Button("Сделать снапшот диска") {
                        Task { await vm.makeSnapshot() }
                    }
                    ForEach(vm.snapshots) { snap in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(snap.name)
                                Text(snap.date, style: .date)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Откат") {
                                Task { await vm.restoreSnapshot(snap) }
                            }
                            Button(role: .destructive) {
                                Task { await vm.deleteSnapshot(snap) }
                            } label: {
                                Image(systemName: "trash")
                            }
                        }
                    }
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
                Section("Образ Alpine") {
                    Button("Удалить образ и диск", role: .destructive) {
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
            .confirmationDialog("Удалить образ Alpine и диск?",
                                isPresented: $confirmReset) {
                Button("Удалить", role: .destructive) {
                    Task { await vm.resetImage() }
                }
            }
        }
    }
}
