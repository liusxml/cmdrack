import SwiftUI

/// Severity level for `RackInlineBanner`, enforcing icon + color double-coding.
enum RackBannerSeverity: String, Sendable, Equatable, Hashable, CaseIterable {
    case info
    case success
    case warning
    case error

    var tone: RackSemanticTone {
        switch self {
        case .info:
            .accent
        case .success:
            .success
        case .warning:
            .warning
        case .error:
            .destructive
        }
    }
}

/// Visual layout variant for `RackInlineBanner`.
enum RackBannerStyle: String, Sendable, Equatable, Hashable {
    /// Edge-to-edge top strip below the Window Toolbar (e.g. offline mode, recoverable error bar).
    case topStrip
    /// Rounded inset card inside a scroll canvas or sheet (e.g. runtime guardrail, rate-limit hint).
    case insetCard
}

/// Unified inline notification banner replacing ad-hoc error, warning, status, and offline strips.
///
/// Action buttons follow Category A native sizing (`.bordered` / `.borderedProminent` without
/// `minHeight: 36` label inflation); the dismiss icon button follows Category B compact visual
/// sizing with `.rackTouchHitTarget()` (`>= 36×36 pt`).
struct RackInlineBanner: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    let severity: RackBannerSeverity
    let style: RackBannerStyle
    let title: String?
    let message: String
    let symbolName: String?
    let actionTitle: String?
    let actionProminent: Bool
    let isActionDisabled: Bool
    let actionAccessibilityID: String?
    let expandsMessage: Bool
    let onAction: (() -> Void)?
    let onDismiss: (() -> Void)?

    init(
        severity: RackBannerSeverity,
        style: RackBannerStyle = .topStrip,
        title: String? = nil,
        message: String,
        symbolName: String? = nil,
        actionTitle: String? = nil,
        actionProminent: Bool = false,
        isActionDisabled: Bool = false,
        actionAccessibilityID: String? = nil,
        expandsMessage: Bool = false,
        onAction: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.severity = severity
        self.style = style
        self.title = title
        self.message = message
        self.symbolName = symbolName
        self.actionTitle = actionTitle
        self.actionProminent = actionProminent
        self.isActionDisabled = isActionDisabled
        self.actionAccessibilityID = actionAccessibilityID
        self.expandsMessage = expandsMessage
        self.onAction = onAction
        self.onDismiss = onDismiss
    }

    private var hasTitle: Bool {
        guard let title else { return false }
        return !title.isEmpty
    }

    var body: some View {
        let tone = severity.tone
        let verticalPadding: CGFloat = (!hasTitle && onDismiss != nil) ? RackSpacing.xxs : RackSpacing.xs

        switch style {
        case .topStrip:
            VStack(spacing: 0) {
                bannerRow(tone: tone)
                    .padding(.horizontal, RackSpacing.lg)
                    .padding(.vertical, verticalPadding)
                    .frame(minHeight: 40)
                    .background(tone.backgroundTint(contrast: colorSchemeContrast))

                Divider()
            }
        case .insetCard:
            bannerRow(tone: tone)
                .padding(.horizontal, RackSpacing.sm)
                .padding(.vertical, verticalPadding)
                .frame(minHeight: 40)
                .background(
                    tone.backgroundTint(contrast: colorSchemeContrast),
                    in: RackRadius.controlShape
                )
                .overlay {
                    RackRadius.controlShape.strokeBorder(
                        tone.borderColor(
                            contrast: colorSchemeContrast,
                            differentiateWithoutColor: differentiateWithoutColor
                        ),
                        lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                    )
                }
        }
    }

    private func bannerRow(tone: RackSemanticTone) -> some View {
        HStack(alignment: hasTitle ? .top : .center, spacing: RackSpacing.sm) {
            Image(systemName: symbolName ?? tone.defaultSymbolName)
                .font(.callout.weight(.semibold))
                .foregroundStyle(tone.foregroundColor)
                .padding(.top, hasTitle ? 1 : 0)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                if hasTitle, let title {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(message)
                    .font(hasTitle ? .caption : .callout)
                    .foregroundStyle(hasTitle ? .secondary : .primary)
                    .lineLimit(expandsMessage ? nil : (hasTitle ? 4 : 2))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: RackSpacing.xs)

            if let actionTitle, let onAction {
                RackBannerActionButton(
                    title: actionTitle,
                    isProminent: actionProminent,
                    isDisabled: isActionDisabled,
                    accessibilityID: actionAccessibilityID,
                    action: onAction
                )
            }

            if let onDismiss {
                let dismissLabel = String(localized: "common.dismiss", defaultValue: "Dismiss")
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rackTouchHitTarget()
                }
                .buttonStyle(RackPlainPressButtonStyle())
                .help(dismissLabel)
                .accessibilityLabel(dismissLabel)
            }
        }
    }
}

private struct RackBannerActionButton: View {
    let title: String
    let isProminent: Bool
    let isDisabled: Bool
    let accessibilityID: String?
    let action: () -> Void

    var body: some View {
        if isProminent {
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isDisabled)
                .accessibilityIdentifier(accessibilityID ?? "")
        } else {
            Button(title, action: action)
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(isDisabled)
                .accessibilityIdentifier(accessibilityID ?? "")
        }
    }
}
