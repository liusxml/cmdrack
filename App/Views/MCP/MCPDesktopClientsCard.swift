import RackCore
import SwiftUI

/// Section 3: Desktop MCP client integrations (Claude Desktop lossless merge + copyable snippets).
///
/// Uses `ViewThatFits` so the 4-client selector never clips on `920 pt` windows, keeps all secondary
/// buttons `.bordered` (leaving `Export SKILL.md…` as the single primary CTA), and avoids nested
/// vertical `ScrollView`s inside `AIMCPView`.
struct MCPDesktopClientsCard: View {
    @Environment(AppShellState.self) private var appState
    @Bindable var store: AIMCPStore
    @State private var isCompactClaudeRow = false
    @State private var isCompactSnippetHeader = false

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "mcp.clients.title",
                defaultValue: "MCP Client Integrations",
                table: "AuxViews"
            ),
            systemImage: "cable.connector",
            contentSpacing: RackSpacing.md
        ) {
            claudeDesktopSection

            Divider()

            manualSnippetsSection
        }
    }

    // MARK: - Claude Desktop Automated Registration

    private var claudeDesktopSection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            if isCompactClaudeRow {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    claudeDesktopTitle
                    claudeDesktopActions
                }
            } else {
                HStack(alignment: .center, spacing: RackSpacing.sm) {
                    claudeDesktopTitle
                    Spacer(minLength: RackSpacing.xs)
                    claudeDesktopActions
                }
            }

            Text(
                String(
                    localized: "mcp.claude.note",
                    defaultValue:
                        "Previews a unified Diff and writes a timestamped backup before merging mcpServers.cmdrack. Files with JSONC comments degrade safely to copyable snippet guidance without modifying disk.",
                    table: "AuxViews"
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(RackSpacing.sm)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width < 560
        } action: { compact in
            if isCompactClaudeRow != compact {
                isCompactClaudeRow = compact
            }
        }
    }

    private var claudeDesktopTitle: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xxs) {
            HStack(spacing: RackSpacing.xs) {
                Text(verbatim: "Claude Desktop")
                    .font(RackTypography.cardTitle)

                RackStatusBadge(
                    String(
                        localized: "mcp.claude.lossless_badge",
                        defaultValue: "Lossless JSON Merge + Diff",
                        table: "AuxViews"
                    ),
                    tone: .accent,
                    systemImage: "doc.badge.gearshape"
                )
            }

            Text(appState.paths.claudeDesktopConfigURL.path)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private var claudeDesktopActions: some View {
        HStack(spacing: RackSpacing.xs) {
            Button {
                store.requestClaudeDesktopPreview(kind: .register)
            } label: {
                Label(
                    store.isClaudeDesktopRegistered
                        ? String(
                            localized: "mcp.claude.update_action",
                            defaultValue: "Update Registration…",
                            table: "AuxViews"
                        )
                        : String(
                            localized: "mcp.claude.register_action",
                            defaultValue: "Register Claude Desktop…",
                            table: "AuxViews"
                        ),
                    systemImage: "checkmark.circle"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(!store.canPerformHostRegistration || store.isMutatingClaudeDesktop)
            .accessibilityIdentifier("cmdrack.mcp.registerClaude")

            if store.isClaudeDesktopRegistered {
                Button(role: .destructive) {
                    store.requestClaudeDesktopPreview(kind: .unregister)
                } label: {
                    Text(
                        String(
                            localized: "mcp.claude.unregister_action",
                            defaultValue: "Unregister…",
                            table: "AuxViews"
                        )
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(store.isMutatingClaudeDesktop)
                .accessibilityIdentifier("cmdrack.mcp.unregisterClaude")
            }

            Button {
                let url = appState.paths.claudeDesktopConfigURL
                store.revealPathOrDirectoryInFinder(fileURL: url, directoryURL: url.deletingLastPathComponent())
            } label: {
                Image(systemName: "folder")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .rackTouchHitTarget()
            }
            .buttonStyle(RackPlainPressButtonStyle())
            .help(
                String(
                    localized: "aux.common.reveal_in_finder",
                    defaultValue: "Reveal in Finder",
                    table: "AuxViews"
                )
            )
            .accessibilityLabel(
                String(
                    localized: "aux.common.reveal_in_finder",
                    defaultValue: "Reveal in Finder",
                    table: "AuxViews"
                )
            )
        }
    }

    // MARK: - Copyable Manual Snippets (Adaptive Client Picker)

    private var manualSnippetsSection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            if isCompactSnippetHeader {
                VStack(alignment: .leading, spacing: RackSpacing.xs) {
                    manualSnippetsHeading
                    menuClientPicker
                }
            } else {
                HStack(spacing: RackSpacing.sm) {
                    manualSnippetsHeading
                    Spacer(minLength: RackSpacing.xs)
                    segmentedClientPicker
                }
            }

            if let snippet = store.selectedManualSnippet {
                HStack(spacing: RackSpacing.xs) {
                    Text(snippet.title)
                        .font(.caption.weight(.semibold))

                    RackStatusBadge(
                        formatBadgeLabel(for: snippet.format),
                        tone: .neutral,
                        systemImage: snippet.format == .shellCommand ? "terminal" : "curlybraces"
                    )

                    Spacer(minLength: RackSpacing.xs)

                    Button {
                        let textToCopy = snippet.cliCommand ?? snippet.snippet
                        store.copySnippet(textToCopy, clientName: snippet.client.displayName)
                    } label: {
                        Label(
                            snippet.format == .shellCommand
                                ? String(
                                    localized: "mcp.snippets.copy_command",
                                    defaultValue: "Copy Command",
                                    table: "AuxViews"
                                )
                                : String(
                                    localized: "mcp.snippets.copy_snippet",
                                    defaultValue: "Copy Snippet",
                                    table: "AuxViews"
                                ),
                            systemImage: "doc.on.doc"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("cmdrack.mcp.copySnippet")

                    Button {
                        store.revealPathOrDirectoryInFinder(
                            fileURL: snippet.suggestedConfigFileURL,
                            directoryURL: snippet.suggestedConfigDirectoryURL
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
                    .controlSize(.small)
                }

                RackCodeContainer(text: snippet.snippet, axes: [.horizontal])
            }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            proxy.size.width < 600
        } action: { compact in
            if isCompactSnippetHeader != compact {
                isCompactSnippetHeader = compact
            }
        }
    }

    private var manualSnippetsHeading: some View {
        Text(
            String(
                localized: "mcp.snippets.heading",
                defaultValue: "Copyable MCP Snippets & CLI Commands",
                table: "AuxViews"
            )
        )
        .font(RackTypography.cardTitle)
    }

    private var segmentedClientPicker: some View {
        Picker(
            String(localized: "mcp.snippets.client_picker", defaultValue: "Client", table: "AuxViews"),
            selection: $store.selectedManualClient
        ) {
            ForEach(AIMCPStore.manualSnippetClients, id: \.self) { client in
                Text(client.displayName).tag(client)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }

    private var menuClientPicker: some View {
        Picker(
            String(localized: "mcp.snippets.client_picker", defaultValue: "Client", table: "AuxViews"),
            selection: $store.selectedManualClient
        ) {
            ForEach(AIMCPStore.manualSnippetClients, id: \.self) { client in
                Text(client.displayName).tag(client)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
    }

    private func formatBadgeLabel(for format: AIClientSnippetFormat) -> String {
        switch format {
        case .json:
            "JSON"
        case .toml:
            "TOML"
        case .shellCommand:
            "CLI"
        }
    }
}
