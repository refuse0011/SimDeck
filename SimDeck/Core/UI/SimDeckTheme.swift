import SwiftUI

struct SimDeckCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 18
    var borderColor: Color? = nil
    var borderWidth: CGFloat = 0.75

    func body(content: Content) -> some View {
        let resolvedBorder: Color = {
            if let borderColor { return borderColor }
            return colorScheme == .dark ? Color.white.opacity(0.08) : Color.primary.opacity(0.06)
        }()
        content
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(resolvedBorder, lineWidth: borderWidth)
            )
            .shadow(color: colorScheme == .dark ? .clear : Color.black.opacity(0.04), radius: 10, x: 0, y: 3)
    }
}

extension View {
    func simDeckCard(
        cornerRadius: CGFloat = 18,
        borderColor: Color? = nil,
        borderWidth: CGFloat = 0.75
    ) -> some View {
        modifier(SimDeckCardModifier(cornerRadius: cornerRadius, borderColor: borderColor, borderWidth: borderWidth))
    }
}

struct SimDeckPressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .opacity(configuration.isPressed ? 0.85 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

struct SimDeckIconBadge: View {
    let systemImage: String
    var colors: [Color] = [.blue, .indigo]
    var size: CGFloat = 44

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(
                LinearGradient(
                    colors: colors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(.white)
            )
            .shadow(color: (colors.first ?? .blue).opacity(0.22), radius: 5, x: 0, y: 2)
    }
}

struct SimDeckStatusPill: View {
    let title: String
    let color: Color
    var showDot: Bool = true

    var body: some View {
        HStack(spacing: 5) {
            if showDot {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
            }
            Text(title)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.12))
        .clipShape(Capsule())
    }
}

/// Centers content cleanly on wide iPad screens while staying edge-to-edge on iPhone and narrow Split View.
struct SimDeckAdaptiveContainer<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    var maxWidth: CGFloat = 960
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: sizeClass == .regular ? maxWidth : .infinity, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, sizeClass == .regular ? 20 : 14)
            .padding(.vertical, 12)
    }
}
