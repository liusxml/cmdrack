import RackCore
import SwiftUI

/// Stage 2 Card A: installed local SDK versions with verb-first micro-copy (`Set Global`,
/// `Bind to Project`), unique per-version accessibility IDs, overflow `…` menu, and `.contextMenu`.
struct VfoxInstalledVersionsCard: View {
    let pluginRow: VfoxPluginRowItem
    let selectedProjectURL: URL?
    let isBusy: Bool
    let onSetGlobal: (String) -> Void
    let onBindProject: (String) -> Void
    let onUnsetGlobal: () -> Void
    let onUnsetProject: () -> Void
    let onReinstall: (String) -> Void
    let onUninstall: (String) -> Void
    let onCopyText: (String) -> Void
    let onOpenAvailableVersions: () -> Void

    var body: some View {
        let local = pluginRow.localEntry
        let installedVersions = local?.installedVersions ?? []

        RackSectionCard(
            title: String(
                localized: "vfox.matrix.title",
                defaultValue: "Installed Local Versions",
                table: "CoreViews"
            ),
            systemImage: "square.stack.3d.up",
            trailing: {
                if let active = local?.activeVersion, !active.isEmpty {
                    let scope = local?.activeScope ?? "global"
                    RackStatusBadge(
                        String(
                            localized: "vfox.matrix.active_badge",
                            defaultValue: "Active: \(active) (\(scope))",
                            table: "CoreViews"
                        ),
                        tone: .success,
                        systemImage: "checkmark.seal.fill"
                    )
                }
            }
        ) {
            if let required = local?.requiredVersion, !required.isEmpty {
                Text(
                    String(
                        localized: "vfox.matrix.required_hint",
                        defaultValue: "Project .vfox.toml requires: \(required)",
                        table: "CoreViews"
                    )
                )
                .font(RackTypography.code)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }

            if installedVersions.isEmpty {
                VStack(alignment: .leading, spacing: RackSpacing.sm) {
                    Text(
                        String(
                            localized: "vfox.matrix.empty",
                            defaultValue:
                                "No versions of '\(pluginRow.name)' are installed yet. Pick a remote version — installing your first version automatically runs vfox use -g.",
                            table: "CoreViews"
                        )
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    Button(
                        String(
                            localized: "vfox.tab.available",
                            defaultValue: "Available Versions",
                            table: "CoreViews"
                        ),
                        action: onOpenAvailableVersions
                    )
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
            } else {
                VStack(spacing: RackSpacing.xs) {
                    ForEach(installedVersions, id: \.self) { version in
                        VfoxInstalledVersionRow(
                            plugin: pluginRow.name,
                            version: version,
                            isActive: local?.activeVersion == version,
                            hasActiveVersion: !(local?.activeVersion?.isEmpty ?? true),
                            hasSelectedProject: selectedProjectURL != nil,
                            hasProjectRequirement: !(local?.requiredVersion?.isEmpty ?? true)
                                || local?.activeScope == "project",
                            isBusy: isBusy,
                            onSetGlobal: { onSetGlobal(version) },
                            onBindProject: { onBindProject(version) },
                            onUnsetGlobal: onUnsetGlobal,
                            onUnsetProject: onUnsetProject,
                            onReinstall: { onReinstall(version) },
                            onUninstall: { onUninstall(version) },
                            onCopyText: onCopyText
                        )
                    }
                }
            }
        }
    }
}

private struct VfoxInstalledVersionRow: View {
    let plugin: String
    let version: String
    let isActive: Bool
    let hasActiveVersion: Bool
    let hasSelectedProject: Bool
    let hasProjectRequirement: Bool
    let isBusy: Bool
    let onSetGlobal: () -> Void
    let onBindProject: () -> Void
    let onUnsetGlobal: () -> Void
    let onUnsetProject: () -> Void
    let onReinstall: () -> Void
    let onUninstall: () -> Void
    let onCopyText: (String) -> Void

    var body: some View {
        HStack(spacing: RackSpacing.xs) {
            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                .font(.callout)
                .foregroundStyle(isActive ? RackSemanticColor.success : .secondary)
                .accessibilityHidden(true)

            Text(version)
                .font(.callout.monospaced().weight(isActive ? .semibold : .regular))
                .foregroundStyle(.primary)
                .textSelection(.enabled)

            if isActive {
                RackStatusBadge(
                    String(localized: "vfox.badge.active", defaultValue: "Active", table: "CoreViews"),
                    tone: .success
                )
            }

            Spacer(minLength: RackSpacing.xs)

            Button(
                String(localized: "vfox.action.use_global", defaultValue: "Set Global", table: "CoreViews"),
                action: onSetGlobal
            )
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(isBusy)
            .help("vfox use -g \(plugin)@\(version)")
            .accessibilityIdentifier("cmdrack.vfox.useGlobal.\(version)")

            if hasSelectedProject {
                Button(
                    String(localized: "vfox.action.use_project", defaultValue: "Bind to Project", table: "CoreViews"),
                    action: onBindProject
                )
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(isBusy)
                .help("vfox use -p \(plugin)@\(version)")
                .accessibilityIdentifier("cmdrack.vfox.useProject.\(version)")
            }

            Menu {
                if hasActiveVersion {
                    Button(action: onUnsetGlobal) {
                        Label(
                            String(
                                localized: "vfox.action.unset_global",
                                defaultValue: "Unset Global",
                                table: "CoreViews"
                            ),
                            systemImage: "minus.circle"
                        )
                    }
                    .disabled(isBusy)
                }

                if hasSelectedProject && hasProjectRequirement {
                    Button(action: onUnsetProject) {
                        Label(
                            String(
                                localized: "vfox.action.unset_project",
                                defaultValue: "Unset Project",
                                table: "CoreViews"
                            ),
                            systemImage: "folder.badge.minus"
                        )
                    }
                    .disabled(isBusy)
                }

                Button(action: onReinstall) {
                    Label(
                        String(
                            localized: "vfox.action.reinstall_version",
                            defaultValue: "Reinstall Version",
                            table: "CoreViews"
                        ),
                        systemImage: "arrow.clockwise"
                    )
                }
                .disabled(isBusy)

                Divider()

                Button(role: .destructive, action: onUninstall) {
                    Label(
                        String(
                            localized: "vfox.action.uninstall_version",
                            defaultValue: "Uninstall…",
                            table: "CoreViews"
                        ),
                        systemImage: "trash"
                    )
                }
                .disabled(isBusy)

                Divider()

                Button {
                    onCopyText(version)
                } label: {
                    Label(
                        String(
                            localized: "vfox.action.copy_version",
                            defaultValue: "Copy Version",
                            table: "CoreViews"
                        ),
                        systemImage: "doc.on.doc"
                    )
                }

                Button {
                    onCopyText("vfox use -g \(plugin)@\(version)")
                } label: {
                    Label(
                        String(localized: "brew.action.copy_cli", defaultValue: "Copy CLI", table: "CoreViews"),
                        systemImage: "terminal"
                    )
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .rackTouchHitTarget()
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(
                String(localized: "brew.action.more", defaultValue: "More Actions", table: "CoreViews")
            )
        }
        .padding(.horizontal, RackSpacing.sm)
        .padding(.vertical, RackSpacing.xs)
        .background(.quaternary.opacity(0.28), in: RackRadius.controlShape)
        .contextMenu {
            Button(action: onSetGlobal) {
                Label(
                    String(localized: "vfox.action.use_global", defaultValue: "Set Global", table: "CoreViews"),
                    systemImage: "globe"
                )
            }
            .disabled(isBusy)

            if hasSelectedProject {
                Button(action: onBindProject) {
                    Label(
                        String(
                            localized: "vfox.action.use_project",
                            defaultValue: "Bind to Project",
                            table: "CoreViews"
                        ),
                        systemImage: "folder"
                    )
                }
                .disabled(isBusy)
            }

            if hasActiveVersion {
                Button(action: onUnsetGlobal) {
                    Label(
                        String(localized: "vfox.action.unset_global", defaultValue: "Unset Global", table: "CoreViews"),
                        systemImage: "minus.circle"
                    )
                }
                .disabled(isBusy)
            }

            if hasSelectedProject && hasProjectRequirement {
                Button(action: onUnsetProject) {
                    Label(
                        String(
                            localized: "vfox.action.unset_project",
                            defaultValue: "Unset Project",
                            table: "CoreViews"
                        ),
                        systemImage: "folder.badge.minus"
                    )
                }
                .disabled(isBusy)
            }

            Button(action: onReinstall) {
                Label(
                    String(
                        localized: "vfox.action.reinstall_version",
                        defaultValue: "Reinstall Version",
                        table: "CoreViews"
                    ),
                    systemImage: "arrow.clockwise"
                )
            }
            .disabled(isBusy)

            Divider()

            Button(role: .destructive, action: onUninstall) {
                Label(
                    String(
                        localized: "vfox.action.uninstall_version",
                        defaultValue: "Uninstall…",
                        table: "CoreViews"
                    ),
                    systemImage: "trash"
                )
            }
            .disabled(isBusy)

            Divider()

            Button {
                onCopyText(version)
            } label: {
                Label(
                    String(localized: "vfox.action.copy_version", defaultValue: "Copy Version", table: "CoreViews"),
                    systemImage: "doc.on.doc"
                )
            }
        }
    }
}
