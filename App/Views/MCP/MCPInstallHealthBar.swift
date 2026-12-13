import RackCore
import SwiftUI

/// Section 1: Host app install-location validation & registered AI client audit rows.
///
/// Uses stable composite row IDs (zero `id: \.offset`), WCAG AA `RackStatusBadge`, and `.contextMenu`.
struct MCPInstallHealthBar: View {
    @Bindable var store: AIMCPStore

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "mcp.health.title",
                defaultValue: "Host App Install Location & Registered Client Audit",
                table: "AuxViews"
            ),
            systemImage: "checkmark.shield.fill",
            trailing: {
                if store.isInstallLocationSupported {
                    RackStatusBadge(
                        String(
                            localized: "mcp.health.location_ok",
                            defaultValue: "Supported Applications Path",
                            table: "AuxViews"
                        ),
                        tone: .success,
                        systemImage: "checkmark.circle.fill"
                    )
                } else {
                    RackStatusBadge(
                        String(
                            localized: "mcp.health.location_warning",
                            defaultValue: "Move to /Applications",
                            table: "AuxViews"
                        ),
                        tone: .warning,
                        systemImage: "exclamationmark.triangle.fill"
                    )
                }
            }
        ) {
            HStack(alignment: .center, spacing: RackSpacing.sm) {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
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
                        .font(RackTypography.code)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }

                Spacer(minLength: RackSpacing.xs)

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
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(RackSpacing.sm)
            .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)

            if !store.isInstallLocationSupported {
                RackInlineBanner(
                    severity: .warning,
                    style: .insetCard,
                    message: String(
                        localized: "mcp.health.location_explanation",
                        defaultValue:
                            "MCP client registration and the cmdrack CLI symlink require CmdRack.app to live in /Applications/ or ~/Applications/ so registered paths never point to temporary DMG mounts or build directories.",
                        table: "AuxViews"
                    )
                )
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
                VStack(spacing: RackSpacing.xs) {
                    ForEach(store.auditReport.entries, id: \.stableID) { entry in
                        clientAuditRow(entry)
                    }
                }
            }
        }
    }

    private func clientAuditRow(_ entry: RegisteredClientAuditEntry) -> some View {
        HStack(spacing: RackSpacing.sm) {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                HStack(spacing: RackSpacing.xs) {
                    Text(entry.client.displayName)
                        .font(.callout.weight(.semibold))
                    healthBadge(for: entry.health)
                }

                Text(entry.configPath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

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
                    .textSelection(.enabled)
                }
            }

            Spacer(minLength: RackSpacing.xs)

            Button {
                let url = URL(fileURLWithPath: entry.configPath)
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
        .padding(.horizontal, RackSpacing.sm)
        .padding(.vertical, RackSpacing.xs)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
        .contextMenu {
            Button {
                let url = URL(fileURLWithPath: entry.configPath)
                store.revealPathOrDirectoryInFinder(fileURL: url, directoryURL: url.deletingLastPathComponent())
            } label: {
                Label(
                    String(
                        localized: "aux.common.reveal_in_finder", defaultValue: "Reveal in Finder", table: "AuxViews"),
                    systemImage: "folder"
                )
            }

            Button {
                store.copyText(
                    entry.configPath,
                    confirmationMessage: String(
                        localized: "mcp.status.path_copied",
                        defaultValue: "Copied configuration path to the clipboard.",
                        table: "AuxViews"
                    )
                )
            } label: {
                Label(
                    String(
                        localized: "mcp.action.copy_config_path", defaultValue: "Copy Config Path", table: "AuxViews"),
                    systemImage: "doc.on.doc"
                )
            }
        }
    }

    private func healthBadge(for health: RegisteredConfigHealth) -> some View {
        let label: String
        let tone: RackSemanticTone
        let symbol: String

        switch health {
        case .healthy:
            label = String(localized: "mcp.health.badge.healthy", defaultValue: "Healthy", table: "AuxViews")
            tone = .success
            symbol = "checkmark.circle.fill"
        case .notConfigured:
            label = String(
                localized: "mcp.health.badge.not_configured",
                defaultValue: "Not Configured",
                table: "AuxViews"
            )
            tone = .neutral
            symbol = "minus.circle"
        case .missingBinary:
            label = String(
                localized: "mcp.health.badge.missing_binary",
                defaultValue: "Missing Binary",
                table: "AuxViews"
            )
            tone = .destructive
            symbol = "xmark.octagon.fill"
        case .unsupportedInstallLocation:
            label = String(
                localized: "mcp.health.badge.unsupported_location",
                defaultValue: "Unsupported Location",
                table: "AuxViews"
            )
            tone = .warning
            symbol = "exclamationmark.triangle.fill"
        case .staleBundlePath:
            label = String(localized: "mcp.health.badge.stale_path", defaultValue: "Stale Path", table: "AuxViews")
            tone = .warning
            symbol = "clock.badge.exclamationmark"
        case .unparseableConfig:
            label = String(
                localized: "mcp.health.badge.unparseable",
                defaultValue: "JSONC / Unparseable",
                table: "AuxViews"
            )
            tone = .warning
            symbol = "doc.badge.ellipsis"
        }

        return RackStatusBadge(label, tone: tone, systemImage: symbol)
    }
}

private extension RegisteredClientAuditEntry {
    var stableID: String {
        "\(client.rawValue)|\(configPath)"
    }
}
