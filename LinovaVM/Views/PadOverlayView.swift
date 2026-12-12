import SwiftUI
import UIKit

/// Renders a PadSkin over the guest screen. Each element owns
/// its gesture, so multitouch (steer + gas) works. Held keysyms
/// are reference-counted: a combo, a hold latch and a momentary
/// button can share Shift, and releasing one must not lift the
/// key under the others. Disappearing for any reason (skin
/// switch, disconnect, backgrounding — the parent keys this
/// view's identity on all three) releases every held keysym:
/// the guest is a real Linux and must never keep a stuck key.
struct PadOverlayView: View {
    let skin: PadSkin
    let vnc: VNCClient
    let noteInput: () -> Void

    /// Elements with a finger down or a hold latch on.
    @State private var active: Set<String> = []
    /// keysym -> how many elements currently hold it.
    @State private var heldCounts: [UInt32: Int] = [:]
    @State private var turboTasks: [String: Task<Void, Never>] = [:]
    /// Bumped on every turbo start/stop: a cancelled task that
    /// wakes late must not release a newer press of the element.
    @State private var turboGeneration: [String: Int] = [:]
    /// Elements whose turbo task currently holds a press, so
    /// finger-up releases exactly that press and no other's.
    @State private var turboPressed: Set<String> = []

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.clear.allowsHitTesting(false)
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
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in fingerDown(element) }
                    .onEnded { _ in fingerUp(element) }
            )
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
            turboGeneration[element.id, default: 0] += 1
            turboTasks[element.id]?.cancel()
            turboTasks[element.id] = nil
            if turboPressed.remove(element.id) != nil {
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
        turboGeneration[element.id, default: 0] += 1
        let generation = turboGeneration[element.id, default: 0]
        turboTasks[element.id] = Task { @MainActor in
            while !Task.isCancelled,
                  turboGeneration[element.id] == generation {
                press(element)
                turboPressed.insert(element.id)
                try? await Task.sleep(nanoseconds: halfNs)
                guard turboGeneration[element.id] == generation
                else { break }
                turboPressed.remove(element.id)
                release(element)
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: halfNs)
            }
        }
    }

    private func press(_ element: PadElement) {
        for keysym in element.bindings {
            let count = (heldCounts[keysym] ?? 0) + 1
            heldCounts[keysym] = count
            if count == 1 { vnc.key(keysym, down: true) }
        }
        noteInput()
    }

    private func release(_ element: PadElement) {
        for keysym in element.bindings {
            guard let count = heldCounts[keysym], count > 0 else {
                continue // already force-released by releaseAll
            }
            if count == 1 {
                heldCounts[keysym] = nil
                vnc.key(keysym, down: false)
            } else {
                heldCounts[keysym] = count - 1
            }
        }
    }

    private func releaseAll() {
        for id in turboTasks.keys {
            turboGeneration[id, default: 0] += 1
        }
        for task in turboTasks.values { task.cancel() }
        turboTasks.removeAll()
        for keysym in heldCounts.keys { vnc.key(keysym, down: false) }
        heldCounts.removeAll()
        turboPressed.removeAll()
        active.removeAll()
    }

    private func haptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
