import SwiftUI
import TipKit

struct ContentView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.scenePhase) private var scenePhase
    @State private var input = ""
    @State private var showSettings = false
    @State private var showPalette = false
    @State private var showInbox = false
    @State private var showLessons = false
    @State private var showMedia = false
    @State private var focusMode = false
    @State private var fullscreen = false
    @AppStorage("onboardingShown") private var onboardingShown = false
    @State private var showOnboarding = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !focusMode && !fullscreen {
                    statusBar
                    TipView(QuickMenuTip())
                        .padding(.horizontal, 8)
                }
                DisplayView(vm: vm, vnc: vm.vnc, focusMode: $focusMode,
                            fullscreen: $fullscreen)
                    .frame(maxHeight: .infinity)
                    .ignoresSafeArea(fullscreen ? .all : [], edges: .all)
                if !focusMode && !fullscreen {
                    TerminalView(store: vm.consoleStore)
                        .frame(height: 140)
                    if vm.state == .downloading {
                        ProgressView(value: vm.downloadProgress)
                            .padding(.horizontal)
                    }
                    quickCommands
                    inputBar
                }
            }
            .background(Color.black)
            .navigationTitle(focusMode || fullscreen ? "" : "LinovaVM")
            .toolbar(focusMode || fullscreen ? .hidden : .automatic, for: .navigationBar)
            // True fullscreen: no status bar, home indicator only
            // after a system swipe; top-edge gesture is deferred
            // to the app first (reveals chrome), second swipe is
            // iOS's own — the user is never trapped.
            .statusBarHidden(fullscreen)
            .persistentSystemOverlays(fullscreen ? .hidden : .automatic)
            .defersSystemGestures(on: fullscreen ? .top : [])
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await vm.start() }
                    } label: {
                        Label("Запуск", systemImage: "play.fill")
                    }
                    .disabled(vm.state == .running || vm.state == .booting || vm.state == .downloading)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        Button {
                            vm.stop()
                        } label: {
                            Label("Стоп", systemImage: "stop.fill")
                        }
                        .disabled(vm.state != .running)
                        Button {
                            showInbox = true
                        } label: {
                            Label("Инбокс", systemImage: "tray.and.arrow.down")
                        }
                        Button {
                            showLessons = true
                        } label: {
                            Label("Уроки", systemImage: "graduationcap")
                        }
                        Button {
                            showMedia = true
                        } label: {
                            Label("Медиа", systemImage: "film.stack")
                        }
                        Button {
                            showPalette = true
                        } label: {
                            Label("Команды", systemImage: "magnifyingglass")
                        }
                        Button {
                            showSettings = true
                        } label: {
                            Label("Настройки", systemImage: "gearshape")
                        }
                    }
                }
            }
            .sheet(isPresented: $showOnboarding) {
                OnboardingView(shown: $showOnboarding)
                    .environmentObject(vm)
                    .onDisappear { onboardingShown = true }
            }
            .onChange(of: scenePhase) { _, phase in
                vm.handleScenePhase(active: phase == .active)
            }
            .onAppear {
                if !onboardingShown { showOnboarding = true }
                if vm.config.fullscreenDefault { fullscreen = true }
            }
            .sheet(isPresented: $showPalette) {
                CommandPaletteView()
                    .environmentObject(vm)
            }
            .sheet(isPresented: $showInbox) {
                InboxView().environmentObject(vm)
            }
            .sheet(isPresented: $showLessons) {
                LessonsView().environmentObject(vm)
            }
            .sheet(isPresented: $showMedia) {
                MediaLibraryView()
            }
            .alert("Ghost-сессия завершена", isPresented: $vm.ghostRollbackPending) {
                Button("Откатить изменения", role: .destructive) {
                    Task { await vm.ghostRollback() }
                }
                Button("Оставить изменения") { vm.ghostDiscard() }
            } message: {
                Text("Диск был сохранён перед запуском. Откатить всё, что изменилось за сессию?")
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    .environmentObject(vm)
            }
        }
    }

    private var statusBar: some View {
        HStack {
            Circle()
                .fill(vm.state == .running ? Color.green : Color.gray)
                .frame(width: 10, height: 10)
            Text(vm.state.rawValue + (JITManager.isAvailable ? " · JIT" : " · без JIT"))
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(vm.config.profileDisplayName) · \(vm.config.cpuCores) CPU · \(vm.config.memoryMB) МБ")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .liquidGlass(cornerRadius: 0)
    }

    private var quickCommands: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(["Первая установка XFCE", "Вставить из буфера", "apk update",
                         "df -h", "free -m", "LBU_BACKUPDIR=/media/vda1 lbu commit -d", "poweroff"], id: \.self) { cmd in
                    Button(cmd) {
                        if cmd == "Вставить из буфера" { vm.vnc.sendClipboard() }
                        else if cmd == "Первая установка XFCE" { vm.runFirstSetup() }
                        else { vm.send(cmd) }
                    }
                        .font(.footnote.monospaced())
                        .buttonStyle(.bordered)
                        .disabled(vm.state != .running)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .liquidGlass(cornerRadius: 0)
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Button("Ctrl+C") { vm.sendControlC() }
                .font(.footnote.monospaced())
                .buttonStyle(.bordered)
            TextField("Команда…", text: $input)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($inputFocused)
                .onSubmit(send)
            Button("⏎", action: send)
                .buttonStyle(.borderedProminent)
        }
        .padding(8)
        .liquidGlass(cornerRadius: 0)
    }

    private func send() {
        let line = input
        input = ""
        vm.send(line)
    }
}


/// Terminal log view. Observes only the console store, so serial
/// output (coalesced to 10 flushes/sec) never redraws the display
/// or status bar.
struct TerminalView: View {
    @ObservedObject var store: ConsoleStore

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(store.text.isEmpty
                     ? "Alpine Linux, готовый к работе.\nНажми «Запуск» — ядро и initramfs скачаются сами.\n"
                     : store.text)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .id("bottom")
                    .padding(8)
            }
            .onChange(of: store.text) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }
}
