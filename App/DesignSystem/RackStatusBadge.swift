import SwiftUI

/// Double-coded status capsule pairing an SF Symbol with concise text (never color-only dots).
///
/// Uses `.caption.weight(.semibold)` + `.monospacedDigit()`, strict 5-tone semantic colors,
/// and heightened borders under `colorSchemeContrast == .increased` or
/// `accessibilityDifferentiateWithoutColor`.
struct RackStatusBadge: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    let text: String
    let tone: RackSemanticTone
    let systemImage: String

    init(
        _ text: String,
        tone: RackSemanticTone = .neutral,
        systemImage: String? = nil
    ) {
        self.text = text
        self.tone = tone
        self.systemImage = systemImage ?? tone.defaultSymbolName
    }

    var body: some View {
        HStack(spacing: RackSpacing.xxs) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tone.foregroundColor)
                .accessibilityHidden(true)

            Text(text)
                .font(RackTypography.badge)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, RackSpacing.xs)
        .padding(.vertical, 3)
        .background(tone.backgroundTint(contrast: colorSchemeContrast), in: Capsule())
        .overlay {
            Capsule().strokeBorder(
                tone.borderColor(
                    contrast: colorSchemeContrast,
                    differentiateWithoutColor: differentiateWithoutColor
                ),
                lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
            )
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }
}
