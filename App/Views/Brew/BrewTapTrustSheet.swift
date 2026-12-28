import RackCore
import SwiftUI

/// Installed Homebrew taps & `trust.json` management sheet.
/// Owns a transient `@State private var sheetStore` so dismissal releases memory immediately.
struct BrewTapTrustSheet: View {
    @State private var sheetStore = BrewTapTrustSheetStore()
    let appState: AppShellState
    let isAppWriteTaskActive: Bool
    let onDismiss: () -> Void

    init(appState: AppShellState, isAppWriteTaskActive: Bool, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self.isAppWriteTaskActive = isAppWriteTaskActive
        self.onDismiss = onDismiss
    }

    var body: some View {
        RackSheetScaffold(
            title: String(localized: "brewops.taps.title", defaultValue: "Taps & Trust", table: "BrewOps"),
            subtitle: String(
                localized: "brewops.taps.subtitle",
                defaultValue:
                    "Manage installed Homebrew taps and trust.json entries for third-party Formulae and Casks.",
                table: "BrewOps"
            ),
            systemImage: "checkmark.shield",
            tone: .accent,
            scrollsBody: false,
            sizing: RackSheetSizing(minWidth: 660, idealWidth: 740, minHeight: 460, idealHeight: 540),
            cancel: RackSheetCancelAction(
                String(localized: "brewops.common.close", defaultValue: "Close", table: "BrewOps"),
                accessibilityID: "cmdrack.brew.tapsClose",
                action: onDismiss
            ),
            primary: nil
        ) {
            VStack(spacing: 0) {
                if let errorMessage = sheetStore.errorMessage {
                    RackInlineBanner(
                        severity: .warning,
                        style: .topStrip,
                        message: errorMessage,
                        actionTitle: String(localized: "brewops.common.retry", defaultValue: "Retry", table: "BrewOps"),
                        onAction: { Task { await sheetStore.loadTaps() } }
                    )
                } else if let statusMessage = sheetStore.statusMessage {
                    RackInlineBanner(severity: .info, style: .topStrip, message: statusMessage)
                }

                addTapBar
                Divider()

                if sheetStore.taps.isEmpty {
                    ContentUnavailableView(
                        String(
                            localized: "brewops.taps.empty.title",
                            defaultValue: "No Installed Taps",
                            table: "BrewOps"
                        ),
                        systemImage: "tray",
                        description: Text(
                            String(
                                localized: "brewops.taps.empty.body",
                                defaultValue: "Add a Homebrew tap above or verify your prefix Library/Taps directory.",
                                table: "BrewOps"
                            )
                        )
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(sheetStore.taps) { tap in
                        tapRow(tap)
                    }
                    .listStyle(.inset)
                }

                Divider()
                trustSummaryFooter
            }
        }
        .secondaryFooter {
            Button {
                Task { await sheetStore.loadTaps() }
            } label: {
                Label(
                    String(localized: "brewops.common.refresh", defaultValue: "Refresh", table: "BrewOps"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.bordered)
            .disabled(sheetStore.isPerformingAction)
            .accessibilityIdentifier("cmdrack.brew.tapsRefresh")
        }
        .task {
            sheetStore.configureIfNeeded(appState: appState)
            await sheetStore.loadTaps()
        }
    }

    private var addTapBar: some View {
        HStack(spacing: RackSpacing.xs) {
            TextField(
                String(localized: "brewops.taps.add.name_placeholder", defaultValue: "user/repo", table: "BrewOps"),
                text: $sheetStore.newTapName
            )
            .textFieldStyle(.roundedBorder)
            .font(RackTypography.code)
            .frame(maxWidth: 180)
            .accessibilityIdentifier("cmdrack.brew.tapNameField")

            TextField(
                String(
                    localized: "brewops.taps.add.remote_placeholder",
                    defaultValue: "Optional remote URL (https://…)",
                    table: "BrewOps"
                ),
                text: $sheetStore.newTapRemoteURL
            )
            .textFieldStyle(.roundedBorder)
            .font(RackTypography.code)

            Button(String(localized: "brewops.taps.action.add", defaultValue: "Add Tap", table: "BrewOps")) {
                Task { await sheetStore.addTap() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!sheetStore.canAddTap || isAppWriteTaskActive)
            .accessibilityIdentifier("cmdrack.brew.addTapButton")
        }
        .padding(RackSpacing.sm)
    }

    private func tapRow(_ tap: BrewTapRecord) -> some View {
        let busy = sheetStore.isPerformingAction || isAppWriteTaskActive
        return VStack(alignment: .leading, spacing: RackSpacing.xs) {
            HStack(alignment: .center, spacing: RackSpacing.xs) {
                Text(tap.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                trustBadge(for: tap)
                Spacer(minLength: RackSpacing.xs)
                if !tap.isOfficial {
                    if tap.isTrusted {
                        Button(
                            String(localized: "brewops.taps.action.untrust", defaultValue: "Untrust", table: "BrewOps")
                        ) {
                            Task { await sheetStore.untrust(target: tap.name, kind: .tap) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                    } else {
                        Button(
                            String(localized: "brewops.taps.action.trust", defaultValue: "Trust Tap", table: "BrewOps")
                        ) {
                            Task { await sheetStore.trust(target: tap.name, kind: .tap) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                    }
                    Button(role: .destructive) {
                        Task { await sheetStore.untap(tap.name) }
                    } label: {
                        Text(String(localized: "brewops.taps.action.untap", defaultValue: "Untap", table: "BrewOps"))
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)
                }
                Button {
                    sheetStore.copyCLI("brew tap \(tap.name)")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .foregroundStyle(.secondary)
                        .rackTouchHitTarget()
                }
                .buttonStyle(RackPlainPressButtonStyle())
                .accessibilityLabel(
                    String(localized: "brewops.common.copy_cli", defaultValue: "Copy CLI", table: "BrewOps")
                )
            }

            if let remote = tap.remoteURL {
                Text(remote)
                    .font(RackTypography.code)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if !tap.trustedItems.isEmpty {
                HStack(spacing: RackSpacing.xs) {
                    Text(
                        String(
                            localized: "brewops.taps.trusted_items",
                            defaultValue: "Trusted items:",
                            table: "BrewOps"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text(tap.trustedItems.prefix(4).joined(separator: ", "))
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("cmdrack.brew.tapRow.\(tap.name)")
    }

    private func trustBadge(for tap: BrewTapRecord) -> some View {
        if tap.isOfficial {
            return RackStatusBadge(
                String(localized: "brewops.taps.badge.official", defaultValue: "Official", table: "BrewOps"),
                tone: .success, systemImage: "checkmark.seal.fill"
            )
        }
        if tap.isTrusted {
            return RackStatusBadge(
                String(localized: "brewops.taps.badge.trusted", defaultValue: "Trusted", table: "BrewOps"),
                tone: .success, systemImage: "checkmark.shield.fill"
            )
        }
        if tap.isPartiallyTrusted {
            return RackStatusBadge(
                String(localized: "brewops.taps.badge.partial", defaultValue: "Partially Trusted", table: "BrewOps"),
                tone: .warning, systemImage: "shield.lefthalf.filled"
            )
        }
        return RackStatusBadge(
            String(localized: "brewops.taps.badge.untrusted", defaultValue: "Untrusted", table: "BrewOps"),
            tone: .neutral, systemImage: "shield.slash"
        )
    }

    private var trustSummaryFooter: some View {
        let m = sheetStore.trustManifest
        return HStack(spacing: RackSpacing.md) {
            Text(verbatim: "trust.json")
                .font(RackTypography.code)
                .foregroundStyle(.secondary)
            Text(verbatim: "trustedtaps: \(m.trustedTaps.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: "trustedformulae: \(m.trustedFormulae.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: "trustedcasks: \(m.trustedCasks.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: "trustedcommands: \(m.trustedCommands.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, RackSpacing.md)
        .padding(.vertical, RackSpacing.xs)
    }
}
