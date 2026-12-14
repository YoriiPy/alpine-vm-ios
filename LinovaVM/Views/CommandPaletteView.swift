import SwiftUI

/// STEAL (IDE): command palette, adapted from VS Code / Raycast.
/// One searchable list for everything the app can do — start,
/// pause, snapshot, presets, profiles, guest commands — instead
/// of hunting through settings and quick-command chips.
struct CommandPaletteView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.dismiss) var dismiss
    @State private var query = ""

    private struct Item: Identifiable {
        var id: String { title }
        let title: String
        let hint: String
        let icon: String
        let enabled: Bool
        let run: () -> Void
    }

    var body: some View {
        NavigationStack {
            List(filtered) { item in
                Button {
                    item.run()
                    dismiss()
                } label: {
                    HStack {
                        Image(systemName: item.icon)
                            .frame(width: 28)
                        VStack(alignment: .leading) {
                            Text(item.title).foregroundStyle(.primary)
                            Text(item.hint)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(!item.enabled)
            }
            .searchable(text: $query, prompt: "Команда, пресет, профиль…")
            .navigationTitle("Команды")
            .sheetChrome()
            .macOpen()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                    .tint(.secondary)
                }
            }
        }
    }

    private var filtered: [Item] {
        let all = items
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.hint.localizedCaseInsensitiveContains(query)
        }
    }

    private var items: [Item] {
        var list: [Item] = [
            Item(title: "Запустить Linux", hint: "старт VM", icon: "play.fill",
                 enabled: vm.state == .stopped || vm.state == .error) {
                Task { await vm.start() }
            },
            Item(title: "Выключить Linux",
                 hint: vm.isShuttingDown
                     ? "уже выключается" : "мягкое выключение гостя",
                 icon: "power",
                 enabled: vm.canStopGuest) { vm.stop() },
            Item(title: "Пауза",
                 hint: vm.manualPaused
                     ? "уже на паузе" : "заморозить гостя (QMP)",
                 icon: "pause.fill",
                 enabled: vm.canPauseGuest) { vm.pause() },
            Item(title: "Продолжить",
                 hint: vm.jitPausedForTunnel
                     ? "JIT-туннель мёртв — продолжит сам, когда вернётся"
                     : "снять с паузы",
                 icon: "playpause.fill",
                 enabled: vm.canResumeGuest) { vm.resume() },
            Item(title: "Первая установка XFCE", hint: "рабочий стол + сохранение на диск",
                 icon: "wand.and.stars", enabled: vm.guestAcceptsCommands) {
                vm.runFirstSetup()
            },
            Item(title: "Снапшот диска", hint: "APFS-клон, VM должна быть выключена",
                 icon: "camera.fill", enabled: vm.guestStoppedForDisk) {
                Task { await vm.makeSnapshot() }
            },
            Item(title: "Вставить из буфера", hint: "iOS clipboard → Linux",
                 icon: "doc.on.clipboard", enabled: vm.guestAcceptsCommands) {
                vm.vnc.sendClipboard()
            },
        ]
        for preset in Preset.allCases {
            list.append(Item(title: "Пресет: \(preset.rawValue)", hint: preset.hint,
                             icon: "shippingbox.fill",
                             enabled: vm.guestAcceptsCommands) {
                vm.installPreset(preset)
            })
        }
        for profile in Profile.onboardingCases {
            list.append(Item(title: "Профиль: \(profile.rawValue)", hint: profile.hint,
                             icon: "slider.horizontal.3", enabled: true) {
                vm.applyProfile(profile)
            })
        }
        for cmd in ["apk update", "df -h", "free -m", "htop", "poweroff"] {
            list.append(Item(title: cmd, hint: "команда в госте", icon: "terminal.fill",
                             enabled: vm.guestAcceptsCommands) {
                vm.send(cmd)
            })
        }
        return list
    }
}
