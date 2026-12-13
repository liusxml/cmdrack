import AppKit
import RackCore
import SwiftUI

struct AIMCPView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var store = AIMCPStore()

    var body: some View {
        VStack(spacing: 0) {
            headerChrome
            Divider()

            if let errorMessage = store.errorBannerMessage {
                errorBanner(message: errorMessage)
            }
            if let statusMessage = store.statusBannerMessage {
                statusBanner(message: statusMessage)
            }

            if store.isLoading && store.clientSnippets.isEmpty {
                loadingState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if store.auditReport.hasBrewMCPOverlapRisk {
                            brewMCPOverlapWarningBanner
                        }

                        installHealthAndAuditCard
                        cliSymlinkAndSkillCard
                        mcpClientIntegrationsCard
                        mcpToolDocumentationCard
                        mcpAuditLogCard
                    }
                    .padding(20)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            await store.bind(to: appState)
        }
        .onDisappear {
            store.stopListening()
        }
        .onChange(of: appState.refreshTrigger) { _, _ in
            guard appState.selectedSection == .aiMCP else { return }
            Task { await store.refresh() }
        }
        .onChange(of: appState.foregroundRefreshToken) { _, _ in
            Task { await store.refresh() }
        }
        .sheet(item: $store.pendingClaudeSheet) { pending in
            ClaudeDesktopConfigSheet(store: store, pending: pending)
        }
    }

    // MARK: - Header Control Chrome (Liquid Glass on Chrome Only)

    private var headerChrome: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(
                    String(
                        localized: "mcp.header.title",
                        defaultValue: "AI · MCP & Read-Only CLI",
                        table: "AuxViews"
                    )
                )
                .font(.title2.weight(.semibold))

                Text(
                    String(
                        localized: "mcp.header.subtitle",
                        defaultValue:
                            "Low-noise dual-track AI integration: SKILL.md + cmdrack --json for Coding Agents, and 4 read-only/plan MCP tools for desktop clients.",
                        table: "AuxViews"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        store.exportSkillMarkdownWithSavePanel()
                    } label: {
                        Label(
                            String(
                                localized: "mcp.action.export_skill",
                                defaultValue: "Export SKILL.md…",
                                table: "AuxViews"
                            ),
                            systemImage: "square.and.arrow.up"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("cmdrack.mcp.exportSkill")

                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Label(
                            String(localized: "mcp.action.reaudit", defaultValue: "Re-Audit", table: "AuxViews"),
                            systemImage: "arrow.clockwise"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(AIMCPChromePill(reduceTransparency: reduceTransparency))
                    .disabled(store.isLoading)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Banners & Loading State

    private var brewMCPOverlapWarningBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(
                    String(
                        localized: "mcp.overlap.title",
                        defaultValue: "Homebrew brew mcp-server Overlap Detected",
                        table: "AuxViews"
                    )
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            }

            Text(
                String(
                    localized: "mcp.overlap.description",
                    defaultValue:
                        "Running brew mcp-server alongside CmdRack MCP can cause AI clients to install language runtimes via Homebrew and bypass vfox guardrails. Consider disabling brew mcp-server in the affected client config(s).",
                    table: "AuxViews"
                )
            )
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)

            ForEach(Array(store.auditReport.brewMCPOverlaps.enumerated()), id: \.offset) { _, finding in
                HStack(spacing: 10) {
                    Text("\(finding.client.displayName) · \(finding.serverName)")
                        .font(.caption.weight(.semibold))
                    Text(finding.configPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        let url = URL(fileURLWithPath: finding.configPath)
                        store.revealPathOrDirectoryInFinder(
                            fileURL: url,
                            directoryURL: url.deletingLastPathComponent()
                        )
                    } label: {
                        Text(
                            String(
                                localized: "aux.common.reveal_in_finder",
                                defaultValue: "Reveal in Finder",
                                table: "AuxViews"
                            )
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.orange.opacity(0.35), lineWidth: 1)
        }
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button {
                Task { await store.refresh() }
            } label: {
                Text(String(localized: "aux.common.retry", defaultValue: "Retry", table: "AuxViews"))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.red.opacity(0.1))
    }

    private func statusBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            if let exportedURL = store.lastExportedSkillURL {
                Button {
                    store.revealPathOrDirectoryInFinder(
                        fileURL: exportedURL,
                        directoryURL: exportedURL.deletingLastPathComponent()
                    )
                } label: {
                    Text(
                        String(
                            localized: "aux.common.reveal_in_finder",
                            defaultValue: "Reveal in Finder",
                            table: "AuxViews"
                        )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }
            Button {
                store.dismissStatusBanner()
            } label: {
                Image(systemName: "xmark")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "aux.common.dismiss", defaultValue: "Dismiss", table: "AuxViews"))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(.green.opacity(0.1))
    }

    private var loadingState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(
                String(
                    localized: "mcp.loading",
                    defaultValue: "Auditing app install location, AI client configs, and MCP logs…",
                    table: "AuxViews"
                )
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Section 1: App Install Location Health & Registered Client Audit

    private var installHealthAndAuditCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label(
                    String(
                        localized: "mcp.health.title",
                        defaultValue: "Host App Install Location & Registered Client Audit",
                        table: "AuxViews"
                    ),
                    systemImage: "checkmark.shield.fill"
                )
                .font(.headline)

                Spacer()

                if store.isInstallLocationSupported {
                    Label(
                        String(
                            localized: "mcp.health.location_ok",
                            defaultValue: "Supported Applications Path",
                            table: "AuxViews"
                        ),
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.green.opacity(0.14), in: Capsule())
                } else {
                    Label(
                        String(
                            localized: "mcp.health.location_warning",
                            defaultValue: "Move to /Applications",
                            table: "AuxViews"
                        ),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.orange.opacity(0.14), in: Capsule())
                }
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        String(
                            localized: "mcp.health.current_bundle",
                            defaultValue: "Running Bundle Path",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                    Text(store.currentHostBundleURL.path)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                }

                Spacer()

                if !store.isInstallLocationSupported {
                    Button {
                        store.openApplicationsFolder()
                    } label: {
                        Label(
                            String(
                                localized: "mcp.health.open_applications",
                                defaultValue: "Open /Applications",
                                table: "AuxViews"
                            ),
                            systemImage: "folder"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(10)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )

            if !store.isInstallLocationSupported {
                Text(
                    String(
                        localized: "mcp.health.location_explanation",
                        defaultValue:
                            "MCP client registration and the cmdrack CLI symlink require CmdRack.app to live in /Applications/ or ~/Applications/ so registered paths never point to temporary DMG mounts or build directories.",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }

            if store.auditReport.entries.isEmpty {
                Text(
                    String(
                        localized: "mcp.health.no_client_configs",
                        defaultValue:
                            "No existing Claude Desktop, Cursor, Claude Code, Codex CLI, or Windsurf config files were found on disk.",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(store.auditReport.entries.enumerated()), id: \.offset) { _, entry in
                        clientAuditRow(entry)
                    }
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func clientAuditRow(_ entry: RegisteredClientAuditEntry) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(entry.client.displayName)
                        .font(.callout.weight(.semibold))
                    healthBadge(for: entry.health)
                }
                Text(entry.configPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let registeredPath = entry.registeredCommandPath {
                    Text(
                        String(
                            localized: "mcp.audit.registered_path",
                            defaultValue: "Binary: \(registeredPath)",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            Button {
                let url = URL(fileURLWithPath: entry.configPath)
                store.revealPathOrDirectoryInFinder(fileURL: url, directoryURL: url.deletingLastPathComponent())
            } label: {
                Image(systemName: "folder")
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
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
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func healthBadge(for health: RegisteredConfigHealth) -> some View {
        let label: String
        let color: Color
        switch health {
        case .healthy:
            label = String(localized: "mcp.health.badge.healthy", defaultValue: "Healthy", table: "AuxViews")
            color = .green
        case .notConfigured:
            label = String(
                localized: "mcp.health.badge.not_configured",
                defaultValue: "Not Configured",
                table: "AuxViews"
            )
            color = .secondary
        case .missingBinary:
            label = String(
                localized: "mcp.health.badge.missing_binary",
                defaultValue: "Missing Binary",
                table: "AuxViews"
            )
            color = .red
        case .unsupportedInstallLocation:
            label = String(
                localized: "mcp.health.badge.unsupported_location",
                defaultValue: "Unsupported Location",
                table: "AuxViews"
            )
            color = .orange
        case .staleBundlePath:
            label = String(localized: "mcp.health.badge.stale_path", defaultValue: "Stale Path", table: "AuxViews")
            color = .orange
        case .unparseableConfig:
            label = String(
                localized: "mcp.health.badge.unparseable",
                defaultValue: "JSONC / Unparseable",
                table: "AuxViews"
            )
            color = .orange
        }

        return Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }

    // MARK: - Section 2: cmdrack CLI Symlink & Coding Agent SKILL.md

    private var cliSymlinkAndSkillCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Label(
                    String(
                        localized: "mcp.cli_skill.title",
                        defaultValue: "Coding Agent Track: cmdrack CLI & SKILL.md",
                        table: "AuxViews"
                    ),
                    systemImage: "terminal.fill"
                )
                .font(.headline)

                Spacer()

                Text(
                    String(
                        localized: "mcp.cli_skill.zero_mcp_badge",
                        defaultValue: "0 Persistent MCP Tokens",
                        table: "AuxViews"
                    )
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.6), in: Capsule())
            }

            // CLI Symlink Switch Row
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(
                        String(
                            localized: "mcp.symlink.title",
                            defaultValue: "Install cmdrack CLI Symlink",
                            table: "AuxViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    Text(symlinkDescriptionText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                if store.isUpdatingSymlink {
                    ProgressView()
                        .controlSize(.small)
                }

                Toggle(
                    String(
                        localized: "mcp.symlink.title",
                        defaultValue: "Install cmdrack CLI Symlink",
                        table: "AuxViews"
                    ),
                    isOn: Binding(
                        get: { store.isCLISymlinkActive },
                        set: { enabled in
                            Task { await store.setCLISymlinkEnabled(enabled) }
                        }
                    )
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(store.isUpdatingSymlink || (!store.isCLISymlinkActive && !store.canPerformHostRegistration))
                .accessibilityIdentifier("cmdrack.mcp.cliSymlinkToggle")
            }
            .padding(12)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )

            // SKILL.md Preview + Copy + Export
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text(
                        String(
                            localized: "mcp.skill.heading",
                            defaultValue: "Coding Agent SKILL.md (~30 lines)",
                            table: "AuxViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    Spacer()

                    Button {
                        store.copySkillMarkdown()
                    } label: {
                        Label(
                            String(
                                localized: "mcp.skill.copy",
                                defaultValue: "Copy SKILL.md",
                                table: "AuxViews"
                            ),
                            systemImage: "doc.on.doc"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)

                    Button {
                        store.exportSkillMarkdownWithSavePanel()
                    } label: {
                        Label(
                            String(
                                localized: "mcp.skill.export",
                                defaultValue: "Export…",
                                table: "AuxViews"
                            ),
                            systemImage: "square.and.arrow.up"
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }

                ScrollView([.vertical, .horizontal]) {
                    Text(store.skillMarkdown)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 155)
                .background(
                    Color(nsColor: .textBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.separator, lineWidth: 0.75)
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var symlinkDescriptionText: String {
        guard let status = store.cliSymlinkStatus else {
            return String(
                localized: "mcp.symlink.default_desc",
                defaultValue:
                    "Creates /opt/homebrew/bin/cmdrack (falling back to ~/.local/bin/cmdrack) pointing to the embedded cmdrack binary.",
                table: "AuxViews"
            )
        }

        if let activeURL = status.activeManagedSymlinkURL {
            let activeState = (activeURL == status.primaryURL) ? status.primaryState : status.fallbackState
            if case let .managedSymlink(_, isExecutable, matchesExpected) = activeState {
                if !isExecutable {
                    return String(
                        localized: "mcp.symlink.broken_desc",
                        defaultValue:
                            "Symlink at \(activeURL.path) points to a missing or non-executable binary. Re-enable to repair.",
                        table: "AuxViews"
                    )
                }
                if matchesExpected == false {
                    return String(
                        localized: "mcp.symlink.stale_desc",
                        defaultValue:
                            "Symlink at \(activeURL.path) points to a different CmdRack.app location. Re-enable to update.",
                        table: "AuxViews"
                    )
                }
            }
            return String(
                localized: "mcp.symlink.active_desc",
                defaultValue: "Active symlink at \(activeURL.path).",
                table: "AuxViews"
            )
        }
        switch status.primaryState {
        case .unrelatedFile, .unrelatedSymlink:
            return String(
                localized: "mcp.symlink.conflict_desc",
                defaultValue:
                    "An unrelated non-CmdRack file exists at \(status.primaryURL.path). CmdRack will not overwrite it.",
                table: "AuxViews"
            )
        case .notPresent, .managedSymlink:
            break
        }
        return String(
            localized: "mcp.symlink.inactive_desc",
            defaultValue:
                "Links \(status.primaryURL.path) (or fallback \(status.fallbackURL.path)) to the embedded cmdrack binary.",
            table: "AuxViews"
        )
    }

    // MARK: - Section 3: Desktop MCP Clients (Claude Desktop + Manual Snippets)

    private var mcpClientIntegrationsCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(
                String(
                    localized: "mcp.clients.title",
                    defaultValue: "MCP Client Integrations",
                    table: "AuxViews"
                ),
                systemImage: "cable.connector"
            )
            .font(.headline)

            // Claude Desktop Automated Lossless Standard-JSON Registration
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Claude Desktop")
                                .font(.subheadline.weight(.semibold))
                            Text(
                                String(
                                    localized: "mcp.claude.lossless_badge",
                                    defaultValue: "Lossless JSON Merge + Diff",
                                    table: "AuxViews"
                                )
                            )
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                        Text(appState.paths.claudeDesktopConfigURL.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    Spacer()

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
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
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
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.isMutatingClaudeDesktop)
                        .accessibilityIdentifier("cmdrack.mcp.unregisterClaude")
                    }

                    Button {
                        let url = appState.paths.claudeDesktopConfigURL
                        store.revealPathOrDirectoryInFinder(fileURL: url, directoryURL: url.deletingLastPathComponent())
                    } label: {
                        Image(systemName: "folder")
                            .frame(width: 36, height: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel(
                        String(
                            localized: "aux.common.reveal_in_finder",
                            defaultValue: "Reveal in Finder",
                            table: "AuxViews"
                        )
                    )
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
            }
            .padding(12)
            .background(
                Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )

            Divider()

            // Cursor / Claude Code / Codex CLI / Windsurf Snippets
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text(
                        String(
                            localized: "mcp.snippets.heading",
                            defaultValue: "Copyable MCP Snippets & CLI Commands",
                            table: "AuxViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    Spacer()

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
                    .frame(width: 360)
                }

                if let snippet = store.selectedManualSnippet {
                    HStack(spacing: 8) {
                        Text(snippet.title)
                            .font(.caption.weight(.semibold))

                        Text(formatBadgeLabel(for: snippet.format))
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())

                        Spacer()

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
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderedProminent)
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
                            .frame(minHeight: 36)
                            .padding(.horizontal, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                    }

                    ScrollView([.vertical, .horizontal]) {
                        Text(snippet.snippet)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 112)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.separator, lineWidth: 0.75)
                    }
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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

    // MARK: - Section 4: Read-Only Documentation Cards for the 4 MCP Tools

    private var mcpToolDocumentationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(
                    String(
                        localized: "mcp.tools.title",
                        defaultValue: "Embedded MCP Server Surface (4 Tools · 0 Resources)",
                        table: "AuxViews"
                    ),
                    systemImage: "wrench.and.screwdriver.fill"
                )
                .font(.headline)

                Spacer()

                Text(
                    String(
                        localized: "mcp.tools.budget_badge",
                        defaultValue: "Schema < 1,000 tokens · Response <= 8 KB · No sudo",
                        table: "AuxViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            LazyVGrid(
                columns: [
                    GridItem(.adaptive(minimum: 320, maximum: 520), spacing: 12)
                ],
                spacing: 12
            ) {
                ForEach(store.mcpToolDocs) { tool in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(tool.name)
                                .font(.subheadline.monospaced().weight(.bold))
                            Spacer()
                            Text(
                                tool.readOnlyHint
                                    ? String(
                                        localized: "mcp.tools.badge.readonly",
                                        defaultValue: "readOnly",
                                        table: "AuxViews"
                                    )
                                    : String(
                                        localized: "mcp.tools.badge.plan_only",
                                        defaultValue: "planOnly",
                                        table: "AuxViews"
                                    )
                            )
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(tool.readOnlyHint ? .green : .blue)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                (tool.readOnlyHint ? Color.green : Color.blue).opacity(0.14),
                                in: Capsule()
                            )
                        }

                        Text(tool.parametersSummary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)

                        Text(tool.description)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(tool.outputContract)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .background(
                        Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Section 5: mcp.jsonl Sanitized Audit Log Viewer

    private var mcpAuditLogCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label(
                    String(
                        localized: "mcp.audit.title",
                        defaultValue: "Sanitized MCP Audit Log (mcp.jsonl)",
                        table: "AuxViews"
                    ),
                    systemImage: "list.bullet.rectangle"
                )
                .font(.headline)

                Spacer()

                Picker(
                    String(localized: "mcp.audit.tool_filter", defaultValue: "Tool", table: "AuxViews"),
                    selection: $store.auditToolFilter
                ) {
                    Text(String(localized: "mcp.audit.filter.all_tools", defaultValue: "All Tools", table: "AuxViews"))
                        .tag("all")
                    ForEach(store.mcpToolDocs) { tool in
                        Text(tool.name).tag(tool.name)
                    }
                }
                .frame(width: 190)

                Picker(
                    String(localized: "mcp.audit.status_filter", defaultValue: "Status", table: "AuxViews"),
                    selection: $store.auditStatusFilter
                ) {
                    ForEach(MCPAuditStatusFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
            }

            HStack(spacing: 8) {
                Text(store.mcpLogFilePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Button {
                    store.refreshAuditLogOnly()
                } label: {
                    Label(
                        String(localized: "mcp.audit.refresh", defaultValue: "Refresh Log", table: "AuxViews"),
                        systemImage: "arrow.clockwise"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)

                Button {
                    store.copyAuditLogSummary()
                } label: {
                    Label(
                        String(localized: "mcp.audit.copy_log", defaultValue: "Copy Log", table: "AuxViews"),
                        systemImage: "doc.on.doc"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(store.filteredAuditLogEntries.isEmpty)

                Button {
                    store.revealMCPLogInFinder()
                } label: {
                    Label(
                        String(
                            localized: "aux.common.reveal_in_finder",
                            defaultValue: "Reveal in Finder",
                            table: "AuxViews"
                        ),
                        systemImage: "folder"
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }

            if store.filteredAuditLogEntries.isEmpty {
                ContentUnavailableView(
                    String(
                        localized: "mcp.audit.empty.title",
                        defaultValue: "No MCP Tool Calls Recorded",
                        table: "AuxViews"
                    ),
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(
                        String(
                            localized: "mcp.audit.empty.desc",
                            defaultValue:
                                "Redacted tool invocations appended by cmdrack mcp-server will appear here with correlation IDs and latency.",
                            table: "AuxViews"
                        )
                    )
                )
                .frame(maxWidth: .infinity, minHeight: 130)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(Array(store.filteredAuditLogEntries.enumerated()), id: \.offset) { _, entry in
                        auditEntryRow(entry)
                    }
                }
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func auditEntryRow(_ entry: MCPLogEntry) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(entry.ok ? .green : .red)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(entry.tool)
                        .font(.caption.monospaced().weight(.semibold))

                    if let errorCode = entry.errorCode, !entry.ok {
                        Text(errorCode)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.red)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.red.opacity(0.14), in: Capsule())
                    }

                    if entry.truncated {
                        Text(
                            String(
                                localized: "mcp.audit.truncated_badge",
                                defaultValue: "Truncated",
                                table: "AuxViews"
                            )
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.orange.opacity(0.14), in: Capsule())
                    }

                    Text("\(entry.durationMS) ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(String(entry.correlationID.uuidString.lowercased().prefix(8)))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)

                    Text(entry.timestamp.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text(CredentialRedactor.redact(entry.summary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Claude Desktop Unified Diff & JSONC Fallback Sheet

private struct ClaudeDesktopConfigSheet: View {
    @Bindable var store: AIMCPStore
    let pending: PendingClaudeDesktopSheet

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: pending.kind == .register ? "checkmark.shield.fill" : "trash.circle.fill")
                    .font(.title2)
                    .foregroundStyle(pending.kind == .register ? Color.accentColor : Color.orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        pending.kind == .register
                            ? String(
                                localized: "mcp.claude_sheet.register_title",
                                defaultValue: "Register CmdRack in Claude Desktop",
                                table: "AuxViews"
                            )
                            : String(
                                localized: "mcp.claude_sheet.unregister_title",
                                defaultValue: "Unregister CmdRack from Claude Desktop",
                                table: "AuxViews"
                            )
                    )
                    .font(.headline)

                    Text(configTargetPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            if pending.isSymlinkTarget, let target = pending.symlinkTarget {
                VStack(alignment: .leading, spacing: 6) {
                    Label(
                        String(
                            localized: "mcp.claude_sheet.symlink_title",
                            defaultValue: "Configuration Symlink Detected",
                            table: "AuxViews"
                        ),
                        systemImage: "link"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)

                    Text(
                        String(
                            localized: "mcp.claude_sheet.symlink_desc",
                            defaultValue:
                                "claude_desktop_config.json is a symlink to \(target). Confirm writing to the resolved target with automatic backup.",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption)

                    Toggle(
                        String(
                            localized: "mcp.claude_sheet.symlink_confirm",
                            defaultValue: "Allow writing directly to symlink target (backup preserved)",
                            table: "AuxViews"
                        ),
                        isOn: $store.allowClaudeSymlinkTargetWrite
                    )
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            switch pending.preview {
            case let .ready(change):
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        String(
                            localized: "mcp.claude_sheet.diff_heading",
                            defaultValue: "Unified Diff Preview (timestamped backup created before atomic write)",
                            table: "AuxViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                    ScrollView([.vertical, .horizontal]) {
                        if change.hasChanges {
                            MCPDiffCodeView(diffText: change.unifiedDiff)
                        } else {
                            Text(
                                String(
                                    localized: "mcp.claude_sheet.no_changes",
                                    defaultValue: "No changes required — Claude Desktop config is already up to date.",
                                    table: "AuxViews"
                                )
                            )
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(10)
                        }
                    }
                    .frame(height: 220)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.separator, lineWidth: 0.75)
                    }
                }

            case let .degradedToSnippet(reason, snippet, configURL):
                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        degradationReasonText(for: reason),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)

                    ScrollView([.vertical, .horizontal]) {
                        Text(snippet.snippet)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                    .background(
                        Color(nsColor: .textBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.separator, lineWidth: 0.75)
                    }

                    HStack(spacing: 10) {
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
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderedProminent)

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
                            .frame(minHeight: 36)
                            .padding(.horizontal, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    store.pendingClaudeSheet = nil
                } label: {
                    Text(String(localized: "aux.common.close", defaultValue: "Close", table: "AuxViews"))
                        .frame(minWidth: 78, minHeight: 36)
                        .contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                .disabled(store.isMutatingClaudeDesktop)

                Spacer()

                if case .ready = pending.preview {
                    Button {
                        Task { await store.confirmPendingClaudeMutation() }
                    } label: {
                        Text(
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
                                )
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canApplyPendingClaudeMutation)
                    .accessibilityIdentifier("cmdrack.mcp.confirmClaudeWrite")
                }
            }
        }
        .padding(20)
        .frame(width: 620)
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

// MARK: - Unified Diff Renderer & Chrome Pill

private struct MCPDiffCodeView: View {
    let diffText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(diffText.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                Text(line.isEmpty ? " " : line)
                    .font(.caption.monospaced())
                    .foregroundStyle(color(for: line))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .background(background(for: line))
            }
        }
        .padding(.vertical, 6)
        .textSelection(.enabled)
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red
        }
        if line.hasPrefix("@@") {
            return .accentColor
        }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green.opacity(0.1)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red.opacity(0.1)
        }
        return .clear
    }
}

private struct AIMCPChromePill: ViewModifier {
    let reduceTransparency: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        } else {
            content
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

#Preview {
    AIMCPView()
        .environment(AppState.preview())
        .frame(width: 980, height: 760)
}
