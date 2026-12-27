import SwiftUI

/// Right-hand workbench header for the selected vfox plugin.
///
/// Pairs plugin title, double-coded installation badge, description, homepage link,
/// `Verify in New Terminal`, and an overflow `…` menu reserving Phase 6 / v0.2 slots.
struct VfoxPluginHeader: View {
    @Environment(\.openURL) private var openURL

    let pluginRow: VfoxPluginRowItem
    let isBusy: Bool
    let onVerifyInTerminal: () -> Void
    let onRefreshVersions: () -> Void
    let onUpdatePlugin: () -> Void
    let onRemovePlugin: () -> Void
    let onCopyPluginName: () -> Void
    var onOpenAdvancedWorkflows: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: RackSpacing.sm) {
            VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                HStack(spacing: RackSpacing.xs) {
                    Text(pluginRow.name)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)

                    if pluginRow.isInstalled {
                        RackStatusBadge(
                            String(
                                localized: "vfox.status.plugin_installed",
                                defaultValue: "Plugin Installed",
                                table: "CoreViews"
                            ),
                            tone: .success,
                            systemImage: "checkmark.circle.fill"
                        )
                    } else {
                        RackStatusBadge(
                            String(
                                localized: "vfox.status.plugin_not_installed",
                                defaultValue: "Not Installed",
                                table: "CoreViews"
                            ),
                            tone: .neutral
                        )
                    }
                }

                if !pluginRow.sanitizedFullDescription.isEmpty {
                    Text(pluginRow.sanitizedFullDescription)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !pluginRow.homepage.isEmpty {
                    if let url = RackURLValidator.validatedHTTPURL(from: pluginRow.homepage) {
                        Link(pluginRow.homepage, destination: url)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if !pluginRow.sanitizedHomepage.isEmpty {
                        Text(pluginRow.sanitizedHomepage)
                            .font(RackTypography.code)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
            }

            Spacer(minLength: RackSpacing.xs)

            if pluginRow.isInstalled {
                HStack(spacing: RackSpacing.xs) {
                    Button(action: onVerifyInTerminal) {
                        Label(
                            String(
                                localized: "vfox.action.verify_terminal",
                                defaultValue: "Verify in New Terminal",
                                table: "CoreViews"
                            ),
                            systemImage: "terminal"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .accessibilityIdentifier("cmdrack.vfox.verifyTerminal")

                    Menu {
                        VfoxInstalledPluginMenuItems(
                            isBusy: isBusy,
                            onRefreshVersions: onRefreshVersions,
                            onUpdatePlugin: onUpdatePlugin,
                            onRemovePlugin: onRemovePlugin
                        )

                        if let onOpenAdvancedWorkflows {
                            Button(action: onOpenAdvancedWorkflows) {
                                Label(
                                    String(
                                        localized: "vfox.adv.open_button",
                                        defaultValue: "Advanced Workflows…",
                                        table: "VfoxWorkbench"
                                    ),
                                    systemImage: "wrench.and.screwdriver"
                                )
                            }
                            .accessibilityIdentifier("cmdrack.vfox.advancedWorkflows")
                        }

                        Divider()

                        Button(action: onCopyPluginName) {
                            Label(
                                String(
                                    localized: "vfox.action.copy_plugin_name",
                                    defaultValue: "Copy Plugin Name",
                                    table: "CoreViews"
                                ),
                                systemImage: "textformat"
                            )
                        }

                        if let url = RackURLValidator.validatedHTTPURL(from: pluginRow.homepage) {
                            Button {
                                openURL(url)
                            } label: {
                                Label(
                                    String(
                                        localized: "vfox.action.open_homepage",
                                        defaultValue: "Open Homepage",
                                        table: "CoreViews"
                                    ),
                                    systemImage: "safari"
                                )
                            }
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
            }
        }
    }
}

/// Shared menu items for installed vfox plugins used by both `VfoxPluginHeader`'s overflow `Menu`
/// and `VfoxPluginListPane`'s row `.contextMenu`.
struct VfoxInstalledPluginMenuItems: View {
    let isBusy: Bool
    let onRefreshVersions: () -> Void
    let onUpdatePlugin: () -> Void
    let onRemovePlugin: () -> Void

    var body: some View {
        Button(action: onRefreshVersions) {
            Label(
                String(
                    localized: "vfox.action.refresh_versions",
                    defaultValue: "Refresh Versions",
                    table: "CoreViews"
                ),
                systemImage: "arrow.clockwise"
            )
        }

        Button(action: onUpdatePlugin) {
            Label(
                String(
                    localized: "vfox.action.update_plugin",
                    defaultValue: "Update Plugin",
                    table: "CoreViews"
                ),
                systemImage: "arrow.triangle.2.circlepath.circle"
            )
        }
        .disabled(isBusy)

        Divider()

        Button(role: .destructive, action: onRemovePlugin) {
            Label(
                String(
                    localized: "vfox.action.remove_plugin",
                    defaultValue: "Remove Plugin…",
                    table: "CoreViews"
                ),
                systemImage: "trash"
            )
        }
        .disabled(isBusy)
    }
}
