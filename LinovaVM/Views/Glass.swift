import SwiftUI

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
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .liquidGlassTinted(color, cornerRadius: 999)
    }
}
