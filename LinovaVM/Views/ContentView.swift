import SwiftUI
import TipKit
import UIKit

struct ContentView: View {
    @EnvironmentObject var vm: VMController
    @Environment(\.scenePhase) private var scenePhase
    @State private var input = ""
    @State private var showSettings = false
    @State private var showPalette = false
    @State private var showInbox = false
    @State private var showGuestFiles = false
    @State private var showLessons = false
    @State private var showMedia = false
    @State private var showAssistant = false
    @State private var focusMode = false
    @State private var fullscreen = false
    @AppStorage("onboardingShown") private var onboardingShown = false
    /// Simple screen by default: one button, plain words.
    /// Terminal, shell commands and CPU/RAM live under the
    /// hood, behind Settings -> "Для продвинутых".
    @AppStorage("advancedUI") private var advancedUI = false
    /// Bottom panel collapsed to a slim handle. Persisted:
    /// the panel covered a third of the guest on the first
    /// device frame (1.5.83 screenshot) with no way to hide
    /// it; now one tap/swipe folds it genie-style and the
    /// choice survives redraws and relaunch.
    @AppStorage("bottomPanelCollapsed")
    private var bottomPanelCollapsed = false
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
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
            .toolbar {
                if advancedUI {
                    toolbarItems
                } else if !focusMode && !fullscreen {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showSettings = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .tint(.indigo)
                        .accessibilityLabel("Настройки")
                    }
                }
            }
            .sheet(isPresented: $showOnboarding) {
                OnboardingView(shown: $showOnboarding)
                    .environmentObject(vm)
                    .onDisappear { onboardingShown = true }
            }
            .onChange(of: vm.fullscreenRequested) { _, want in
                if let want { fullscreen = want }
            }
            .onChange(of: scenePhase) { _, phase in
                vm.handleScenePhase(phase)
            }
            // Keyboard up: fold the panel so it never covers
            // the guest or fights the key row for the bottom
            // of the screen. The handle stays one tap away.
            .onReceive(NotificationCenter.default.publisher(
                for: UIResponder.keyboardWillShowNotification)) { _ in
                if !bottomPanelCollapsed {
                    withAnimation(panelAnimation) {
                        bottomPanelCollapsed = true
                    }
                }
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
            .sheet(isPresented: $showGuestFiles) {
                GuestFilesView().environmentObject(vm)
            }
            .sheet(isPresented: $showLessons) {
                LessonsView().environmentObject(vm)
            }
            .sheet(isPresented: $showMedia) {
                MediaLibraryView()
            }
            .sheet(isPresented: $showAssistant) {
                AssistantChatView()
                    .environmentObject(vm)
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
        if advancedUI {
            statusBar
            TipView(QuickMenuTip())
                .padding(.horizontal, 8)
        } else {
            simpleStatusBar
        }
    }
    ZStack {
        DisplayView(vm: vm, vnc: vm.vnc, focusMode: $focusMode,
                    fullscreen: $fullscreen)
        // 1.5.89 GUI-first: graphical loading screen covers
        // the guest console until a real XFCE desktop frame
        // is proven. tty1 is never the first visible screen;
        // terminal stays a technical fallback below.
        if vm.graphicalLoadingVisible {
            GraphicalLoadingView(vm: vm)
        }
    }
    .frame(maxHeight: .infinity)
    .ignoresSafeArea(fullscreen ? .all : [], edges: .all)
    if !focusMode && !fullscreen {
        if advancedUI {
            if !vm.graphicalLoadingVisible {
                TerminalView(store: vm.consoleStore)
                    .frame(height: 140)
            }
            if vm.state == .downloading {
                ProgressView(value: vm.downloadProgress)
                    .tint(.blue)
                    .padding(.horizontal)
            }
            quickCommands
            inputBar
        } else {
            simpleBottomBar
                .animation(panelAnimation,
                           value: bottomPanelCollapsed)
        }
    }
}
    }

    // MARK: - Simple screen (default): plain words, one
    // main button, a wrapping tile grid. No JIT/TCI/CPU/RAM,
    // no terminal, no shell commands — all under the hood.

    /// Error status with the human reason, not a bare
    /// "Ошибка": first line of lastError, capped with an
    /// ellipsis so the status bar never wraps or pushes
    /// the tunnel pill off screen. Full detail stays in
    /// the error overlay / CrashDoctor report. No
    /// tautology when the reason itself starts with
    /// "Ошибка".
    private var errorStatusText: String {
        let firstLine = vm.lastError
            .split(separator: "\n", maxSplits: 1)
            .first.map(String.init) ?? ""
        let reason = firstLine.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !reason.isEmpty else { return "Ошибка запуска" }
        let capped = reason.count > 48
            ? String(reason.prefix(47)) + "…"
            : reason
        return capped.hasPrefix("Ошибка")
            ? capped : "Ошибка · \(capped)"
    }

    private var simpleStatusText: String {
        let pct: Int = min(100, max(0, Int(
            (vm.state == .downloading
             ? vm.downloadProgress : vm.bootProgress) * 100)))
        switch vm.state {
        case .stopped: return "Готово к работе"
        case .error: return errorStatusText
        case .waitingJIT: return "Почти готово"
        case .downloading: return "Скачивание · \(pct)%"
        case .booting: return "Запуск Linux · \(pct)%"
        case .running:
            if vm.isShuttingDown { return "Linux выключается" }
            if vm.guestPaused { return "Linux на паузе" }
            return vm.bootProgress < 1
                ? "Запуск Linux · \(pct)%"
                : "Linux работает"
        }
    }
    /// Once a guest exists its engine is frozen: a TCI
    /// guest with a live tunnel is still slow, and a JIT
    /// guest whose tunnel blinked is still JIT. jitLive
    /// (tunnel/debugger availability) only speaks before
    /// launch, e.g. while waiting for JIT.
    private var fastMode: Bool {
        if vm.state == .running || vm.state == .booting {
            return vm.engineMode == .jit
        }
        return vm.jitLive
    }
    private var tunnelPill: some View {
        StatusPill(text: vm.tunnelLive.hasPrefix(LaunchConstants.tunnelPrefix)
                       ? "VPN"
                       : (vm.tunnelLive == "other-utun"
                          ? "Чужой VPN" : "Нет VPN"),
                   color: vm.tunnelLive.hasPrefix(LaunchConstants.tunnelPrefix)
                       ? .green
                       : (vm.tunnelLive == "other-utun"
                          ? .orange : .red))
    }

    @ViewBuilder private var speedPill: some View {
        if vm.state == .running || vm.state == .waitingJIT
            || vm.state == .booting {
            StatusPill(text: fastMode ? "Быстро" : "Медленно",
                       color: fastMode ? .green : .orange)
        }
    }

    private var simpleStatusBar: some View {
        // ViewThatFits: on a 320 pt phone the status line plus
        // two fixed-size pills used to clip. Wide phones keep
        // one row; narrow ones drop the pills under the text.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                simpleStatusCluster
                Spacer(minLength: 4)
                tunnelPill
                speedPill
            }
            VStack(alignment: .leading, spacing: 8) {
                simpleStatusCluster
                HStack(spacing: 8) {
                    tunnelPill
                    speedPill
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .animation(MacAnim.status, value: simpleStatusText)
    }

    private var simpleStatusCluster: some View {
        HStack(spacing: 10) {
            // Pulse only while something is in flight: a
            // repeat-forever animation during the whole
            // running session is pure GPU/battery cost.
            StatusDot(color: statusColor,
                      pulsing: vm.state == .booting
                          || vm.state == .downloading
                          || vm.state == .waitingJIT)
            VStack(alignment: .leading, spacing: 2) {
                Text(simpleStatusText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .layoutPriority(1)
                    .truncationMode(.tail)
                    .contentTransition(.numericText())
                if vm.installActive {
                    // Honest install progress: real guest
                    // stage, elapsed, last guest line,
                    // silence past 30 s. No fake percents.
                    Text(vm.installProgressText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
    }

    /// Primary action as ONE key-sized tile in the even
    /// grid (1.5.88): no giant full-width pill. Same
    /// 44 pt height and cell width as every other panel
    /// button, like Ctrl/Alt/Esc keys.
    @ViewBuilder private var simplePrimaryButton: some View {
        switch vm.state {
        case .stopped, .error:
            CompactTile(title: "Запуск", icon: "play.fill",
                        color: .green) {
                Task { await vm.start() }
            }
        case .running:
            CompactTile(title: vm.isShuttingDown
                            ? "Выкл…" : "Остановить",
                        icon: "stop.fill", color: .red) {
                vm.stop()
            }
            .disabled(!vm.canStopGuest)
            .opacity(vm.canStopGuest ? 1 : 0.45)
        case .downloading, .booting:
            CompactTile(title: vm.state == .downloading
                            ? "Скачивание" : "Запуск…",
                        icon: "hourglass", color: .blue) {}
                .disabled(true)
                .opacity(0.6)
        case .waitingJIT:
            // The card on screen already has Continue / Slow;
            // keep the grid even with a quiet placeholder.
            CompactTile(title: "Жду JIT", icon: "bolt.fill",
                        color: .orange) {}
                .disabled(true)
                .opacity(0.6)
        }
    }

    private var panelAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15)
            : .spring(response: 0.45, dampingFraction: 0.85)
    }

    /// Collapsible bottom panel: expanded = primary button +
    /// tiles with a visible fold handle; collapsed = one slim
    /// handle row that never covers the guest. Tap or swipe
    /// the handle either way (macOS genie feel: scale toward
    /// the bottom edge + fade, spring).
    @ViewBuilder private var simpleBottomBar: some View {
        if bottomPanelCollapsed {
            Button {
                withAnimation(panelAnimation) {
                    bottomPanelCollapsed = false
                }
            } label: {
                HStack(spacing: 8) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.5))
                        .frame(width: 36, height: 5)
                    Text("Панель")
                        .font(.footnote.weight(.semibold))
                    Image(systemName: "chevron.up")
                        .font(.footnote.weight(.bold))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .liquidGlass(cornerRadius: 18)
            .overlay(alignment: .trailing) {
                Button {
                    withAnimation(panelAnimation) {
                        fullscreen = true
                    }
                } label: {
                    Image(systemName:
                        "arrow.up.left.and.arrow.down.right")
                        .font(.footnote.weight(.bold))
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Полноэкранный режим")
                .padding(.trailing, 6)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .accessibilityLabel("Показать панель")
            .gesture(DragGesture(minimumDistance: 12)
                .onEnded { value in
                    if value.translation.height < -16 {
                        withAnimation(panelAnimation) {
                            bottomPanelCollapsed = false
                        }
                    }
                })
            .transition(.move(edge: .bottom)
                .combined(with: .opacity))
        } else {
            VStack(spacing: 6) {
                // Slim fold handle: one tap or swipe down.
                Button {
                    withAnimation(panelAnimation) {
                        bottomPanelCollapsed = true
                    }
                } label: {
                    HStack(spacing: 8) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.5))
                            .frame(width: 36, height: 5)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.bold))
                        Spacer()
                        Text("Свернуть")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 22)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Свернуть панель")
                .gesture(DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        if value.translation.height > 16 {
                            withAnimation(panelAnimation) {
                                bottomPanelCollapsed = true
                            }
                        }
                    })
                // Even key shelf (1.5.88): 4 columns x 2 rows,
                // EVERY button one cell, 44 pt tall like the
                // Ctrl/Alt/Esc keys, distributed across the
                // full width. No giant primary pill, no
                // giant tiles eating the guest.
                LazyVGrid(columns: Array(
                    repeating: GridItem(.flexible(), spacing: 6),
                    count: 4), spacing: 6) {
                    simplePrimaryButton
                    CompactTile(
                        title: "Экран",
                        icon: "arrow.up.left.and.arrow.down.right",
                        color: .indigo) {
                        withAnimation(panelAnimation) {
                            fullscreen = true
                        }
                    }
                    CompactTile(title: "Linux", icon: "folder.fill",
                                color: .green) { showGuestFiles = true }
                    CompactTile(title: "Файлы",
                                icon: "tray.and.arrow.down",
                                color: .blue) { showInbox = true }
                    CompactTile(title: "Уроки",
                                icon: "graduationcap.fill",
                                color: .purple) { showLessons = true }
                    CompactTile(title: "Медиа", icon: "film.stack.fill",
                                color: .pink) { showMedia = true }
                    CompactTile(title: "ИИ", icon: "sparkles",
                                color: .purple) { showAssistant = true }
                    CompactTile(title: "Настройки",
                                icon: "gearshape.fill",
                                color: .gray) { showSettings = true }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 8)
            .liquidGlass(cornerRadius: 20)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
            .transition(.scale(scale: 0.96, anchor: .bottom)
                .combined(with: .move(edge: .bottom))
                .combined(with: .opacity))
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
    }
    if vm.state == .waitingJIT {
        // Own item: two buttons inside one ToolbarItem stacked
        // or clipped on a phone toolbar.
        ToolbarItem(placement: .topBarLeading) {
            Button {
                Task { await vm.startWithoutJIT() }
            } label: {
                Label("Без JIT", systemImage: "tortoise.fill")
            }
            .tint(.orange)
            .accessibilityLabel("Без JIT, медленно")
        }
    }
    ToolbarItem(placement: .topBarTrailing) {
        // Icon-only: six text labels plus Start overflowed a
        // portrait toolbar and clipped the last buttons out
        // of reach. VoiceOver still gets the full names.
        HStack(spacing: 14) {
            Button {
                vm.stop()
            } label: {
                Image(systemName: "stop.fill")
            }
            .tint(.red)
            .disabled(!vm.canStopGuest)
            .accessibilityLabel(vm.isShuttingDown
                                ? "Выключается" : "Стоп")
            Button {
                showGuestFiles = true
            } label: {
                Image(systemName: "folder.fill")
            }
            .tint(.green)
            .accessibilityLabel("Файлы Linux")
            Button {
                showInbox = true
            } label: {
                Image(systemName: "tray.and.arrow.down")
            }
            .tint(.blue)
            .accessibilityLabel("Инбокс")
            Button {
                showLessons = true
            } label: {
                Image(systemName: "graduationcap")
            }
            .tint(.purple)
            .accessibilityLabel("Уроки")
            Button {
                showMedia = true
            } label: {
                Image(systemName: "film.stack")
            }
            .tint(.pink)
            .accessibilityLabel("Медиа")
            Button {
                showPalette = true
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .tint(.teal)
            .accessibilityLabel("Команды")
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
            }
            .tint(.indigo)
            .accessibilityLabel("Настройки")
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
        case .error: return errorStatusText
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
        VStack(spacing: 0) {
        HStack {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
                .shadow(color: statusColor.opacity(0.6), radius: 4)
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button {
                showAssistant = true
            } label: {
                Label("ИИ", systemImage: "sparkles")
                    .font(.footnote.weight(.bold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.purple)
            .accessibilityLabel("Спросить ИИ-помощника")
            Spacer()
            if vm.state == .waitingJIT || vm.state == .running {
                StatusPill(text: vm.state == .running
                               ? vm.engineMode.label
                               : (vm.jitLive ? "⚡ JIT" : "без JIT → TCI"),
                           color: fastMode ? .green : .orange)
            }
            Text(vm.runningProfileText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .liquidGlass(cornerRadius: 0)
        if vm.installActive {
            Text(vm.installProgressText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, 4)
        }
        }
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
                        // poweroff goes through the stop door
                        // (wakes a paused guest); everything
                        // else needs the command door open.
                        .disabled(cmd == "poweroff"
                                  ? !vm.canStopGuest
                                  : !vm.guestAcceptsCommands)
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
                .disabled(!vm.guestAcceptsCommands)
            TextField("Команда…", text: $input)
                .font(.system(.body, design: .monospaced))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($inputFocused)
                .onSubmit(send)
            Button("⏎", action: send)
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!vm.guestAcceptsCommands)
                .accessibilityLabel("Отправить команду")
        }
        .padding(8)
        .liquidGlass(cornerRadius: 0)
    }

    private func send() {
        // Keep the typed line while Linux is stopped instead
        // of clearing it into a send() that drops it.
        guard vm.state == .running else { return }
        // Paused/shutting-down refusal also drops the line:
        // clear the field only when the guest door took it,
        // so the typed command survives to retry.
        if vm.send(input) { input = "" }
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
    private final class ScrollBox { var last = Date.distantPast }
    @State private var scrollBox = ScrollBox()

    /// Layout cost grows with the whole 16k history on every
    /// 200 ms flush, for a 140 pt window. Show the tail only;
    /// the store keeps the full buffer.
    private var displayText: String {
        if store.text.isEmpty {
            return "Alpine Linux, готовый к работе.\nНажми «Запуск» — ядро и initramfs скачаются сами.\n"
        }
        if store.text.count <= 6_000 { return store.text }
        let tail = String(store.text.suffix(6_000))
        if let nl = tail.firstIndex(of: "\n") {
            return String(tail[tail.index(after: nl)...])
        }
        return tail
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(displayText)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id("bottom")
                    .padding(8)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { _ in scrollBox.last = Date() }
            )
            .onChange(of: store.text) { _, _ in
                if Date().timeIntervalSince(scrollBox.last) > 6 {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .background(Color(.secondarySystemBackground))
        }
    }
}

/// Key-sized shelf button: same height class as the
/// keyboard-strip keys (Ctrl/Alt/Esc), even grid, icon
/// over a one-line caption. Replaces giant tiles.
struct CompactTile: View {
    let title: String
    let icon: String
    let color: Color
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(color)
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .liquidGlassTinted(color, cornerRadius: 12)
        }
        .buttonStyle(FunPressStyle())
        .accessibilityLabel(title)
    }
}


/// Graphical loading screen (1.5.89): shown immediately at
/// launch instead of the tty1 console. Honest by design —
/// it says «загрузка», shows real boot milestones and the
/// XFCE install heartbeat, and lifts only on a proven
/// desktop frame. It never poses as the desktop itself.
struct GraphicalLoadingView: View {
    @ObservedObject var vm: VMController
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.08, blue: 0.16),
                         Color(red: 0.10, green: 0.20, blue: 0.38)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 14) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 52))
                    .foregroundStyle(.white)
                Text("LinovaVM")
                    .font(.title.bold())
                    .foregroundStyle(.white)
                Text("Загрузка графического Linux")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.9))
                ProgressView(value: vm.bootProgress)
                    .tint(.cyan)
                    .frame(maxWidth: 320)
                if !vm.bootStageText.isEmpty {
                    Text(vm.bootStageText)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                }
                if vm.installActive {
                    Text(vm.installProgressText)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                } else if !vm.bootStatus.isEmpty {
                    Text(vm.bootStatus)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                }
                Text("Рабочий стол XFCE появится сам")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.6))
                Button {
                    vm.revealConsoleDuringBoot()
                } label: {
                    Text("Показать консоль")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 160, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .accessibilityLabel("Показать консоль")
                .accessibilityHint("Если рабочий стол не появляется, открыть текстовый экран Linux")
            }
            .padding(24)
        }
    }
}
