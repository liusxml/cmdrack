import SwiftUI

struct ErrorPresentationSheet: View {
    let error: PresentedError
    let onPrimaryAction: (ErrorRecoveryActionKind) -> Void
    let onRetry: () -> Void
    let onCopyDetails: () -> Void
    let onDismiss: () -> Void

    @State private var isDiagnosticExpanded = false
    @State private var didCopyDetails = false

    private var nonRetryRecoveryAction: ErrorRecoveryActionKind? {
        guard let action = error.primaryAction, action != .retry else {
            return nil
        }
        return action
    }

    private var primarySheetAction: RackSheetPrimaryAction? {
        if let recovery = nonRetryRecoveryAction {
            return RackSheetPrimaryAction(
                recovery.buttonTitle,
                accessibilityID: "cmdrack.error.primaryAction"
            ) {
                onPrimaryAction(recovery)
            }
        }
        if error.hasRetryAction {
            return RackSheetPrimaryAction(
                String(localized: "error.action.retry", defaultValue: "Retry"),
                accessibilityID: "cmdrack.error.retry",
                action: onRetry
            )
        }
        return nil
    }

    var body: some View {
        RackSheetScaffold(
            title: error.title,
            systemImage: "exclamationmark.triangle.fill",
            tone: .warning,
            scrollsBody: true,
            sizing: RackSheetSizing(minWidth: 500, idealWidth: 560, minHeight: 300, idealHeight: 380),
            cancel: RackSheetCancelAction(
                String(localized: "common.dismiss", defaultValue: "Dismiss"),
                accessibilityID: "cmdrack.error.dismiss",
                action: onDismiss
            ),
            primary: primarySheetAction
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                Text(error.description)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                RackSectionCard(
                    title: String(localized: "error.sheet.recovery_heading", defaultValue: "Suggested Next Step"),
                    systemImage: "wrench.and.screwdriver",
                    contentSpacing: RackSpacing.xs
                ) {
                    Text(error.recoverySuggestion)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                DisclosureGroup(
                    isExpanded: $isDiagnosticExpanded,
                    content: {
                        RackCodeContainer(
                            text: error.diagnosticDetail,
                            axes: .horizontal
                        )
                        .padding(.top, RackSpacing.xs)
                    },
                    label: {
                        Text(
                            String(
                                localized: "error.sheet.diagnostics_heading",
                                defaultValue: "Sanitized Diagnostic Details"
                            )
                        )
                        .font(.subheadline.weight(.medium))
                    }
                )
            }
        }
        .headerTrailing {
            RackStatusBadge(error.errorCode, tone: .neutral, systemImage: "number")
        }
        .secondaryFooter {
            Button {
                onCopyDetails()
                didCopyDetails = true
            } label: {
                Label(
                    didCopyDetails
                        ? String(localized: "error.action.copied", defaultValue: "Copied")
                        : String(localized: "error.action.copy_details", defaultValue: "Copy Details"),
                    systemImage: didCopyDetails ? "checkmark" : "doc.on.doc"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .accessibilityIdentifier("cmdrack.error.copy")

            if nonRetryRecoveryAction != nil && error.hasRetryAction {
                Button {
                    onRetry()
                } label: {
                    Label(
                        String(localized: "error.action.retry", defaultValue: "Retry"),
                        systemImage: "arrow.clockwise"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityIdentifier("cmdrack.error.retry")
            }
        }
    }
}

#Preview("Error Presentation") {
    ErrorPresentationSheet(
        error: PresentedError(
            id: UUID(),
            title: "Unsupported Proxy Protocol",
            description: "Proxy protocol 'socks5' is not supported by vfox.",
            recoverySuggestion:
                "Switch to an HTTP or HTTPS proxy endpoint in Settings before syncing proxy configuration.",
            diagnosticDetail:
                "error_code: proxy_protocol_unsupported\ncorrelation_id: 00000000-0000-0000-0000-000000000000",
            errorCode: "proxy_protocol_unsupported",
            correlationID: UUID(),
            primaryAction: .openSettings,
            hasRetryAction: true,
            occurredAt: Date()
        ),
        onPrimaryAction: { _ in },
        onRetry: {},
        onCopyDetails: {},
        onDismiss: {}
    )
}
