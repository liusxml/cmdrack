import RackCore
import SwiftUI

/// Unified Claude Desktop lossless JSON Diff & JSONC degradation confirmation sheet.
struct MCPDesktopConfigSheet: View {
    @Bindable var store: AIMCPStore
    let pending: PendingClaudeDesktopSheet

    private var primaryAction: RackSheetPrimaryAction? {
        guard case .ready = pending.preview else { return nil }
        return RackSheetPrimaryAction(
            pending.kind == .register
                ? String(
                    localized: "mcp.claude_sheet.confirm_register",
                    defaultValue: "Backup & Register",
                    table: "AuxViews"
                )
                : String(
                    localized: "mcp.claude_sheet.confirm_unregister",
                    defaultValue: "Backup & Remove",
                    table: "AuxViews"
                ),
            role: pending.kind == .unregister ? .destructive : nil,
            accessibilityID: "cmdrack.mcp.confirmClaudeWrite",
            isDisabled: !store.canApplyPendingClaudeMutation,
            isSubmitting: store.isMutatingClaudeDesktop
        ) {
            Task { await store.confirmPendingClaudeMutation() }
        }
    }

    var body: some View {
        RackSheetScaffold(
            title: pending.kind == .register
                ? String(
                    localized: "mcp.claude_sheet.register_title",
                    defaultValue: "Register CmdRack in Claude Desktop",
                    table: "AuxViews"
                )
                : String(
                    localized: "mcp.claude_sheet.unregister_title",
                    defaultValue: "Unregister CmdRack from Claude Desktop",
                    table: "AuxViews"
                ),
            subtitle: configTargetPath,
            isMonospacedSubtitle: true,
            systemImage: pending.kind == .register ? "checkmark.shield.fill" : "trash.circle.fill",
            tone: pending.kind == .register ? .accent : .warning,
            sizing: .wide,
            cancel: RackSheetCancelAction(
                String(localized: "aux.common.close", defaultValue: "Close", table: "AuxViews"),
                isDisabled: store.isMutatingClaudeDesktop
            ) {
                store.pendingClaudeSheet = nil
            },
            primary: primaryAction
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                if pending.isSymlinkTarget, let target = pending.symlinkTarget {
                    VStack(alignment: .leading, spacing: RackSpacing.xs) {
                        RackInlineBanner(
                            severity: .warning,
                            style: .insetCard,
                            title: String(
                                localized: "mcp.claude_sheet.symlink_title",
                                defaultValue: "Configuration Symlink Detected",
                                table: "AuxViews"
                            ),
                            message: String(
                                localized: "mcp.claude_sheet.symlink_desc",
                                defaultValue:
                                    "claude_desktop_config.json is a symlink to \(target). Confirm writing to the resolved target with automatic backup.",
                                table: "AuxViews"
                            ),
                            symbolName: "link"
                        )

                        Toggle(
                            String(
                                localized: "mcp.claude_sheet.symlink_confirm",
                                defaultValue: "Allow writing directly to symlink target (backup preserved)",
                                table: "AuxViews"
                            ),
                            isOn: $store.allowClaudeSymlinkTargetWrite
                        )
                    }
                }

                switch pending.preview {
                case let .ready(change):
                    VStack(alignment: .leading, spacing: RackSpacing.xs) {
                        Text(
                            String(
                                localized: "mcp.claude_sheet.diff_heading",
                                defaultValue: "Unified Diff Preview (timestamped backup created before atomic write)",
                                table: "AuxViews"
                            )
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                        if change.hasChanges {
                            RackCodeContainer(minHeight: 150, axes: .horizontal) {
                                RackUnifiedDiffView(diffText: change.unifiedDiff)
                            }
                        } else {
                            RackCodeContainer(
                                text: "",
                                emptyPlaceholder: String(
                                    localized: "mcp.claude_sheet.no_changes",
                                    defaultValue: "No changes required — Claude Desktop config is already up to date.",
                                    table: "AuxViews"
                                ),
                                minHeight: 90,
                                axes: .horizontal
                            )
                        }
                    }

                case let .degradedToSnippet(reason, snippet, configURL):
                    VStack(alignment: .leading, spacing: RackSpacing.sm) {
                        RackInlineBanner(
                            severity: .warning,
                            style: .insetCard,
                            message: degradationReasonText(for: reason)
                        )

                        RackCodeContainer(text: snippet.snippet, minHeight: 120, axes: .horizontal)

                        HStack(spacing: RackSpacing.xs) {
                            Button {
                                store.copySnippet(snippet.snippet, clientName: "Claude Desktop")
                            } label: {
                                Label(
                                    String(
                                        localized: "mcp.snippets.copy_snippet",
                                        defaultValue: "Copy Snippet",
                                        table: "AuxViews"
                                    ),
                                    systemImage: "doc.on.doc"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)

                            Button {
                                store.revealPathOrDirectoryInFinder(
                                    fileURL: configURL,
                                    directoryURL: configURL.deletingLastPathComponent()
                                )
                            } label: {
                                Label(
                                    String(
                                        localized: "aux.common.reveal_in_finder",
                                        defaultValue: "Reveal in Finder",
                                        table: "AuxViews"
                                    ),
                                    systemImage: "folder"
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        }
                    }
                }
            }
        }
    }

    private var configTargetPath: String {
        switch pending.preview {
        case let .ready(change):
            change.targetPath
        case let .degradedToSnippet(_, _, configURL):
            configURL.path
        }
    }

    private func degradationReasonText(for reason: ClaudeDesktopDegradationReason) -> String {
        switch reason {
        case .jsoncCommentsDetected:
            String(
                localized: "mcp.claude_sheet.degraded.jsonc",
                defaultValue:
                    "Automatic merge was skipped because claude_desktop_config.json contains JSONC comments (// or /* */). Copy the snippet below and merge manually to preserve your comments.",
                table: "AuxViews"
            )
        case .malformedJSON:
            String(
                localized: "mcp.claude_sheet.degraded.malformed",
                defaultValue:
                    "Automatic merge was skipped because claude_desktop_config.json is not valid strict JSON. Fix the JSON syntax or paste the snippet manually.",
                table: "AuxViews"
            )
        case .nonObjectRoot:
            String(
                localized: "mcp.claude_sheet.degraded.non_object",
                defaultValue:
                    "Automatic merge was skipped because the root of claude_desktop_config.json is not a JSON object.",
                table: "AuxViews"
            )
        case .invalidMCPServersNode:
            String(
                localized: "mcp.claude_sheet.degraded.invalid_servers",
                defaultValue:
                    "Automatic merge was skipped because the existing mcpServers field is not a JSON object.",
                table: "AuxViews"
            )
        }
    }
}
