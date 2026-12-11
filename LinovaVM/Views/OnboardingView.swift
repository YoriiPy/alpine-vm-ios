import SwiftUI

/// First-launch onboarding, Andarium-style: pick a profile, see the
/// JIT status, and go straight to a working graphical Linux.
struct OnboardingView: View {
    @EnvironmentObject var vm: VMController
    @Binding var shown: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("LinovaVM — Alpine Linux на твоём iPhone")
                            .font(.largeTitle.bold())
                        Text("Полноценный графический Linux: рабочий стол XFCE, пакеты через apk, SSH, файлы и снапшоты. Всё настраивается само.")
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Выбери профиль").font(.headline)
                        ForEach(Profile.onboardingCases, id: \.self) { p in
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
                                        Image(systemName: "checkmark.circle.fill")
                                    }
                                }
                                .padding()
                                .liquidGlassInteractive()
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Скорость").font(.headline)
                        Label(JITManager.statusText,
                              systemImage: JITManager.isAvailable
                                ? "bolt.fill" : "tortoise.fill")
                            .font(.footnote)
                            .foregroundStyle(JITManager.isAvailable ? .green : .orange)
                        Text("JIT включается через SideStore/AltStore или StikDebug. Без него Linux работает, но медленнее.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .liquidGlass()

                    Button {
                        shown = false
                        Task { await vm.start() }
                    } label: {
                        Text("🚀 Запустить Linux")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(.borderedProminent)
                    .liquidGlassInteractive(cornerRadius: 20)

                    Button("Пропустить") { shown = false }
                        .tint(.secondary)
                        .frame(maxWidth: .infinity)
                }
                .padding()
            }
            .navigationTitle("Добро пожаловать")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
