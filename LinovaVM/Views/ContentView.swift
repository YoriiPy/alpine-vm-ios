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
            mainColumn
            .background(Color(.systemBackground))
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
            .toolbar { toolbarItems }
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


    @ViewBuilder private var mainColumn: some View {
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
                .tint(.blue)
                .padding(.horizontal)
        }
        quickCommands
        inputBar
    }
}
    }
    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
    ToolbarItem(placement: .topBarLeading) {
        Button {
            Task { await vm.start() }
        } label: {
            Label(vm.state == .waitingJIT ? "Продолжить" : "Запуск",
                  systemImage: vm.state == .waitingJIT
                      ? "bolt.fill" : "play.fill")
        }
        .tint(.green)
        .fontWeight(.semibold)
        .disabled(vm.state == .running || vm.state == .booting || vm.state == .downloading)
        if vm.state == .waitingJIT {
            Button {
                Task { await vm.startWithoutJIT() }
            } label: {
                Label("Без JIT (медленно)", systemImage: "tortoise.fill")
            }
            .tint(.orange)
        }
    }
    ToolbarItem(placement: .topBarTrailing) {
        HStack {
            Button {
                vm.stop()
            } label: {
                Label("Стоп", systemImage: "stop.fill")
            }
            .tint(.red)
            .disabled(vm.state != .running)
            Button {
                showInbox = true
            } label: {
                Label("Инбокс", systemImage: "tray.and.arrow.down")
            }
            .tint(.blue)
            Button {
                showLessons = true
            } label: {
                Label("Уроки", systemImage: "graduationcap")
            }
            .tint(.purple)
            Button {
                showMedia = true
            } label: {
                Label("Медиа", systemImage: "film.stack")
            }
            .tint(.pink)
            Button {
                showPalette = true
            } label: {
                Label("Команды", systemImage: "magnifyingglass")
            }
            .tint(.teal)
            Button {
                showSettings = true
            } label: {
                Label("Настройки", systemImage: "gearshape")
            }
            .tint(.indigo)
        }
    }
    }
    /// Honest status: no "Остановлена · без JIT" next to a
    /// spinner, and "Работает" only once boot milestones are
    /// done — before that it is launch with a real percent.
    private var statusText: String {
        let pct: Int = min(100, max(0, Int(
            (vm.state == .downloading
             ? vm.downloadProgress : vm.bootProgress) * 100)))
        switch vm.state {
        case .stopped: return "Остановлена"
        case .error: return "Ошибка"
        case .waitingJIT: return "Ожидание JIT · образ готов"
        case .downloading: return "Скачивание образа · \(pct)%"
        case .booting: return "Запуск Linux · \(pct)%"
        case .running:
            if vm.bootProgress < 1 {
                return "Запуск Linux · \(pct)% · \(vm.engineMode.label)"
            }
            return "Работает · \(vm.engineMode.label)"
        }
    }
    private var statusColor: Color {
        switch vm.state {
        case .running: return vm.bootProgress >= 1 ? .green : .blue
        case .booting, .downloading: return .blue
        case .waitingJIT: return .orange
        case .error: return .red
        case .stopped: return .gray
        }
    }
    private var statusBar: some View {
        HStack {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
                .shadow(color: statusColor.opacity(0.6), radius: 4)
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.primary)
            Spacer()
            if vm.state == .waitingJIT || vm.state == .running {
                StatusPill(text: vm.state == .running
                               ? vm.engineMode.label
                               : (vm.jitLive ? "⚡ JIT" : "без JIT → TCI"),
                           color: vm.jitLive || vm.engineMode == .jit
                               ? .green : .orange)
            }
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
                        .tint(quickTint(cmd))
                        .disabled(vm.state != .running)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .liquidGlass(cornerRadius: 0)
    }

    private func quickTint(_ cmd: String) -> Color {
        if cmd == "poweroff" { return .red }
        if cmd.hasPrefix("Первая") { return .green }
        if cmd.hasPrefix("Вставить") { return .blue }
        return .secondary
    }
    private var inputBar: some View {
        HStack(spacing: 8) {
            Button("Ctrl+C") { vm.sendControlC() }
                .font(.footnote.monospaced())
                .buttonStyle(.bordered)
                .tint(.orange)
            TextField("Команда…", text: $input)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($inputFocused)
                .onSubmit(send)
            Button("⏎", action: send)
                .buttonStyle(.borderedProminent)
                .tint(.green)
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
    /// Last time the user scrolled the terminal by hand. Auto-
    /// scroll used to yank the view to the bottom on every console
    /// flush (5-10x/sec during boot), fighting the user's finger —
    /// felt as freezes while scrolling. Pause it for 6 s after a
    /// manual scroll; it resumes on its own.
    @State private var lastManualScroll = Date.distantPast

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(store.text.isEmpty
                     ? "Alpine Linux, готовый к работе.\nНажми «Запуск» — ядро и initramfs скачаются сами.\n"
                     : store.text)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id("bottom")
                    .padding(8)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { _ in lastManualScroll = Date() }
            )
            .onChange(of: store.text) { _, _ in
                if Date().timeIntervalSince(lastManualScroll) > 6 {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .background(Color(.secondarySystemBackground))
        }
    }
}
