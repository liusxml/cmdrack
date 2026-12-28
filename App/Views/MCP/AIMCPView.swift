import RackCore
import SwiftUI
import UniformTypeIdentifiers

/// Composition root for `AI · MCP` dual-track CLI & MCP client configuration.
///
/// The single primary CTA (`Export SKILL.md…`) lives in `MainShellView`'s Window Toolbar; export
/// uses non-blocking SwiftUI `.fileExporter` (`Transferable`) with zero `NSSavePanel.runModal()`.
struct AIMCPView: View {
    @Environment(AppShellState.self) private var appState

    @Bindable var store: AIMCPStore

    var body: some View {
        VStack(spacing: 0) {
            statusBanners

            if store.isLoading && store.clientSnippets.isEmpty {
                RackLoadingStateView(
                    String(
                        localized: "mcp.loading",
                        defaultValue: "Auditing app install location, AI client configs, and MCP logs…",
                        table: "AuxViews"
                    )
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: RackSpacing.lg) {
                        if store.auditReport.hasBrewMCPOverlapRisk {
                            brewMCPOverlapWarningCard
                        }

                        MCPInstallHealthBar(store: store)
                        MCPCodingAgentCard(store: store)
                        MCPDesktopClientsCard(store: store)
                        MCPToolsReferenceCard(tools: store.mcpToolDocs)
                        MCPAuditLogCard(store: store)
                    }
                    .padding(RackSpacing.lg)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fileExporter(
            isPresented: $store.isSkillExporterPresented,
            item: store.pendingSkillExportFile,
            contentTypes: [SkillMarkdownExportFile.markdownType, .plainText],
            defaultFilename: "SKILL.md"
        ) { result in
            store.handleSkillMarkdownExportResult(result)
        } onCancellation: {
            store.isSkillExporterPresented = false
        }
        .task {
            await store.activate(with: appState)
        }
        .rackSectionTriggers(
            appState: appState,
            section: .aiMCP,
            onRefresh: { await store.refresh() },
            onForegroundRefresh: { await store.refresh() }
        )
        .sheet(item: $store.pendingClaudeSheet) { pending in
            MCPDesktopConfigSheet(store: store, pending: pending)
        }
    }

    // MARK: - Top Status Banners

    @ViewBuilder
    private var statusBanners: some View {
        if let errorMessage = store.errorBannerMessage {
            RackInlineBanner(
                severity: .error,
                style: .topStrip,
                message: errorMessage,
                actionTitle: String(localized: "aux.common.retry", defaultValue: "Retry", table: "AuxViews"),
                onAction: {
                    Task { await store.refresh() }
                }
            )
        }

        if let statusMessage = store.statusBannerMessage {
            RackInlineBanner(
                severity: .success,
                style: .topStrip,
                message: statusMessage,
                actionTitle: store.lastExportedSkillURL == nil
                    ? nil
                    : String(
                        localized: "aux.common.reveal_in_finder",
                        defaultValue: "Reveal in Finder",
                        table: "AuxViews"
                    ),
                onAction: store.lastExportedSkillURL.map { exportedURL in
                    {
                        store.revealPathOrDirectoryInFinder(
                            fileURL: exportedURL,
                            directoryURL: exportedURL.deletingLastPathComponent()
                        )
                    }
                },
                onDismiss: {
                    store.dismissStatusBanner()
                }
            )
        }
    }

    // MARK: - Brew MCP Overlap Warning

    private var brewMCPOverlapWarningCard: some View {
        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            RackInlineBanner(
                severity: .warning,
                style: .insetCard,
                title: String(
                    localized: "mcp.overlap.title",
                    defaultValue: "Homebrew brew mcp-server Overlap Detected",
                    table: "AuxViews"
                ),
                message: String(
                    localized: "mcp.overlap.description",
                    defaultValue:
                        "Running brew mcp-server alongside CmdRack MCP can cause AI clients to install language runtimes via Homebrew and bypass vfox guardrails. Consider disabling brew mcp-server in the affected client config(s).",
                    table: "AuxViews"
                )
            )

            VStack(spacing: RackSpacing.xs) {
                ForEach(store.auditReport.brewMCPOverlaps, id: \.stableID) { finding in
                    HStack(spacing: RackSpacing.sm) {
                        Text(verbatim: "\(finding.client.displayName) · \(finding.serverName)")
                            .font(.caption.weight(.semibold))
                        Text(finding.configPath)
                            .font(RackTypography.code)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: RackSpacing.xs)
                        Button {
                            let url = URL(fileURLWithPath: finding.configPath)
                            store.revealPathOrDirectoryInFinder(
                                fileURL: url,
                                directoryURL: url.deletingLastPathComponent()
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
                    .padding(.horizontal, RackSpacing.sm)
                    .padding(.vertical, RackSpacing.xs)
                    .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
                }
            }
        }
    }
}

private extension BrewMCPOverlapFinding {
    var stableID: String {
        "\(client.rawValue)|\(configPath)|\(serverName)"
    }
}

#Preview("AI · MCP — Light (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .aiMCP
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.light)
}

#Preview("AI · MCP — Dark (1160×760)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .aiMCP
    return MainShellView()
        .environment(previewState)
        .frame(width: 1160, height: 760)
        .preferredColorScheme(.dark)
}

#Preview("AI · MCP — Narrow (920×620)") {
    let previewState = AppShellState.preview()
    previewState.selectedSection = .aiMCP
    return MainShellView()
        .environment(previewState)
        .frame(width: 920, height: 620)
        .preferredColorScheme(.light)
}
