import SwiftUI

struct CleanManagedDataOptions: Sendable, Equatable {
    var preserveBackups = true
    var removeShellFence = true
    var allowSymlinkTargetWrite = false
    var unregisterClaudeDesktop = false
}

/// Unified destructive confirmation sheet for cleaning CmdRack-managed caches, DBs, and configs.
struct CleanManagedDataSheet: View {
    let isCleaning: Bool
    let hasActiveWriteTask: Bool
    let onConfirm: @MainActor (CleanManagedDataOptions) async -> Void
    let onCancel: () -> Void

    @State private var options = CleanManagedDataOptions()

    var body: some View {
        RackSheetScaffold(
            title: String(
                localized: "settings.clean_data.confirm_title",
                defaultValue: "Clean CmdRack Managed Data?"
            ),
            subtitle: String(
                localized: "settings.clean_data.confirm_detail",
                defaultValue:
                    "This closes local SQLite databases and deletes CmdRack-managed caches, plans, logs, state, and ~/.config/cmdrack/. Your Homebrew packages, brew.env, vfox SDKs, and custom .zshrc lines remain untouched."
            ),
            systemImage: "trash.circle.fill",
            tone: .destructive,
            sizing: .compact,
            cancel: RackSheetCancelAction(
                String(localized: "common.cancel", defaultValue: "Cancel"),
                isDisabled: isCleaning,
                action: onCancel
            ),
            primary: RackSheetPrimaryAction(
                String(localized: "settings.clean_data.confirm_action", defaultValue: "Clean Managed Data"),
                role: .destructive,
                isDisabled: isCleaning || hasActiveWriteTask,
                isSubmitting: isCleaning
            ) {
                let capturedOptions = options
                Task { await onConfirm(capturedOptions) }
            }
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.sm) {
                Toggle(
                    String(
                        localized: "settings.clean_data.preserve_backups",
                        defaultValue: "Preserve pre-edit configuration backups"
                    ),
                    isOn: $options.preserveBackups
                )

                Toggle(
                    String(
                        localized: "settings.clean_data.remove_fence",
                        defaultValue: "Remove CmdRack 4-line fenced block from target .zshrc"
                    ),
                    isOn: $options.removeShellFence
                )

                if options.removeShellFence {
                    Toggle(
                        String(
                            localized: "settings.clean_data.allow_symlink",
                            defaultValue: "Follow dotfiles symlink if target .zshrc is a symbolic link"
                        ),
                        isOn: $options.allowSymlinkTargetWrite
                    )
                    .padding(.leading, RackSpacing.lg)
                }

                Toggle(
                    String(
                        localized: "settings.clean_data.unregister_claude",
                        defaultValue: "Also remove 'cmdrack' entry from Claude Desktop config"
                    ),
                    isOn: $options.unregisterClaudeDesktop
                )
            }
        }
    }
}
