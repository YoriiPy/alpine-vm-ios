import SwiftUI
import UIKit

/// Renders a PadSkin over the guest screen. Each element owns
/// its touch view, so multitouch (steer + gas) works. Held
/// keysyms are reference-counted: a combo, a hold latch and a
/// momentary button can share Shift, and releasing one must
/// not lift the key under the others. Disappearing for any
/// reason (skin switch, disconnect, backgrounding — the
/// parent keys this view's identity on all three) releases
/// every held keysym, and so does a cancelled touch (system
/// gesture, notification shade, incoming call): SwiftUI's
/// DragGesture has no cancellation callback, so a cancelled
/// press used to strand its key in the guest forever. The
/// guest is a real Linux and must never keep a stuck key.
struct PadOverlayView: View {
    let skin: PadSkin
    let vnc: VNCClient
    let noteInput: () -> Void
    var onClose: (() -> Void)? = nil

    /// Elements with a finger down or a hold latch on.
    @State private var active: Set<String> = []
    /// Non-visual bookkeeping in a plain box, NOT @State:
    /// turbo press/release mutated @State 60x/s and rebuilt
    /// every neon button (gradients + shadows) each time,
    /// though only `active` is visual.
    private final class PadBox {
        /// keysym -> how many elements currently hold it.
        var heldCounts: [UInt32: Int] = [:]
        var turboTasks: [String: Task<Void, Never>] = [:]
        /// Bumped on every turbo start/stop: a cancelled task
        /// that wakes late must not release a newer press.
        var turboGeneration: [String: Int] = [:]
        /// Elements whose turbo task currently holds a press.
        var turboPressed: Set<String> = []
    }
    @State private var box = PadBox()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.clear.allowsHitTesting(false)
                if let onClose {
                    VStack {
                        HStack {
                            CloseButton(label: "Выключить геймпад",
                                        action: onClose)
                                .padding(10)
                            Spacer()
                        }
                        Spacer()
                    }
                }
                ForEach(skin.elements) { element in
                    button(element)
                        .position(x: element.x * geo.size.width,
                                  y: element.y * geo.size.height)
                }
            }
        }
        .opacity(skin.opacity)
        .onDisappear { releaseAll() }
    }

    private func neonColor(_ element: PadElement) -> Color {
        switch element.mode {
        case .hold: return .green
        case .turbo: return .pink
        case .momentary: return .cyan
        }
    }

    private func button(_ element: PadElement) -> some View {
        let diameter = 56 * element.scale
        let isActive = active.contains(element.id)
        let neon = neonColor(element)
        return ZStack {
            Circle().fill(Color.black.opacity(0.4))
            // Neon fill rises inside the button while held.
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Rectangle()
                    .fill(LinearGradient(
                        colors: [neon.opacity(0.25), neon, .purple],
                        startPoint: .bottom, endPoint: .top))
                    .frame(height: diameter
                           * (isActive ? 1 : 0.12))
            }
            .clipShape(Circle())
            Text(element.label)
                .font(.headline.monospaced())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(.white)
                .shadow(color: neon.opacity(isActive ? 0.9 : 0.3),
                        radius: isActive ? 8 : 2)
        }
        .frame(width: diameter, height: diameter)
        .overlay(
            Circle().stroke(
                isActive
                    ? AnyShapeStyle(NeonPalette.angular)
                    : AnyShapeStyle(neon.opacity(0.45)),
                lineWidth: isActive ? 3 : 1.5))
        .shadow(color: neon.opacity(isActive ? 0.85 : 0.25),
                radius: isActive ? 14 : 4)
        .scaleEffect(isActive ? 1.14 : 1)
        .animation(.spring(response: 0.28, dampingFraction: 0.55),
                   value: isActive)
        .contentShape(Circle())
        .overlay {
            // UIKit touch, not DragGesture: only touchesCancelled
            // distinguishes a system-cancelled press (release
            // everything) from a normal lift (release just this
            // element, other fingers keep holding).
            PadTouchView(onDown: { fingerDown(element) },
                         onUp: { fingerUp(element) },
                         onCancel: { releaseAll() })
        }
    }

    private func fingerDown(_ element: PadElement) {
        switch element.mode {
        case .momentary:
            guard !active.contains(element.id) else { return }
            active.insert(element.id)
            press(element)
            haptic()
        case .turbo:
            guard !active.contains(element.id) else { return }
            active.insert(element.id)
            haptic()
            startTurbo(element)
        case .hold:
            break // latch toggles on finger up, like a tap
        }
    }

    private func fingerUp(_ element: PadElement) {
        switch element.mode {
        case .momentary:
            guard active.remove(element.id) != nil else { return }
            release(element)
        case .turbo:
            guard active.remove(element.id) != nil else { return }
            // The task releases its current press itself; if it
            // is between repeats there is nothing held.
            box.turboGeneration[element.id, default: 0] += 1
            box.turboTasks[element.id]?.cancel()
            box.turboTasks[element.id] = nil
            if box.turboPressed.remove(element.id) != nil {
                release(element)
            }
        case .hold:
            if active.remove(element.id) != nil {
                release(element)
            } else {
                active.insert(element.id)
                press(element)
                haptic()
            }
        }
    }

    private func startTurbo(_ element: PadElement) {
        let halfNs = UInt64(500_000_000 / max(element.turboHz, 1))
        box.turboGeneration[element.id, default: 0] += 1
        let generation = box.turboGeneration[element.id, default: 0]
        box.turboTasks[element.id] = Task { @MainActor in
            while !Task.isCancelled,
                  box.turboGeneration[element.id] == generation {
                press(element)
                box.turboPressed.insert(element.id)
                try? await Task.sleep(nanoseconds: halfNs)
                guard box.turboGeneration[element.id] == generation
                else { break }
                box.turboPressed.remove(element.id)
                release(element)
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: halfNs)
            }
        }
    }

    private func press(_ element: PadElement) {
        for keysym in element.bindings {
            let count = (box.heldCounts[keysym] ?? 0) + 1
            box.heldCounts[keysym] = count
            if count == 1 { vnc.key(keysym, down: true) }
        }
        noteInput()
    }

    private func release(_ element: PadElement) {
        for keysym in element.bindings {
            guard let count = box.heldCounts[keysym], count > 0 else {
                continue // already force-released by releaseAll
            }
            if count == 1 {
                box.heldCounts[keysym] = nil
                vnc.key(keysym, down: false)
            } else {
                box.heldCounts[keysym] = count - 1
            }
        }
    }

    private func releaseAll() {
        for id in box.turboTasks.keys {
            box.turboGeneration[id, default: 0] += 1
        }
        for task in box.turboTasks.values { task.cancel() }
        box.turboTasks.removeAll()
        for keysym in box.heldCounts.keys { vnc.key(keysym, down: false) }
        box.heldCounts.removeAll()
        box.turboPressed.removeAll()
        active.removeAll()
    }

    private func haptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

/// One pad button's touch surface. Separate view per element,
/// so UIKit delivers simultaneous touches on different buttons
/// independently (steer + gas); a second finger on the same
/// button is ignored, as with the old DragGesture. Hit area
/// stays the drawn circle, not the square frame.
private struct PadTouchView: UIViewRepresentable {
    var onDown: () -> Void
    var onUp: () -> Void
    var onCancel: () -> Void

    final class TouchView: UIView {
        var onDown: () -> Void = {}
        var onUp: () -> Void = {}
        var onCancel: () -> Void = {}

        override func point(inside point: CGPoint,
                            with event: UIEvent?) -> Bool {
            let dx = point.x - bounds.midX
            let dy = point.y - bounds.midY
            let radius = min(bounds.width, bounds.height) / 2
            return dx * dx + dy * dy <= radius * radius
        }

        override func touchesBegan(_ touches: Set<UITouch>,
                                   with event: UIEvent?) {
            onDown()
        }

        override func touchesEnded(_ touches: Set<UITouch>,
                                   with event: UIEvent?) {
            onUp()
        }

        override func touchesCancelled(_ touches: Set<UITouch>,
                                       with event: UIEvent?) {
            onCancel()
        }
    }

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        view.onDown = onDown
        view.onUp = onUp
        view.onCancel = onCancel
    }
}
