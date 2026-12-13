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

/// Declarative switch wrapper for store-backed async boolean mutations without closure `Binding(get:set:)`.
///
/// Mirrors the external source of truth via `.onChange`, awaits the async mutation directly, and
/// snaps `localValue` back to `value` if the operation fails synchronously or asynchronously
/// without changing the underlying model state.
struct RackAsyncToggle: View {
    let title: String
    let value: Bool
    let isDisabled: Bool
    let labelsHidden: Bool
    let controlSize: ControlSize
    let onToggle: @MainActor (Bool) async -> Void

    @State private var localValue: Bool
    @State private var isPending = false
    @State private var reconciliationToken: UInt64 = 0

    init(
        _ title: String,
        isOn value: Bool,
        isDisabled: Bool = false,
        labelsHidden: Bool = false,
        controlSize: ControlSize = .small,
        onToggle: @escaping @MainActor (Bool) async -> Void
    ) {
        self.title = title
        self.value = value
        self.isDisabled = isDisabled
        self.labelsHidden = labelsHidden
        self.controlSize = controlSize
        self.onToggle = onToggle
        self._localValue = State(initialValue: value)
    }

    var body: some View {
        toggleView
            .toggleStyle(.switch)
            .controlSize(controlSize)
            .disabled(isDisabled || isPending)
            .onChange(of: value) { _, newValue in
                if localValue != newValue {
                    localValue = newValue
                }
            }
            .onChange(of: localValue) { _, newValue in
                guard newValue != value, !isPending else { return }
                isPending = true
                Task { @MainActor in
                    await onToggle(newValue)
                    isPending = false
                    reconciliationToken &+= 1
                }
            }
            .onChange(of: reconciliationToken) { _, _ in
                // Evaluated on the next top-down SwiftUI pass so `self.value` reflects
                // the post-mutation model state rather than the stale pre-toggle capture.
                if !isPending && localValue != value {
                    localValue = value
                }
            }
    }

    @ViewBuilder
    private var toggleView: some View {
        if labelsHidden {
            Toggle(title, isOn: $localValue)
                .labelsHidden()
                .fixedSize()
        } else {
            Toggle(title, isOn: $localValue)
                .fixedSize()
        }
    }
}
