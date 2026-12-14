import SwiftUI

/// Opaque sheet chrome: the navigation bar must never let
/// scrolled content show through the title (Settings header
/// ghosted «Пересчитать готовность» over the form, 1.5.83
/// device screenshot). Applied to every sheet surface.
struct SheetChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color(.systemBackground),
                               for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }
}

/// macOS-style open animation: scale + fade + slight rise
/// on a spring, like a Mac window opening. Transform/opacity
/// only (GPU-cheap, 60 FPS), never applied to the VNC frame.
/// Reduce Motion collapses it to a plain fade.
struct MacOpen: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(reduceMotion || shown ? 1 : 0.92,
                         anchor: .center)
            .opacity(shown ? 1 : 0)
            .offset(y: reduceMotion || shown ? 0 : 14)
            .onAppear {
                withAnimation(reduceMotion
                              ? .easeOut(duration: 0.15)
                              : .spring(response: 0.42,
                                        dampingFraction: 0.82)) {
                    shown = true
                }
            }
    }
}

/// Visible round close button for every floating surface:
/// one tap, always in the same corner, never under content.
struct CloseButton: View {
    var label: String = "Закрыть"
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(Color(.tertiarySystemFill),
                            in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// One macOS-grade animation system for the whole app:
/// window-open spring, panel genie spring, press spring,
/// list/status ease. Transform+opacity only, never the
/// VNC frame; Reduce Motion handled in MacOpen/panel.
enum MacAnim {
    static let open = Animation.spring(response: 0.42,
                                       dampingFraction: 0.82)
    static let panel = Animation.spring(response: 0.45,
                                        dampingFraction: 0.85)
    static let press = Animation.spring(response: 0.25,
                                        dampingFraction: 0.6)
    static let list = Animation.spring(response: 0.4,
                                       dampingFraction: 0.88)
    static let status = Animation.easeInOut(duration: 0.3)
}

extension View {
    func sheetChrome() -> some View { modifier(SheetChrome()) }
    func macOpen() -> some View { modifier(MacOpen()) }
}

/// Liquid Glass styling (iOS 26) with a graceful fallback to
/// material backgrounds on older systems, so the app keeps its
/// iOS 17 deployment target.
extension View {
    @ViewBuilder
    func liquidGlass(cornerRadius: CGFloat = 16) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            self.background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }

    /// Tinted Liquid Glass for semantic actions: JIT/start are
    /// green, stop is red, settings neutral. Tint stays light
    /// enough that primary text is readable in both themes.
    @ViewBuilder
    func liquidGlassTinted(_ color: Color,
                           cornerRadius: CGFloat = 16) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.tint(color.opacity(0.35)).interactive(),
                             in: .rect(cornerRadius: cornerRadius))
        } else {
            self.background(color.opacity(0.22),
                            in: RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(color.opacity(0.45), lineWidth: 1))
        }
    }

    @ViewBuilder
    func liquidGlassInteractive(cornerRadius: CGFloat = 16) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(),
                             in: .rect(cornerRadius: cornerRadius))
        } else {
            self.background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}

/// Semantic pill button: filled tinted glass, white label,
/// gentle press scale. Explicit small style (no giant body
/// expressions) so the type-checker stays fast.
struct AccentPillButtonStyle: ButtonStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 11)
            .background(color.opacity(configuration.isPressed ? 0.75 : 0.95),
                        in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.35),
                                            lineWidth: 1))
            .shadow(color: color.opacity(0.35), radius: 8, y: 3)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.15),
                       value: configuration.isPressed)
    }
}

/// Small status pill (JIT on/off, thermal): tinted glass chip
/// with a dot, readable over guest screen and in both themes.
struct StatusPill: View {
    let text: String
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .liquidGlassTinted(color, cornerRadius: 999)
    }
}

/// Fun icon badge: white SF Symbol on a semantic gradient
/// squircle, like iOS Settings. Cheap: one gradient, no blur.
struct IconBadge: View {
    let icon: String
    let color: Color
    var body: some View {
        Image(systemName: icon)
            .font(.footnote.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(
                LinearGradient(colors: [color.opacity(0.75), color],
                               startPoint: .topLeading,
                               endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 8))
            .shadow(color: color.opacity(0.35), radius: 4, y: 2)
    }
}

/// Section header with a coloured icon badge.
struct SectionTitle: View {
    let text: String
    let icon: String
    let color: Color
    var body: some View {
        HStack(spacing: 8) {
            IconBadge(icon: icon, color: color)
            Text(text)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .textCase(nil)
        }
        .padding(.vertical, 2)
    }
}

/// Playful press feedback for any button: spring scale +
/// slight brightness, no layout change, no lag.
struct FunPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .brightness(configuration.isPressed ? 0.08 : 0)
            .animation(.spring(response: 0.25, dampingFraction: 0.6),
                       value: configuration.isPressed)
    }
}

/// Tiny gradient chip for counts and states.
struct FunChip: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                LinearGradient(colors: [color.opacity(0.8), color],
                               startPoint: .leading,
                               endPoint: .trailing),
                in: Capsule())
    }
}

/// Lightning that lights up when JIT turns on: grey -> glowing
/// yellow-green with a spring pop. Driven by a Bool, cheap.
struct JITLightning: View {
    let on: Bool
    var body: some View {
        Image(systemName: "bolt.fill")
            .font(.title2.weight(.bold))
            .foregroundStyle(on ? Color.yellow : Color.secondary.opacity(0.5))
            .shadow(color: on ? Color.yellow.opacity(0.9) : .clear,
                    radius: on ? 12 : 0)
            .scaleEffect(on ? 1.25 : 1)
            .rotationEffect(.degrees(on ? -8 : 0))
            .animation(.spring(response: 0.35, dampingFraction: 0.45),
                       value: on)
    }
}

/// One-shot celebration burst for snapshot/preset/start events:
/// icon pops with expanding ring, then fades. Toggle `fire`.
struct EventBurst: View {
    let icon: String
    let color: Color
    let fire: Bool
    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(color.opacity(fire ? 0 : 0.7), lineWidth: 3)
                .frame(width: fire ? 90 : 30, height: fire ? 90 : 30)
            Image(systemName: icon)
                .font(.title.weight(.bold))
                .foregroundStyle(color)
                .scaleEffect(fire ? 1.3 : 0.6)
                .opacity(fire ? 0 : 1)
        }
        .animation(.easeOut(duration: 0.7), value: fire)
        .allowsHitTesting(false)
    }
}

/// Animated progress bar with gradient shimmer head.
struct FunProgressBar: View {
    let value: Double
    let color: Color
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(color.opacity(0.18))
                Capsule()
                    .fill(LinearGradient(
                        colors: [color.opacity(0.7), color],
                        startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(10, geo.size.width * min(1, max(0, value))))
                    .shadow(color: color.opacity(0.5), radius: 6)
            }
        }
        .frame(height: 12)
        .animation(.easeInOut(duration: 0.4), value: value)
    }
}

/// Simple-mode action tile: icon over a plain word, tinted
/// glass, one tap. The main screen lays these in a wrapping
/// grid; everything technical lives under the hood.
struct ActionTile: View {
    let title: String
    let icon: String
    let color: Color
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(
                        LinearGradient(colors: [color, .purple],
                                       startPoint: .top,
                                       endPoint: .bottom))
                    .shadow(color: color.opacity(0.55), radius: 5)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, 10)
            .liquidGlassTinted(color, cornerRadius: 18)
            .neonBorder(cornerRadius: 18, active: false)
        }
        .buttonStyle(FunPressStyle())
    }
}

/// Living status dot: soft pulse while Linux is starting or
/// running, still when stopped. One animation, no timers.
struct StatusDot: View {
    let color: Color
    let pulsing: Bool
    @State private var glow = false
    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 11, height: 11)
            // Static shadow: animating blur radius forced a
            // compositing blur pass every display frame,
            // forever, while running. Scale+opacity pulse
            // reads the same and costs the GPU almost nothing.
            .shadow(color: color.opacity(0.55), radius: 5)
            .opacity(glow ? 1 : 0.65)
            .scaleEffect(glow ? 1.18 : 1)
            .animation(pulsing
                ? .easeInOut(duration: 1.1).repeatForever(
                    autoreverses: true)
                : .default, value: glow)
            .onAppear { glow = pulsing }
            .onChange(of: pulsing) { _, now in glow = now }
    }
}

/// Neon palette for event animations: cyan -> blue -> purple
/// -> pink. One gradient reused everywhere, cheap to render.
enum NeonPalette {
    static let colors: [Color] = [.cyan, .blue, .purple, .pink]
    static var angular: AngularGradient {
        AngularGradient(colors: colors + [.cyan], center: .center)
    }
    static var linear: LinearGradient {
        LinearGradient(colors: colors,
                       startPoint: .leading, endPoint: .trailing)
    }
}

/// Neon ring that fills to `progress` with a glowing head:
/// gamepad connect, JIT ready, snapshot saved.
struct NeonRing: View {
    let progress: Double
    var lineWidth: CGFloat = 5
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.12),
                            lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: min(1, max(0, progress)))
                .stroke(NeonPalette.angular,
                        style: StrokeStyle(lineWidth: lineWidth,
                                           lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: .cyan.opacity(0.8), radius: 8)
                .shadow(color: .purple.opacity(0.6), radius: 14)
        }
        .animation(.spring(response: 0.9, dampingFraction: 0.75),
                   value: progress)
    }
}

/// Celebration card when a physical gamepad connects: neon
/// ring fills, pad icon pops, sparkles burst out. Shown for
/// a couple of seconds over the guest, never blocks input.
struct NeonConnectView: View {
    let name: String
    @State private var fill = 0.0
    @State private var popped = false
    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                NeonRing(progress: fill, lineWidth: 6)
                    .frame(width: 104, height: 104)
                ForEach(0..<8, id: \.self) { i in
                    Circle()
                        .fill(NeonPalette.colors[i % 4])
                        .frame(width: 6, height: 6)
                        .offset(x: cos(Double(i) * .pi / 4)
                                    * (popped ? 66 : 30),
                                y: sin(Double(i) * .pi / 4)
                                    * (popped ? 66 : 30))
                        .opacity(popped ? 0 : 1)
                        .shadow(color: NeonPalette.colors[i % 4],
                                radius: 5)
                }
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(NeonPalette.linear)
                    .scaleEffect(popped ? 1 : 0.4)
                    .shadow(color: .cyan.opacity(0.8), radius: 10)
            }
            Text("🎮 \(name)")
                .font(.headline.weight(.bold))
                .foregroundStyle(.white)
            Text("Джойстик подключён")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.cyan)
        }
        .padding(22)
        .background(Color.black.opacity(0.72),
                    in: RoundedRectangle(cornerRadius: 28))
        .overlay(
            RoundedRectangle(cornerRadius: 28)
                .strokeBorder(NeonPalette.linear, lineWidth: 1.5))
        .shadow(color: .purple.opacity(0.55), radius: 24)
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.spring(response: 0.55,
                                  dampingFraction: 0.5)) {
                popped = true
            }
            fill = 1
        }
    }
}

extension View {
    /// Animated neon gradient border + glow for hero cards
    /// and active tiles. Static gradient, spring on toggle.
    func neonBorder(cornerRadius: CGFloat = 18,
                    active: Bool = true) -> some View {
        overlay(
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(NeonPalette.linear,
                              lineWidth: active ? 1.5 : 0.5)
                .opacity(active ? 0.9 : 0.25))
            .shadow(color: active ? .cyan.opacity(0.35) : .clear,
                    radius: active ? 10 : 0)
            .animation(.spring(response: 0.4, dampingFraction: 0.7),
                       value: active)
    }
}
