import RackCore
import SwiftUI

/// Section 2: Coding Agent track (`cmdrack` CLI symlink + expandable read-only `SKILL.md` preview).
///
/// Uses `RackAsyncToggle` (zero closure `Binding(get:set:)`), Category A native buttons, and a
/// horizontal-only `RackCodeContainer` with line-limit expansion (zero nested vertical `ScrollView`).
struct MCPCodingAgentCard: View {
    private static let collapsedLineLimit = 10

    @Bindable var store: AIMCPStore
    @State private var isSkillExpanded = false

    private var skillLines: [Substring] {
        store.skillMarkdown.split(separator: "\n", omittingEmptySubsequences: false)
    }

    private var hasCollapsedOverflow: Bool {
        skillLines.count > Self.collapsedLineLimit
    }

    private var displayedSkillMarkdown: String {
        guard !isSkillExpanded, hasCollapsedOverflow else {
            return store.skillMarkdown
        }
        return skillLines.prefix(Self.collapsedLineLimit).joined(separator: "\n")
    }

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "mcp.cli_skill.title",
                defaultValue: "Coding Agent Track: cmdrack CLI & SKILL.md",
                table: "AuxViews"
            ),
            systemImage: "terminal.fill",
            contentSpacing: RackSpacing.md,
            trailing: {
                RackStatusBadge(
                    String(
                        localized: "mcp.cli_skill.zero_mcp_badge",
                        defaultValue: "0 Persistent MCP Tokens",
                        table: "AuxViews"
                    ),
                    tone: .neutral,
                    systemImage: "bolt.horizontal"
                )
            }
        ) {
            symlinkRow
            skillPreviewSection
        }
    }

    private var symlinkRow: some View {
        HStack(alignment: .center, spacing: RackSpacing.sm) {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                Text(
                    String(
                        localized: "mcp.symlink.title",
                        defaultValue: "Install cmdrack CLI Symlink",
                        table: "AuxViews"
                    )
                )
                .font(RackTypography.cardTitle)

                Text(symlinkDescriptionText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: RackSpacing.xs)

            if store.isUpdatingSymlink {
                ProgressView()
                    .controlSize(.small)
            }

            RackAsyncToggle(
                String(
                    localized: "mcp.symlink.title",
                    defaultValue: "Install cmdrack CLI Symlink",
                    table: "AuxViews"
                ),
                isOn: store.isCLISymlinkActive,
                isDisabled: store.isUpdatingSymlink || (!store.isCLISymlinkActive && !store.canPerformHostRegistration),
                labelsHidden: true,
                controlSize: .regular
            ) { enabled in
                Task { await store.setCLISymlinkEnabled(enabled) }
            }
            .accessibilityIdentifier("cmdrack.mcp.cliSymlinkToggle")
        }
        .padding(RackSpacing.sm)
        .background(Color(nsColor: .controlBackgroundColor), in: RackRadius.controlShape)
    }

    private var skillPreviewSection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            HStack(spacing: RackSpacing.xs) {
                Text(
                    String(
                        localized: "mcp.skill.heading",
                        defaultValue: "Coding Agent SKILL.md (~30 lines)",
                        table: "AuxViews"
                    )
                )
                .font(RackTypography.cardTitle)

                Spacer()

                Button {
                    store.copySkillMarkdown()
                } label: {
                    Label(
                        String(localized: "mcp.skill.copy", defaultValue: "Copy SKILL.md", table: "AuxViews"),
                        systemImage: "doc.on.doc"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    store.requestSkillMarkdownExport()
                } label: {
                    Label(
                        String(localized: "mcp.skill.export", defaultValue: "Export…", table: "AuxViews"),
                        systemImage: "square.and.arrow.up"
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            RackCodeContainer(text: displayedSkillMarkdown, axes: [.horizontal])

            if hasCollapsedOverflow {
                Button {
                    isSkillExpanded.toggle()
                } label: {
                    Label(
                        isSkillExpanded
                            ? String(
                                localized: "terminal.preview.collapse",
                                defaultValue: "Show Fewer Lines",
                                table: "AuxViews"
                            )
                            : String(
                                localized: "terminal.preview.show_all",
                                defaultValue: "Show All (\(skillLines.count) lines)",
                                table: "AuxViews"
                            ),
                        systemImage: isSkillExpanded ? "chevron.up" : "chevron.down"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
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
}
