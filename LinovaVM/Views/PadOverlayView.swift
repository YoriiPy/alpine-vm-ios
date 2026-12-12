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

    private func button(_ element: PadElement) -> some View {
        let diameter = 56 * element.scale
        let isActive = active.contains(element.id)
        return Text(element.label)
            .font(.headline.monospaced())
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .frame(width: diameter, height: diameter)
            .background(isActive ? Color.blue.opacity(0.6)
                                 : Color.black.opacity(0.35))
            .foregroundStyle(.white)
            .overlay(
                Circle().stroke(
                    element.mode == .hold && isActive
                        ? Color.green : Color.white.opacity(0.25),
                    lineWidth: element.mode == .hold && isActive ? 3 : 1))
            .clipShape(Circle())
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
            guard active.insert(element.id).inserted else { return }
            press(element)
            haptic()
        case .turbo:
            guard active.insert(element.id).inserted else { return }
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
            turboTasks[element.id]?.cancel()
            turboTasks[element.id] = nil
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
        turboTasks[element.id] = Task { @MainActor in
            while !Task.isCancelled {
                press(element)
                try? await Task.sleep(nanoseconds: halfNs)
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
        for task in turboTasks.values { task.cancel() }
        turboTasks.removeAll()
        for keysym in heldCounts.keys { vnc.key(keysym, down: false) }
        heldCounts.removeAll()
        active.removeAll()
    }

    private func haptic() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}
