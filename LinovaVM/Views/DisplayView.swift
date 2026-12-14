import SwiftUI
import UIKit
import CoreImage

/// The graphical Linux screen. Touch acts as an absolute pointer
/// (usb-tablet in the guest), tap is a left click, long press is a
/// right click; hardware/software keyboard input is forwarded as
/// VNC key events through the hidden text field.
enum MouseMode: String, CaseIterable {
    case touch = "Касание"
    case trackpad = "Трекпад"
}

/// Drag indicator state isolated from DisplayView: as @State
/// on the parent, every drag sample (60/s) rebuilt the whole
/// screen — chrome, key row, pad overlay. Only this tiny
/// view observes the model now.
@MainActor
final class DragIndicatorModel: ObservableObject {
    @Published var pos: CGPoint?
}

struct DragIndicatorView: View {
    @ObservedObject var model: DragIndicatorModel
    var body: some View {
        if let pos = model.pos {
            Circle()
                .fill(Color.blue.opacity(0.5))
                .frame(width: 28, height: 28)
                .position(pos)
                .allowsHitTesting(false)
        }
    }
}

/// Pinch zoom state isolated like the drag indicator: only
/// the screen wrapper observes it, pinch samples do not
/// rebuild chrome/key row. Scale 1 = whole guest visible.
@MainActor
final class ZoomModel: ObservableObject {
    @Published var scale: CGFloat = 1
    @Published var offset: CGSize = .zero
    var baseScale: CGFloat = 1
    var baseOffset: CGSize = .zero
    func reset() { scale = 1; offset = .zero; baseScale = 1; baseOffset = .zero }
}

private struct ZoomedScreen<Content: View>: View {
    @ObservedObject var zoom: ZoomModel
    @ViewBuilder var content: Content
    var body: some View {
        content.scaleEffect(zoom.scale).offset(zoom.offset)
    }
}

/// Phone gestures SwiftUI cannot express: pinch zoom and
/// two-finger scroll/pan. Recognizers attach to the superview
/// and never cancel touches, so the one-finger drag/click
/// path is untouched. The overlay itself is hit-test blind.
private struct PhoneGestures: UIViewRepresentable {
    var onPinch: (CGFloat, CGPoint, UIGestureRecognizer.State) -> Void
    var onTwoFingerPan: (CGPoint, CGPoint, UIGestureRecognizer.State) -> Void

    final class HostView: UIView {
        var pinch: UIPinchGestureRecognizer?
        var pan: UIPanGestureRecognizer?
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            guard let sup = superview, pinch == nil else { return }
            // Coordinator is reached through the recognizers'
            // target set in makeUIView via associated closure box.
            if let box = objc_getAssociatedObject(self, &HostView.boxKey) as? Box {
                let p = UIPinchGestureRecognizer(target: box, action: #selector(Box.handlePinch(_:)))
                p.cancelsTouchesInView = false
                p.delegate = box
                sup.addGestureRecognizer(p); pinch = p
                let t = UIPanGestureRecognizer(target: box, action: #selector(Box.handlePan(_:)))
                t.minimumNumberOfTouches = 2
                t.maximumNumberOfTouches = 2
                t.cancelsTouchesInView = false
                t.delegate = box
                sup.addGestureRecognizer(t); pan = t
            }
        }
        override func willMove(toSuperview newSuperview: UIView?) {
            if newSuperview == nil {
                if let pinch { superview?.removeGestureRecognizer(pinch) }
                if let pan { superview?.removeGestureRecognizer(pan) }
                pinch = nil; pan = nil
            }
            super.willMove(toSuperview: newSuperview)
        }
        static var boxKey: UInt8 = 0
    }

    final class Box: NSObject, UIGestureRecognizerDelegate {
        var onPinch: (CGFloat, CGPoint, UIGestureRecognizer.State) -> Void = { _, _, _ in }
        var onTwoFingerPan: (CGPoint, CGPoint, UIGestureRecognizer.State) -> Void = { _, _, _ in }
        @objc func handlePinch(_ g: UIPinchGestureRecognizer) {
            onPinch(g.scale, g.location(in: g.view), g.state)
        }
        @objc func handlePan(_ g: UIPanGestureRecognizer) {
            onTwoFingerPan(g.translation(in: g.view),
                           g.location(in: g.view), g.state)
        }
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    func makeUIView(context: Context) -> HostView {
        let v = HostView()
        v.backgroundColor = .clear
        objc_setAssociatedObject(v, &HostView.boxKey, context.coordinator,
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return v
    }
    func updateUIView(_ v: HostView, context: Context) {
        context.coordinator.onPinch = onPinch
        context.coordinator.onTwoFingerPan = onTwoFingerPan
    }
    func makeCoordinator() -> Box { Box() }
}

struct DisplayView: View {
    /// Plain reference, NOT @EnvironmentObject/@ObservedObject:
    /// observing the whole VMController redrew the display on every
    /// console/state change. Only VNC frame changes redraw it now.
    let vm: VMController
    @ObservedObject var vnc: VNCClient
    /// STEAL (Safari focus): screen only, no panels.
    @Binding var focusMode: Bool
    /// True fullscreen: guest fills the whole display, no bars,
    /// no toolbar/status bar; chrome returns on a top-edge swipe.
    @Binding var fullscreen: Bool
    @AppStorage("mouseMode") private var mouseModeRaw = MouseMode.touch.rawValue
    /// STEAL (ShadowPlay): Instant Replay rolling buffer.
    /// Off by default — it is a permanent screen recording
    /// while on, so the user switches it on knowingly.
    @StateObject private var replay = InstantReplay()
    @AppStorage("instantReplayEnabled") private var replayEnabled = false
    @AppStorage("instantReplaySeconds") private var replaySeconds = 15
    /// Opt-in: save the clip automatically when the guest
    /// crashes. Needs the buffer on — enabling it here
    /// switches the buffer on too, never silently.
    @AppStorage("instantReplayAutoClip") private var replayAutoClip = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var showQuickMenu = false
    @State private var chromeVisible = false
    @State private var chromeHideTask: Task<Void, Never>?
    @State private var resizeTask: Task<Void, Never>?
    @State private var lastSize = CGSize.zero
    @State private var gamepadMode = false
    /// Physical gamepad: neon connect celebration + guest input.
    @StateObject private var gamepad = GamepadMonitor()
    @State private var showNeonConnect = false
    @State private var neonTask: Task<Void, Never>?
    /// Selected gamepad skin (PadSkin.builtins id). Also written
    /// by GuestShortcut launch, so a game shortcut brings its pad.
    @AppStorage("padSkinId") private var padSkinId = "wasd"
    @AppStorage("padAutoHideTouch")
    private var padAutoHideTouch = true
    /// Right stick of a physical pad: mouse (R3 = click) or
    /// arrow keys. GamepadMonitor reads the same default.
    @AppStorage("padRightStickMouse")
    private var padRightStickMouse = true
    /// Pointer bookkeeping in a plain box, NOT @State: writing
    /// @State 60x/s during a drag rebuilt the whole DisplayView
    /// (chrome, key row, keyboard field) per sample. Only the
    /// drag indicator is visual state.
    private final class PointerBox {
        var cursor = CGPoint(x: 640, y: 400)
        var lastSent = Date.distantPast
        var lastPos = CGPoint(x: -100, y: -100)
        /// RFB button mask held by the physical pad (R3).
        /// Touch paths OR it in / restore it, so a finger tap
        /// cannot drop a pad-held drag (and vice versa).
        var padButtons: UInt8 = 0
    }
    @State private var pointer = PointerBox()
    @StateObject private var dragIndicator = DragIndicatorModel()
    @StateObject private var zoom = ZoomModel()
    /// Sticky modifiers for the phone keyboard: tap Ctrl/Alt,
    /// then a letter — like a real keyboard, no chord needed.
    @State private var ctrlSticky = false
    @State private var altSticky = false
    private final class ScrollBox { var lastY: CGFloat = 0; var carry: CGFloat = 0 }
    @State private var scrollBox = ScrollBox()
    private var mouseMode: MouseMode { MouseMode(rawValue: mouseModeRaw) ?? .touch }
    /// Sentinel seeded in the hidden keyboard field: on an
    /// empty field iOS backspace deletes nothing and fires no
    /// onChange, so the guest never saw it. A zero-width space
    /// is always there to delete; each deletion is forwarded
    /// as BackSpace and the sentinel is re-seeded. It is never
    /// sent to the guest (the diff below excludes it).
    private static let keyboardSentinel = "\u{200B}"
    @State private var keyboardText = DisplayView.keyboardSentinel
    @State private var suppressKeyboardChange = false
    @FocusState private var keyboardFocused: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                screenLayer(geo)
                // Physical pad connected: touch skin auto-hides
                // (Dolphin pattern), its onDisappear releases
                // held keys; returns when the pad disconnects.
                if gamepadMode && vnc.connected && !vm.guestPaused
                    && !(padAutoHideTouch && gamepad.hasUsablePad) {
                    // Identity includes skin and foreground state:
                    // switching either recreates the overlay and
                    // its onDisappear releases every held key.
                    PadOverlayView(skin: PadSkinStore.resolve(id: padSkinId),
                                   vnc: vnc,
                                   noteInput: { vm.noteInput() },
                                   onClose: {
                                       withAnimation(.spring(
                                           response: 0.4,
                                           dampingFraction: 0.85)) {
                                           gamepadMode = false
                                       }
                                   })
                        .id(padSkinId + (scenePhase == .active ? "-fg" : "-bg"))
                }
                if vnc.connected {
                    BootProgressBadge(vm: vm)
                }
                chromeLayer
                    .environment(\.colorScheme, .dark)
                if fullscreen && !showQuickMenu {
                    // One tap back to the panels: always
                    // visible shelf button, bottom-right,
                    // key-sized, never covering the guest
                    // centre. Mac-style spring on exit.
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Spacer()
                            // Fullscreen keyboard is ONE button
                            // (1.5.88): tap opens the keyboard,
                            // tap again hides it. Always
                            // visible, key-sized, next to the
                            // panels button.
                            Button {
                                withAnimation(.spring(
                                    response: 0.4,
                                    dampingFraction: 0.85)) {
                                    keyboardFocused.toggle()
                                }
                            } label: {
                                Image(systemName: keyboardFocused
                                      ? "keyboard.chevron.compact.down"
                                      : "keyboard")
                                    .font(.footnote.weight(.bold))
                                    .frame(width: 44, height: 44)
                            }
                            .liquidGlassInteractive(cornerRadius: 14)
                            .accessibilityLabel(keyboardFocused
                                ? "Убрать клавиатуру"
                                : "Показать клавиатуру")
                            Button {
                                withAnimation(.spring(
                                    response: 0.45,
                                    dampingFraction: 0.85)) {
                                    fullscreen = false
                                }
                            } label: {
                                Image(systemName:
                                    "rectangle.bottomthird.inset.filled")
                                    .font(.footnote.weight(.bold))
                                    .frame(width: 44, height: 44)
                            }
                            .liquidGlassInteractive(cornerRadius: 14)
                            .accessibilityLabel("Показать панельки")
                        }
                        .padding(12)
                    }
                    .transition(.scale(scale: 0.8)
                        .combined(with: .opacity))
                }
                edgeStrip
                focusExit
                keyboardField
                DragIndicatorView(model: dragIndicator)
                if vnc.connected {
                    PhoneGestures(
                        onPinch: { scale, _, state in
                            // Why: a broken pinch can deliver NaN/inf.
                            // min/max do not sanitize NaN, and Int(NaN)
                            // in guestPoint traps the process.
                            guard scale.isFinite, scale > 0 else { return }
                            if state == .began {
                                zoom.baseScale = zoom.scale.isFinite ? zoom.scale : 1
                                zoom.baseOffset = zoom.offset
                            }
                            let next = zoom.baseScale * scale
                            guard next.isFinite else { return }
                            zoom.scale = min(max(next, 1), 3.5)
                            if zoom.scale <= 1.01 { zoom.offset = .zero }
                        },
                        onTwoFingerPan: { translation, location, state in
                            handleTwoFingerPan(translation, location, state, in: geo.size)
                        })
                        .frame(width: geo.size.width, height: geo.size.height)
                        .allowsHitTesting(false)
                }
                if replay.isBuffering {
                    // Honest recording indicator, always visible
                    // while the rolling buffer runs.
                    VStack {
                        HStack {
                            Circle().fill(Color.red)
                                .frame(width: 10, height: 10)
                            Text("15 с").font(.caption2).foregroundStyle(.white)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(10)
                    .allowsHitTesting(false)
                }
                if showQuickMenu {
                    quickMenu(in: geo.size)
                        .environment(\.colorScheme, .dark)
                        .transition(.scale(scale: 0.85)
                            .combined(with: .opacity))
                }
                if showNeonConnect, let name = gamepad.connectedName {
                    NeonConnectView(name: name)
                        .onTapGesture { showNeonConnect = false }
                        .transition(.scale(scale: 0.7)
                            .combined(with: .opacity))
                }
                Color.clear
                    .allowsHitTesting(false)
                    .onAppear {
                        mouseModeRaw = vm.config.mouseMode.rawValue
                    }
            }
            .onAppear {
                lastSize = geo.size
                if fullscreen { vm.enterFullscreen(viewSize: geo.size) }
            }
            .onChange(of: geo.size) { _, size in
                // Rotation while fullscreen: guest aspect follows
                // the display. Debounced: onChange fires for every
                // intermediate animation size, and each one used to
                // spam an xrandr modeline into the guest.
                lastSize = size
                guard fullscreen else { return }
                resizeTask?.cancel()
                resizeTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled else { return }
                    vm.enterFullscreen(viewSize: size)
                }
            }
            .onChange(of: fullscreen) { _, on in
                if on {
                    chromeVisible = false
                    vm.enterFullscreen(viewSize: lastSize)
                } else {
                    chromeHideTask?.cancel()
                    chromeVisible = false
                    vm.exitFullscreen()
                }
            }
            .onChange(of: vnc.connected) { _, connected in
                // Fullscreen-from-launch: X session may not have
                // existed at enter time — retry once connected.
                if connected && fullscreen {
                    vm.enterFullscreen(viewSize: lastSize, force: true)
                }
            }
            .onChange(of: showQuickMenu) { _, shown in
                if shown { gamepad.refreshBattery() }
                if !shown && fullscreen { showChrome() }
            }
            // Instant Replay buffer lives only over a live guest
            // in the foreground; backgrounding empties it and the
            // next start begins from zero, like ShadowPlay.
            .onChange(of: replayEnabled) { _, _ in syncReplay() }
            .onChange(of: vnc.connected) { _, _ in syncReplay() }
            .onChange(of: scenePhase) { _, _ in syncReplay() }
            .onChange(of: replay.failureCount) { _, _ in
                replayEnabled = false
            }
            .onAppear {
                syncReplay()
                gamepad.start(
                    onKey: { vnc.key($0, down: $1) },
                    onMouseMove: { dx, dy in
                        guard vnc.connected,
                              vnc.guestWidth > 0,
                              vnc.guestHeight > 0 else { return }
                        pointer.cursor = CGPoint(
                            x: min(max(pointer.cursor.x
                                       + CGFloat(dx), 0),
                                   CGFloat(vnc.guestWidth - 1)),
                            y: min(max(pointer.cursor.y
                                       + CGFloat(dy), 0),
                                   CGFloat(vnc.guestHeight - 1)))
                        vnc.pointer(
                            x: Int(pointer.cursor.x),
                            y: Int(pointer.cursor.y),
                            buttons: pointer.padButtons)
                    },
                    onMouseButton: { button, down in
                        pointer.padButtons = down
                            ? pointer.padButtons | button
                            : pointer.padButtons & ~button
                        guard vnc.connected,
                              vnc.guestWidth > 0 else { return }
                        vnc.pointer(
                            x: Int(min(max(pointer.cursor.x, 0),
                                       CGFloat(vnc.guestWidth - 1))),
                            y: Int(min(max(pointer.cursor.y, 0),
                                       CGFloat(max(vnc.guestHeight - 1, 0)))),
                            buttons: pointer.padButtons)
                        vm.noteInput()
                    },
                    noteInput: { vm.noteInput() })
            }
            .onChange(of: gamepad.connectEvent) { _, _ in
                withAnimation(.spring(response: 0.5,
                                      dampingFraction: 0.6)) {
                    showNeonConnect = true
                }
                neonTask?.cancel()
                neonTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_600_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.4)) {
                        showNeonConnect = false
                    }
                }
            }
        }
    }


    @ViewBuilder private func screenLayer(_ geo: GeometryProxy) -> some View {
    if vnc.connected {
        // Metal presentation: GPU scaling, no CGImage
        // copy and no SwiftUI redraw per frame.
        ZoomedScreen(zoom: zoom) {
            MetalDisplayView(vnc: vnc,
                             integerScaling: vm.config.integerScaling && !fullscreen,
                             fillScreen: fullscreen)
                .frame(width: geo.size.width, height: geo.size.height)
        }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .gesture(dragGesture(in: geo.size))
            .onTapGesture(count: 2) {
                // Double tap: zoom to 2x like a phone photo,
                // double tap again back to the whole desktop.
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                    if zoom.scale > 1.05 { zoom.reset() }
                    else { zoom.scale = 2 }
                }
            }
            .onTapGesture { keyboardFocused = true }
    } else {
        LoadingOverlayView(vm: vm, console: vm.consoleStore)
    }
    }
    @ViewBuilder private var chromeLayer: some View {
    VStack {
        if !fullscreen || chromeVisible {
            HStack {
                if fullscreen {
                    Button {
                        fullscreen = false
                    } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .padding(10)
                    }
                    .liquidGlassInteractive(cornerRadius: 20)
                    .padding(8)
                }
                Spacer()
                quickMenuButton
            }
        }
        Spacer()
        // Key row only over a live guest screen: during loading
        // it overlapped the status text and did nothing.
        if vnc.connected && (!fullscreen || chromeVisible) {
            keyRow
        }
    }
    }
    @ViewBuilder private var edgeStrip: some View {
    if fullscreen && !chromeVisible && !showQuickMenu {
        // Top-edge swipe (or tap on the edge strip)
        // brings the chrome back. System gestures are
        // deferred on the top edge in ContentView, so
        // the first swipe is ours, the second is iOS's
        // (Notification Centre / home) — never trapped.
        VStack {
            Color.clear
                .frame(height: 28)
                .contentShape(Rectangle())
                .onTapGesture { showChrome() }
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onEnded { value in
                            if value.translation.height > 20 {
                                showChrome()
                            }
                        })
            Spacer()
        }
    }
    }
    @ViewBuilder private var focusExit: some View {
    if focusMode && !fullscreen {
        VStack {
            HStack {
                Button {
                    focusMode = false
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .padding(10)
                }
                .liquidGlassInteractive(cornerRadius: 20)
                .padding(8)
                Spacer()
            }
            Spacer()
        }
    }
    }
    @ViewBuilder private var keyboardField: some View {
    // Invisible field that captures keyboard input.
    TextField("", text: $keyboardText)
        .focused($keyboardFocused)
        .opacity(0.01)
        .frame(width: 1, height: 1)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .keyboardType(.asciiCapable)
        .submitLabel(.return)
        .onChange(of: keyboardText) { old, new in
            if suppressKeyboardChange {
                suppressKeyboardChange = false
                return
            }
            // Diff by common prefix: covers append, backspace
            // (incl. deleting the sentinel itself), multi-char
            // deletion and autocorrect-style replacement alike.
            let oldChars = Array(old), newChars = Array(new)
            var prefix = 0
            while prefix < min(oldChars.count, newChars.count),
                  oldChars[prefix] == newChars[prefix] { prefix += 1 }
            let typed = String(newChars.dropFirst(prefix))
            // The sentinel is not a guest character: a bulk
            // deletion that removes it along with typed text
            // must not over-delete. Only a lone backspace on
            // the sentinel alone counts as one BackSpace.
            // max(0, …): an empty old text gave -1 and
            // 0..<-1 is a Swift range trap on the first
            // typed character. (Claude fixed-44821750.)
            let deleted = max(0, prefix > 0
                ? oldChars.count - prefix
                : (oldChars.count == 1 && typed.isEmpty
                   ? 1 : oldChars.count - 1))
            for _ in 0..<deleted {
                vnc.key(0xff08, down: true)   // BackSpace
                vnc.key(0xff08, down: false)
            }
            if !typed.isEmpty {
                if deleted == 0, (ctrlSticky || altSticky),
                   typed.count == 1,
                   let ch = typed.unicodeScalars.first {
                    if ctrlSticky { vnc.key(0xffe3, down: true) }
                    if altSticky { vnc.key(0xffe9, down: true) }
                    vnc.key(ch.value, down: true)
                    vnc.key(ch.value, down: false)
                    if altSticky { vnc.key(0xffe9, down: false) }
                    if ctrlSticky { vnc.key(0xffe3, down: false) }
                    ctrlSticky = false; altSticky = false
                } else {
                    vnc.typeText(typed)
                }
            }
            if new.count > 64 || !new.hasPrefix(Self.keyboardSentinel) {
                // Cap growth; re-seed the sentinel after it was
                // deleted so the next backspace also registers.
                suppressKeyboardChange = true
                keyboardText = Self.keyboardSentinel
            }
        }
        .onSubmit {
            vnc.key(0xff0d, down: true)       // Return
            vnc.key(0xff0d, down: false)
        }
    }
    private func showChrome() {
        chromeVisible = true
        chromeHideTask?.cancel()
        chromeHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && !showQuickMenu {
                chromeVisible = false
            }
        }
    }

    // Quick Menu over the screen, RetroArch/Vectras-style:
    // a floating Liquid Glass bubble, everything one tap away.
    private var quickMenuButton: some View {
        Button {
            showQuickMenu.toggle()
        } label: {
            Image(systemName: "circle.grid.2x2.fill")
                .padding(10)
        }
        .liquidGlassInteractive(cornerRadius: 20)
        .padding(8)
    }

    /// Floating menu above everything: dimmed backdrop
    /// (tap closes), visible ✕ in the corner, whole list
    /// scrollable inside the safe area — items used to run
    /// under the bottom panel and off the right edge
    /// (1.5.83 device screenshot).
    private func quickMenu(in size: CGSize) -> some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.spring(response: 0.4,
                                          dampingFraction: 0.85)) {
                        showQuickMenu = false
                    }
                }
            VStack(spacing: 0) {
                HStack {
                    Text("Быстрое меню").font(.headline)
                    Spacer()
                    CloseButton {
                        withAnimation(.spring(response: 0.4,
                                              dampingFraction: 0.85)) {
                            showQuickMenu = false
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 6)
                ScrollView {
                    VStack(spacing: 10) {
            HStack(spacing: 8) {
                ForEach(MouseMode.allCases, id: \.self) { mode in
                    Button(mode.rawValue) {
                        mouseModeRaw = mode.rawValue
                        vm.config.mouseMode =
                            MouseModeSetting(rawValue: mode.rawValue) ?? .touch
                    }
                        .buttonStyle(.bordered)
                        .tint(mouseMode == mode ? .blue : .gray)
                }
            }
            // Label and action read VMController truth, not
            // a local toggle: tunnel/background/memory
            // auto-pause used to leave «⏸ Пауза» over a
            // frozen guest and a tap stacked a manual
            // owner instead of resuming. Held-by-tunnel
            // resume is honest in the journal (heldByTunnel)
            // and the label stays «Продолжить» until the
            // guest really moves.
            Button(vm.guestPaused ? "▶ Продолжить" : "⏸ Пауза") {
                if vm.guestPaused { vm.resume() } else { vm.pause() }
            }
            .disabled(vm.guestPaused
                      ? !vm.canResumeGuest : !vm.canPauseGuest)
            Button("🛟 Спасение: сохранить состояние") {
                Task { await vm.rescue() }
                showQuickMenu = false
            }
            Button("Снапшот диска") {
                Task { await vm.makeSnapshot() }
                showQuickMenu = false
            }
            Menu("Фоторежим: скриншот") {
                Button("Обычный") { saveScreenshot(filter: nil) }
                Button("Чёрно-белый") { saveScreenshot(filter: "CIPhotoEffectMono") }
                Button("Тёплый") { saveScreenshot(filter: "CIPhotoEffectInstant") }
                Button("Контраст") { saveScreenshot(filter: "CIPhotoEffectProcess") }
                Button("Нуар") { saveScreenshot(filter: "CIPhotoEffectNoir") }
            }
            if replay.isAvailable {
                if replayEnabled {
                    Button("🎬 Сохранить клип: последние \(InstantReplay.clampedSeconds(replaySeconds)) с") {
                        replay.saveClip(seconds: replaySeconds)
                    }
                    .disabled(!replay.isBuffering || replay.isExporting)
                    Menu("Длина клипа: \(InstantReplay.clampedSeconds(replaySeconds)) с") {
                        ForEach([5, 10, 15], id: \.self) { seconds in
                            Button("\(seconds) секунд") {
                                replaySeconds = seconds
                            }
                        }
                    }
                    Button(replayAutoClip
                           ? "💥 Авто-клип при аварии: включён"
                           : "💥 Авто-клип при аварии гостя") {
                        replayAutoClip.toggle()
                    }
                    Button("Выключить Instant Replay") {
                        replayEnabled = false
                    }
                } else {
                    Button("🎬 Instant Replay: буфер последних 15 с") {
                        replayEnabled = true
                    }
                    Button("💥 Авто-клип при аварии (включит буфер)") {
                        replayAutoClip = true
                        replayEnabled = true
                    }
                }
                if !replay.statusText.isEmpty {
                    Text(replay.statusText)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
            }
            Button("Вставить из буфера") {
                vnc.sendClipboard()
                showQuickMenu = false
            }
            .disabled(!vm.guestAcceptsCommands)
            Button("Клавиатура") {
                keyboardFocused.toggle()
                showQuickMenu = false
            }
            Button("📱 Телефонный режим Linux") {
                vm.applyPhoneProfile()
                showQuickMenu = false
            }
            Text("Щипок — масштаб, 2 пальца — скролл, двойной тап — zoom")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let name = gamepad.connectedName {
                StatusPill(
                    text: "🎮 \(name)"
                        + (gamepad.batteryText.map { " · \($0)" }
                           ?? ""),
                    color: .cyan)
            }
            if gamepad.connectedName != nil {
                Button(padRightStickMouse
                       ? "🖱 Правый стик: мышь · R3 — клик"
                       : "⌨️ Правый стик: стрелки") {
                    padRightStickMouse.toggle()
                }
            }
            if let name = gamepad.unsupportedName {
                Text("🎮 \(name): нет extended-профиля — "
                     + "подключите пару Joy-Con или другой геймпад")
                    .font(.footnote).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
            Button(gamepadMode ? "Выключить сенсорный геймпад" : "🎮 Сенсорный геймпад") {
                withAnimation(.spring(response: 0.45,
                                      dampingFraction: 0.65)) {
                    gamepadMode.toggle()
                }
                showQuickMenu = false
            }
            Menu("🎮 Скин геймпада: \(PadSkinStore.resolve(id: padSkinId).name)") {
                ForEach(PadSkinStore.all) { skin in
                    Button(skin.name) {
                        padSkinId = skin.id
                        gamepadMode = true
                    }
                }
            }
            Button(fullscreen ? "⛶ Выйти из полноэкранного" : "⛶ Полноэкранный без рамок") {
                fullscreen.toggle()
                showQuickMenu = false
            }
            Button(focusMode ? "Выйти из фокус-режима" : "Фокус-режим: экран целиком") {
                focusMode.toggle()
                showQuickMenu = false
            }
            if !vm.thermalText.isEmpty {
                Text(vm.thermalText)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
            // The running guest's engine, not tunnel
            // availability: TCI + live tunnel used to read
            // «⚡ JIT включён» over a slow interpreter guest.
            StatusPill(text: vm.jitPausedForTunnel
                           ? "JIT выключен — гость на паузе"
                           : vm.engineMode == .jit
                           ? "⚡ JIT включён" : "Без JIT (TCI) — медленный режим",
                       color: vm.engineMode == .jit
                           && !vm.jitPausedForTunnel
                           ? .green : .orange)
            Button("Закрыть") { showQuickMenu = false }
                .tint(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .frame(maxWidth: min(size.width - 32, 380),
                   maxHeight: max(size.height - 48, 200))
            .liquidGlass(cornerRadius: 24)
            .macOpen()
            .padding(.horizontal, 16)
        }
    }

    /// Buffer runs only while the toggle is on, the guest is
    /// connected and the app is in the foreground.
    private func syncReplay() {
        if replayEnabled && vnc.connected && scenePhase == .active {
            replay.start()
        } else {
            replay.stop()
        }
    }

    /// STEAL (camera): photo-mode screenshot with filters,
    /// iPhone Camera-style. CoreImage on the VNC frame, saved
    /// straight to Photos.
    private func saveScreenshot(filter name: String?) {
        showQuickMenu = false
        // Capture and filter render off main (framebuffer copy
        // + CIFilter used to stall the UI); only the Photos
        // save hops back. Completion lands on main.
        vnc.makeImageAsync { image in
            guard let image else { return }
            guard let name else {
                UIImageWriteToSavedPhotosAlbum(UIImage(cgImage: image), nil, nil, nil)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var filtered: CGImage?
                if let filter = CIFilter(name: name) {
                    filter.setValue(CIImage(cgImage: image),
                                    forKey: kCIInputImageKey)
                    if let output = filter.outputImage {
                        filtered = CIContext().createCGImage(
                            output, from: output.extent)
                    }
                }
                DispatchQueue.main.async {
                    UIImageWriteToSavedPhotosAlbum(
                        UIImage(cgImage: filtered ?? image), nil, nil, nil)
                }
            }
        }
    }

    /// Key strip fully inside the safe area: keyboard
    /// show/hide buttons are FIXED at both ends (always
    /// visible, never scrolled off or clipped — Home read
    /// as «me» on device), the special keys scroll between
    /// them with edge padding.
    private var keyRow: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.spring(response: 0.4,
                                      dampingFraction: 0.85)) {
                    keyboardFocused.toggle()
                }
            } label: {
                Image(systemName: keyboardFocused
                      ? "keyboard.chevron.compact.down"
                      : "keyboard")
                    .font(.footnote.weight(.semibold))
                    .frame(minWidth: 40, minHeight: 34)
            }
            .buttonStyle(.bordered)
            .tint(.blue)
            .liquidGlassInteractive(cornerRadius: 10)
            .accessibilityLabel(keyboardFocused
                                ? "Убрать клавиатуру"
                                : "Показать клавиатуру")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button("Ctrl") {
                        ctrlSticky.toggle(); keyboardFocused = true
                    }
                    .font(.footnote.monospaced()).lineLimit(1).fixedSize()
                    .buttonStyle(.bordered)
                    .tint(ctrlSticky ? .orange : .primary)
                    .liquidGlassInteractive(cornerRadius: 10)
                    Button("Alt") {
                        altSticky.toggle(); keyboardFocused = true
                    }
                    .font(.footnote.monospaced()).lineLimit(1).fixedSize()
                    .buttonStyle(.bordered)
                    .tint(altSticky ? .orange : .primary)
                    .liquidGlassInteractive(cornerRadius: 10)
                    ForEach(KeyButton.all) { key in
                        let label = key.label
                        let keysym = key.keysym
                        Button(label) {
                            if label == "Ctrl+C" {
                                vnc.key(0xffe3, down: true)
                                vnc.key(0x63, down: true)
                                vnc.key(0x63, down: false)
                                vnc.key(0xffe3, down: false)
                            } else {
                                vnc.key(keysym, down: true)
                                vnc.key(keysym, down: false)
                            }
                        }
                        .font(.footnote.monospaced())
                        .lineLimit(1)
                        .fixedSize()
                        .buttonStyle(.bordered)
                        .tint(label == "Ctrl+C" ? .red : .primary)
                        .liquidGlassInteractive(cornerRadius: 10)
                    }
                    Button("⏎") {
                        vnc.key(0xff0d, down: true)
                        vnc.key(0xff0d, down: false)
                    }
                    .font(.footnote.weight(.bold))
                    .lineLimit(1).fixedSize()
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .liquidGlassInteractive(cornerRadius: 10)
                    .accessibilityLabel("Enter")
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
            }
            if keyboardFocused {
                Button {
                    keyboardFocused = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.bold))
                        .frame(minWidth: 36, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .tint(.secondary)
                .liquidGlassInteractive(cornerRadius: 10)
                .accessibilityLabel("Убрать клавиатуру")
                .transition(.move(edge: .trailing)
                    .combined(with: .opacity))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .animation(.spring(response: 0.4, dampingFraction: 0.85),
                   value: keyboardFocused)
    }

    private func dragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                // Coalesce pointer events: DragGesture fires at
                // display rate; sending every sample floods QEMU's
                // input queue. 60/sec and >=2pt movement is plenty
                // for a desktop pointer.
                let now = Date()
                let moved = hypot(value.location.x - pointer.lastPos.x,
                                  value.location.y - pointer.lastPos.y)
                guard now.timeIntervalSince(pointer.lastSent) >= 1.0 / 60.0,
                      moved >= 2 else { return }
                pointer.lastSent = now
                pointer.lastPos = value.location
                dragIndicator.pos = value.location
                vm.noteInput()
                switch mouseMode {
                case .touch:
                    let p = guestPoint(value.location, in: size)
                    pointer.cursor = CGPoint(x: p.x, y: p.y)
                    vnc.pointer(x: p.x, y: p.y,
                                buttons: 1 | pointer.padButtons)
                case .trackpad:
                    // Relative movement, Screens/bVNC-style: the
                    // finger drags the pointer.cursor, tap clicks in place.
                    let dx = value.translation.width
                    let dy = value.translation.height
                    let p = (x: Int(min(max(pointer.cursor.x + dx, 0), CGFloat(max(vnc.guestWidth - 1, 0)))),
                             y: Int(min(max(pointer.cursor.y + dy, 0), CGFloat(max(vnc.guestHeight - 1, 0)))))
                    vnc.pointer(x: p.x, y: p.y,
                                buttons: pointer.padButtons)
                }
            }
            .onEnded { value in
                dragIndicator.pos = nil
                let isLongPress = value.time.timeIntervalSinceNow < -0.5
                let p: (x: Int, y: Int)
                switch mouseMode {
                case .touch:
                    p = guestPoint(value.location, in: size)
                case .trackpad:
                    pointer.cursor = CGPoint(
                        x: min(max(pointer.cursor.x + value.translation.width, 0), CGFloat(max(vnc.guestWidth - 1, 0))),
                        y: min(max(pointer.cursor.y + value.translation.height, 0), CGFloat(max(vnc.guestHeight - 1, 0))))
                    p = (Int(pointer.cursor.x), Int(pointer.cursor.y))
                    // Tap in trackpad mode is a click at the pointer.cursor.
                    if abs(value.translation.width) < 6 && abs(value.translation.height) < 6 {
                        vnc.pointer(x: p.x, y: p.y, buttons: (isLongPress ? 4 : 1)
                                     | pointer.padButtons)
                    }
                }
                if isLongPress {
                    vnc.pointer(x: p.x, y: p.y,
                                buttons: 4 | pointer.padButtons)  // right
                }
                vnc.pointer(x: p.x, y: p.y,
                            buttons: pointer.padButtons)
            }
    }

    /// Two fingers: scroll the guest (wheel) at 1x like a
    /// phone list; pan the zoomed desktop when zoomed in.
    private func handleTwoFingerPan(_ translation: CGPoint,
                                    _ location: CGPoint,
                                    _ state: UIGestureRecognizer.State,
                                    in size: CGSize) {
        if state == .began {
            scrollBox.lastY = translation.y
            scrollBox.carry = 0
            zoom.baseOffset = zoom.offset
            return
        }
        guard state == .changed else { return }
        vm.noteInput()
        if zoom.scale > 1.05 {
            let maxX = size.width * (zoom.scale - 1) / 2
            let maxY = size.height * (zoom.scale - 1) / 2
            zoom.offset = CGSize(
                width: min(max(zoom.baseOffset.width + translation.x, -maxX), maxX),
                height: min(max(zoom.baseOffset.height + translation.y, -maxY), maxY))
            return
        }
        // Natural scrolling: content follows fingers, wheel
        // ticks every 24pt of travel, remainder carried.
        scrollBox.carry += translation.y - scrollBox.lastY
        scrollBox.lastY = translation.y
        let ticks = Int(scrollBox.carry / 24)
        guard ticks != 0 else { return }
        scrollBox.carry -= CGFloat(ticks) * 24
        let p = guestPoint(location, in: size)
        let button: UInt8 = ticks > 0 ? 8 : 16  // wheel up/down
        for _ in 0..<min(abs(ticks), 5) {
            vnc.pointer(x: p.x, y: p.y,
                        buttons: button | pointer.padButtons)
            vnc.pointer(x: p.x, y: p.y,
                        buttons: pointer.padButtons)
        }
    }

    /// Saturating conversion: Int(NaN) and Int(1e20) both trap.
    private func finiteGuest(_ value: CGFloat, limit: Int) -> Int {
        guard value.isFinite else { return 0 }
        let cap = max(limit, 0)
        if value <= 0 { return 0 }
        if value >= CGFloat(cap) { return cap }
        return Int(value)
    }

    /// Maps a touch point to guest pixels. Aspect-fit normally;
    /// aspect-fill in fullscreen (matching MetalDisplayView), so
    /// touches land where the cropped/filled image actually is.
    private func guestPoint(_ point: CGPoint, in size: CGSize) -> (x: Int, y: Int) {
        guard size.width > 0, size.height > 0,
              size.width.isFinite, size.height.isFinite
        else { return (0, 0) }
        let gw = CGFloat(max(vnc.guestWidth, 1)), gh = CGFloat(max(vnc.guestHeight, 1))
        // Same 12 pt inset as MetalDisplayView: touches land
        // on the pixel actually drawn, edges never clipped.
        let scale = fullscreen ? max(size.width / gw, size.height / gh)
            : min(max(size.width - 24, 1) / gw,
                  max(size.height - 24, 1) / gh)
        guard scale.isFinite, scale > 0 else { return (0, 0) }
        let drawnW = gw * scale, drawnH = gh * scale
        let originX = (size.width - drawnW) / 2
        let originY = (size.height - drawnH) / 2
        // Undo pinch zoom (scaleEffect about centre + offset)
        // so taps land on the pixel actually under the finger.
        // zoom.scale is clamped, but a stale NaN must not reach Int().
        let z = (zoom.scale.isFinite && zoom.scale > 0) ? zoom.scale : 1
        let cx = size.width / 2, cy = size.height / 2
        let ux = cx + (point.x - cx - zoom.offset.width) / z
        let uy = cy + (point.y - cy - zoom.offset.height) / z
        let x = finiteGuest((ux - originX) / scale, limit: max(vnc.guestWidth - 1, 0))
        let y = finiteGuest((uy - originY) / scale, limit: max(vnc.guestHeight - 1, 0))
        return (x, y)
    }
}


private struct KeyButton: Identifiable {
    let label: String
    let keysym: UInt32
    var id: String { label }
    static let all: [KeyButton] = [
        .init(label: "Esc", keysym: 0xff1b),
        .init(label: "Tab", keysym: 0xff09),
        .init(label: "Ctrl+C", keysym: 0x03),
        .init(label: "←", keysym: 0xff51),
        .init(label: "↑", keysym: 0xff52),
        .init(label: "→", keysym: 0xff53),
        .init(label: "↓", keysym: 0xff54),
        .init(label: "Home", keysym: 0xff50),
        .init(label: "End", keysym: 0xff57),
        .init(label: "PgUp", keysym: 0xff55),
        .init(label: "PgDn", keysym: 0xff56),
        .init(label: "Del", keysym: 0xffff),
    ]
}


/// Loading screen that actually observes the VM: download %,
/// boot milestone %, short status/error, collapsible JIT help
/// and console tail. Adaptive system background + primary text
/// so it is readable in light and dark theme (it used to sit on
/// forced black with .secondary text — unreadable in light).
/// Separate struct so DisplayView itself still does not observe
/// the whole VMController (frame redraws stay cheap).
struct LoadingOverlayView: View {
    @ObservedObject var vm: VMController
    @ObservedObject var console: ConsoleStore
    @State private var showJITHelp = false
    /// Technical lines (engine kind, console tail) stay
    /// under the hood unless advanced UI is on.
    @AppStorage("advancedUI") private var advancedUI = false

    private var isDownloading: Bool { vm.state == .downloading }
    private var isBooting: Bool {
        vm.state == .booting || vm.state == .running
            || vm.state == .waitingJIT
    }
    private var percent: Int {
        let value: Double = isDownloading
            ? vm.downloadProgress : vm.bootProgress
        return min(100, max(0, Int(value * 100)))
    }
    private var percentColor: Color {
        if vm.state == .waitingJIT { return .orange }
        return isDownloading ? .blue : .green
    }
    private var statusText: String {
        if vm.state == .error, !vm.lastError.isEmpty {
            return vm.lastError
        }
        if vm.state == .stopped {
            return advancedUI
                ? "Alpine остановлена. Нажми «Запуск»."
                : "Linux готов. Нажми «Запуск Linux»."
        }
        if vm.installActive { return vm.installProgressText }
        if !vm.bootStatus.isEmpty { return vm.bootStatus }
        return "Графический Linux загружается…"
    }
    private var consoleTail: String {
        // Suffix first: splitting the whole console history on
        // every redraw was pure main-thread waste. Lines that
        // repeat the status/error are dropped (no duplicates).
        let lines: [String] = String(console.text.suffix(2000))
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { line in
                !line.contains("[Восстановление")
                    && !statusText.contains(line)
            }
            .suffix(3)
        return lines.joined(separator: "\n")
    }

    /// Present the AI error report in the system share
    /// sheet immediately (one tap, no intermediate screen).
    /// The current error line rides on top of the prepared
    /// report so non-crash errors are not lost.
    private func sendReportToShopi() {
        var text = ShopiErrorReport.message()
        if !vm.lastError.isEmpty,
           !text.contains(vm.lastError) {
            text = "Ошибка на экране: \(vm.lastError)\n\n" + text
        }
        let sheet = UIActivityViewController(
            activityItems: [text], applicationActivities: nil)
        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: {
                    $0.activationState == .foregroundActive
                }),
              let root = scene.keyWindow?.rootViewController
        else { return }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        // iPad popover anchor; harmless on iPhone.
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.popoverPresentationController?.sourceRect =
            CGRect(x: top.view.bounds.midX,
                   y: top.view.bounds.midY,
                   width: 1, height: 1)
        top.present(sheet, animated: true)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if vm.state == .error {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.title2)
                } else if isDownloading || isBooting {
                    ProgressView()
                } else {
                    Image(systemName: "play.circle")
                        .foregroundStyle(.secondary)
                        .font(.title2)
                }
                if isDownloading || isBooting {
                    Text("\(percent)%")
                        .font(.system(size: 44, weight: .bold,
                                      design: .rounded).monospacedDigit())
                        .foregroundStyle(percentColor)
                        .contentTransition(.numericText())
                    ProgressView(value: Double(percent), total: 100)
                        .tint(percentColor)
                        .scaleEffect(y: 1.6)
                        .padding(.horizontal, 40)
                    Text(isDownloading
                         ? "Скачивание образа Alpine"
                         : vm.bootStageText)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                Text(statusText)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(vm.state == .error
                                     ? Color.orange : Color.primary)
                    .font(.footnote)
                    .padding(.horizontal)
                if vm.state == .error {
                    // One tap from the error itself: the local
                    // AI report (cause, elimination, next
                    // steps) goes straight to the share sheet.
                    // Nothing is sent without this tap.
                    Button {
                        sendReportToShopi()
                    } label: {
                        Label("Отправить Шопи",
                              systemImage: "paperplane.fill")
                            .font(.headline)
                    }
                    .buttonStyle(AccentPillButtonStyle(color: .purple))
                    .accessibilityLabel(
                        "Отправить Шопи отчёт об ошибке")
                }
                if vm.firstFrameTimedOut {
                    Button {
                        vm.waitMoreForFirstFrame()
                    } label: {
                        Label("Подождать ещё",
                              systemImage: "hourglass")
                            .font(.headline)
                    }
                    .buttonStyle(
                        AccentPillButtonStyle(color: .blue))
                    .accessibilityLabel(
                        "Подождать первый кадр ещё")
                }
                if vm.state == .waitingJIT {
                    JITLightning(on: vm.jitLive)
                        .padding(14)
                        .liquidGlassTinted(.green, cornerRadius: 999)
                    Text(vm.jitWaitCountdown > 0
                         ? "Пауза: \(vm.jitWaitCountdown) с."
                         : "Образ готов.")
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    if advancedUI {
                        Text("JIT: \(vm.jitAttachedNow ? "да" : "нет") · \(JITManager.engineKind)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                    Button {
                        Task { await vm.start() }
                    } label: {
                        Label(advancedUI && vm.jitLive
                              ? "JIT включён — продолжить"
                              : "Продолжить",
                              systemImage: "bolt.fill")
                            .font(.headline)
                    }
                    .buttonStyle(AccentPillButtonStyle(color: .green))
                    Button {
                        Task { await vm.startWithoutJIT() }
                    } label: {
                        Label(advancedUI
                              ? "Без JIT — медленно, но запустится"
                              : "Медленно, но запустится",
                              systemImage: "tortoise.fill")
                            .font(.headline)
                    }
                    .buttonStyle(AccentPillButtonStyle(color: .orange))
                }
                if !vm.jitLive {
                    DisclosureGroup(isExpanded: $showJITHelp) {
                        Text(JITManager.statusText)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity,
                                   alignment: .leading)
                            .padding(.top, 4)
                    } label: {
                        Text(advancedUI
                             ? "JIT не подключён — как включить"
                             : "Быстрый режим — как включить")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    .padding(.horizontal)
                }
                if advancedUI && !consoleTail.isEmpty {
                    Text(consoleTail)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                        .padding(.horizontal)
                }
            }
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemBackground))
    }
}

/// Compact boot-progress capsule over the guest screen: VNC
/// connects long before Alpine/XFCE is ready, so without this
/// the user stared at a black framebuffer with no percent.
/// Dark capsule + white text in both themes; tap dismisses it
/// until the next milestone.
struct BootProgressBadge: View {
    @ObservedObject var vm: VMController
    @State private var dismissedAt: Double = -1

    private var percent: Int {
        min(100, max(0, Int(vm.bootProgress * 100)))
    }
    private var visible: Bool {
        (vm.state == .booting || vm.state == .running)
            && vm.bootProgress < 1
            && dismissedAt != vm.bootProgress
    }

    var body: some View {
        if visible {
            VStack {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.green)
                    Text("\(percent)% · \(vm.bootStageText)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.7))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.72),
                            in: Capsule())
                .overlay(Capsule().strokeBorder(
                    Color.green.opacity(0.45), lineWidth: 1))
                .padding(.top, 52)
                .padding(.horizontal, 12)
                .onTapGesture { dismissedAt = vm.bootProgress }
                Spacer()
            }
            .environment(\.colorScheme, .dark)
        }
    }
}
