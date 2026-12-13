import SwiftUI

// MARK: - Touch on Mac A/B Hit-Target Policy

/// Defines CmdRack's macOS 26/27 pointer-compact + Touch on Mac hit-target split:
///
/// - **Category A (System-styled buttons)**: `.bordered`, `.borderedProminent`, `.glass`,
///   `.glassProminent`, Window Toolbar buttons, and `Form` buttons use native `.controlSize(.regular)`
///   (or `.controlSize(.large)` on standalone empty-state/sheet primary CTAs). Never wrap their
///   `label:` in `.frame(minHeight: 36)` — that inflates visible bezels into oversized controls.
/// - **Category B (Custom `.plain` icon buttons, scope chips, row actions)**: Keep compact
///   visuals while applying `.rackTouchHitTarget()` to guarantee an invisible `>= 36×36 pt`
///   touch target with `.contentShape(Rectangle())` and `>= 8 pt` (`RackSpacing.xs`) spacing
///   between adjacent interactive controls.
enum RackHitTarget {
    /// Minimum invisible hit-target width and height (pt) for Category B custom `.plain` controls.
    static let minimumDimension: CGFloat = 36
}

struct RackTouchHitTargetModifier: ViewModifier {
    let minWidth: CGFloat
    let minHeight: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(minWidth: minWidth, minHeight: minHeight)
            .contentShape(Rectangle())
    }
}

extension View {
    /// Expands the invisible tap/click target of a Category B custom `.plain` icon, chip, or
    /// compact control to at least `36×36 pt` without inflating visible bezels.
    ///
    /// Do **not** apply inside `.bordered`, `.borderedProminent`, `.glass`, `.glassProminent`,
    /// or Window Toolbar button labels.
    func rackTouchHitTarget(
        minWidth: CGFloat = RackHitTarget.minimumDimension,
        minHeight: CGFloat = RackHitTarget.minimumDimension
    ) -> some View {
        modifier(RackTouchHitTargetModifier(minWidth: minWidth, minHeight: minHeight))
    }
}
