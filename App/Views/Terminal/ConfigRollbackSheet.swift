import RackCore
import SwiftUI

/// Snapshot history browser, line-by-line diff preview, and atomic rollback sheet.
/// Owns a transient `@State private var sheetStore` so dismissal releases memory immediately.
struct ConfigRollbackSheet: View {
    @State private var sheetStore = ConfigRollbackSheetStore()
    let appState: AppShellState
    let onDismiss: () -> Void

    init(appState: AppShellState, onDismiss: @escaping () -> Void) {
        self.appState = appState
        self.onDismiss = onDismiss
    }

    var body: some View {
        RackSheetScaffold(
            title: String(localized: "brewops.rollback.title", defaultValue: "Config Snapshots", table: "BrewOps"),
            subtitle: String(
                localized: "brewops.rollback.subtitle",
                defaultValue: "Browse up to 20 backups, review line diffs, and restore atomically with /bin/zsh -n.",
                table: "BrewOps"
            ),
            systemImage: "clock.arrow.circlepath",
            tone: .accent,
            scrollsBody: false,
            sizing: RackSheetSizing(minWidth: 680, idealWidth: 760, minHeight: 460, idealHeight: 540),
            cancel: RackSheetCancelAction(
                String(localized: "brewops.common.close", defaultValue: "Close", table: "BrewOps"),
                accessibilityID: "cmdrack.terminal.rollbackClose",
                action: onDismiss
            ),
            primary: RackSheetPrimaryAction(
                String(
                    localized: "brewops.rollback.action.restore", defaultValue: "Restore Snapshot", table: "BrewOps"),
                accessibilityID: "cmdrack.terminal.rollbackRestore",
                isDisabled: !sheetStore.canRestore,
                isSubmitting: sheetStore.isRestoring,
                action: { Task { await sheetStore.restoreSelectedSnapshot() } }
            )
        ) {
            VStack(spacing: 0) {
                if let errorMessage = sheetStore.errorMessage {
                    RackInlineBanner(severity: .error, style: .topStrip, message: errorMessage)
                } else if let statusMessage = sheetStore.statusMessage {
                    RackInlineBanner(severity: .success, style: .topStrip, message: statusMessage)
                }

                if sheetStore.snapshots.isEmpty {
                    ContentUnavailableView(
                        String(
                            localized: "brewops.rollback.empty.title",
                            defaultValue: "No Backups Yet",
                            table: "BrewOps"
                        ),
                        systemImage: "clock.arrow.circlepath",
                        description: Text(
                            String(
                                localized: "brewops.rollback.empty.body",
                                defaultValue: "Snapshots are created automatically before CmdRack edits config files.",
                                table: "BrewOps"
                            )
                        )
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HSplitView {
                        List(selection: $sheetStore.selectedSnapshotID) {
                            ForEach(sheetStore.snapshots) { snap in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(snap.fileName)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    Text(snap.timestamp)
                                        .font(RackTypography.code)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                                .tag(snap.id)
                                .accessibilityIdentifier("cmdrack.terminal.snapshotRow.\(snap.fileName)")
                            }
                        }
                        .listStyle(.inset)
                        .frame(minWidth: 210, idealWidth: 240, maxWidth: 300)

                        diffPane
                            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .secondaryFooter {
            Button {
                Task { await sheetStore.loadSnapshots() }
            } label: {
                Label(
                    String(localized: "brewops.common.refresh", defaultValue: "Refresh", table: "BrewOps"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.bordered)
        }
        .task {
            sheetStore.configureIfNeeded(appState: appState)
            await sheetStore.loadSnapshots()
        }
    }

    @ViewBuilder
    private var diffPane: some View {
        if let preview = sheetStore.diffPreview {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                HStack(spacing: RackSpacing.xs) {
                    Text(preview.targetPath)
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    RackStatusBadge(
                        preview.hasChanges
                            ? String(
                                localized: "brewops.rollback.status.changed",
                                defaultValue: "Changes",
                                table: "BrewOps"
                            )
                            : String(
                                localized: "brewops.rollback.status.identical",
                                defaultValue: "Identical",
                                table: "BrewOps"
                            ),
                        tone: preview.hasChanges ? .warning : .success,
                        systemImage: preview.hasChanges ? "arrow.triangle.2.circlepath" : "checkmark.circle.fill"
                    )
                }

                if preview.hasChanges {
                    RackCodeContainer(text: preview.unifiedDiff, maxHeight: .infinity)
                } else {
                    RackCodeContainer(text: preview.proposedContent, maxHeight: .infinity)
                }
            }
            .padding(RackSpacing.md)
        } else {
            ContentUnavailableView(
                String(
                    localized: "brewops.rollback.select_prompt",
                    defaultValue: "Select a Snapshot",
                    table: "BrewOps"
                ),
                systemImage: "sidebar.left"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
