import SwiftUI

// MARK: - L3 Floating Chrome Surface (Liquid Glass + Reduce Transparency Fallback)

/// Applies macOS 26 Liquid Glass to custom L3 floating control chrome while honoring
/// `accessibilityReduceTransparency` with an opaque `controlBackgroundColor` surface
/// and contrast-aware border.
///
/// Prefer native `.buttonStyle(.glass)` / `.buttonStyle(.glassProminent)` for standard
/// floating buttons; use `.rackChromeSurface(...)` only on custom chrome containers and pills.
/// Never apply this modifier to L1 content cards, dense lists, code/diff views, or terminals.
struct RackChromeSurfaceModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let shape: S
    let isInteractive: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(RackSurface.reducedTransparencyChromeFill, in: shape)
                .overlay {
                    shape.strokeBorder(
                        RackSurface.chromeBorder(contrast: colorSchemeContrast),
                        lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                    )
                }
        } else {
            content
                .glassEffect(isInteractive ? .regular.interactive() : .regular, in: shape)
        }
    }
}

extension View {
    /// Applies L3 floating chrome styling with the standard continuous pill radius (`RackRadius.row`).
    func rackChromeSurface(interactive: Bool = true) -> some View {
        modifier(RackChromeSurfaceModifier(shape: RackRadius.rowShape, isInteractive: interactive))
    }

    /// Applies L3 floating chrome styling clipped to a custom insettable shape (e.g. `Capsule()`, `ConcentricRectangle`).
    func rackChromeSurface<S: InsettableShape>(in shape: S, interactive: Bool = true) -> some View {
        modifier(RackChromeSurfaceModifier(shape: shape, isInteractive: interactive))
    }
}

// MARK: - Interactive Card & Plain Press Button Styles

/// Button style for clickable L1 cards (such as Overview Readiness tiles and KPI cards).
///
/// Provides clear pressed feedback (subtle surface darkening and scale when `reduceMotion` is off)
/// while preserving system keyboard focus rings and contrast-aware borders.
struct RackInteractiveCardButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let cornerRadius: CGFloat
    let fillSurface: Bool

    init(cornerRadius: CGFloat = RackRadius.card, fillSurface: Bool = true) {
        self.cornerRadius = cornerRadius
        self.fillSurface = fillSurface
    }

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let pressOverlay = Color.primary.opacity(configuration.isPressed ? 0.06 : 0)

        configuration.label
            .background(
                fillSurface ? RackSurface.cardFill(contrast: colorSchemeContrast) : .clear,
                in: shape
            )
            .overlay {
                shape.fill(pressOverlay)
            }
            .overlay {
                shape.strokeBorder(
                    fillSurface ? RackSurface.cardBorder(contrast: colorSchemeContrast) : .clear,
                    lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                )
            }
            .contentShape(shape)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Lightweight pressed-feedback button style for Category B custom `.plain` icon controls
/// and scope chips without adding an opaque bezel or suppressing keyboard focus rings.
struct RackPlainPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
    }
}
