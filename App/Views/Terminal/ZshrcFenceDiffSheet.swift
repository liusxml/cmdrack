import RackCore
import SwiftUI

/// Unified confirmation sheet for applying or removing CmdRack's 4-line `.zshrc` managed fence.
struct ZshrcFenceDiffSheet: View {
    @Bindable var store: TerminalStore
    let pending: PendingFenceConfirmation

    var body: some View {
        RackSheetScaffold(
            title: pending.kind == .apply
                ? String(
                    localized: "terminal.fence_sheet.apply_title",
                    defaultValue: "Apply CmdRack 4-Line Managed Fence",
                    table: "AuxViews"
                )
                : String(
                    localized: "terminal.fence_sheet.remove_title",
                    defaultValue: "Remove CmdRack Managed Fence",
                    table: "AuxViews"
                ),
            subtitle: pending.preview.targetPath,
            isMonospacedSubtitle: true,
            systemImage: pending.kind == .apply ? "plus.rectangle.on.rectangle" : "minus.rectangle.portrait",
            tone: pending.kind == .apply ? .accent : .warning,
            sizing: .wide,
            cancel: RackSheetCancelAction(
                String(localized: "aux.common.cancel", defaultValue: "Cancel", table: "AuxViews"),
                isDisabled: store.isApplyingFence
            ) {
                store.pendingFenceConfirmation = nil
            },
            primary: RackSheetPrimaryAction(
                pending.kind == .apply
                    ? String(
                        localized: "terminal.fence_sheet.confirm_apply",
                        defaultValue: "Backup & Apply Fence",
                        table: "AuxViews"
                    )
                    : String(
                        localized: "terminal.fence_sheet.confirm_remove",
                        defaultValue: "Backup & Remove Fence",
                        table: "AuxViews"
                    ),
                accessibilityID: "cmdrack.terminal.confirmFenceWrite",
                isDisabled: !store.canConfirmFenceMutation,
                isSubmitting: store.isApplyingFence
            ) {
                Task { await store.confirmPendingFenceMutation() }
            }
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                if pending.isSymlinkTarget, let symlinkTarget = pending.symlinkTarget {
                    VStack(alignment: .leading, spacing: RackSpacing.xs) {
                        RackInlineBanner(
                            severity: .warning,
                            style: .insetCard,
                            title: String(
                                localized: "terminal.fence_sheet.symlink_title",
                                defaultValue: "Dotfiles Symlink Detected",
                                table: "AuxViews"
                            ),
                            message: String(
                                localized: "terminal.fence_sheet.symlink_desc",
                                defaultValue:
                                    "Target .zshrc is a symbolic link pointing to \(symlinkTarget). Confirm direct write to the resolved target (preserving the symlink), or copy the 4-line fenced block to paste manually.",
                                table: "AuxViews"
                            ),
                            symbolName: "link.badge.plus",
                            actionTitle: String(
                                localized: "terminal.fence_sheet.copy_fence",
                                defaultValue: "Copy 4-Line Fenced Block Instead",
                                table: "AuxViews"
                            ),
                            onAction: { store.copyManagedFencedBlock() }
                        )

                        Toggle(
                            String(
                                localized: "terminal.fence_sheet.symlink_confirm",
                                defaultValue: "I confirm writing directly to symlink target (with automatic backup)",
                                table: "AuxViews"
                            ),
                            isOn: $store.allowSymlinkTargetWrite
                        )
                        .accessibilityIdentifier("cmdrack.terminal.confirmSymlink")
                    }
                }

                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    Text(
                        String(
                            localized: "terminal.fence_sheet.diff_heading",
                            defaultValue:
                                "Unified Diff Preview (timestamped backup & /bin/zsh -n validation run before write)",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                    if pending.preview.hasChanges {
                        RackCodeContainer(minHeight: 140, axes: .horizontal) {
                            RackUnifiedDiffView(diffText: CredentialRedactor.redact(pending.preview.unifiedDiff))
                        }
                    } else {
                        RackCodeContainer(
                            text: "",
                            emptyPlaceholder: String(
                                localized: "terminal.fence_sheet.no_changes",
                                defaultValue: "No changes required — target .zshrc is already up to date.",
                                table: "AuxViews"
                            ),
                            minHeight: 90,
                            axes: [.horizontal]
                        )
                    }
                }
            }
        }
    }
}
