import RackCore
import SwiftUI

/// Left-hand plugin catalog column (`220–280 pt`) for `SDKs · vfox`.
///
/// Hosts a compact `All / Installed` filter and a native `List(selection:)` with unary
/// rows, keyboard navigation, and full `.contextMenu`.
struct VfoxPluginListPane: View {
    @Bindable var store: VfoxStore
    let isAppWriteTaskActive: Bool

    var body: some View {
        VStack(spacing: 0) {
            Picker(
                String(localized: "vfox.filter.all", defaultValue: "All", table: "CoreViews"),
                selection: $store.pluginFilter
            ) {
                ForEach(VfoxPluginFilter.allCases) { filter in
                    Text(filter.title)
                        .tag(filter)
                        .accessibilityIdentifier(filter.accessibilityID)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, RackSpacing.sm)
            .padding(.vertical, RackSpacing.xs)

            Divider()

            if let errorMessage = store.recoverableErrorMessage {
                RackInlineBanner(
                    severity: .warning,
                    style: .topStrip,
                    message: errorMessage
                )
            }

            if store.isLoading && store.pluginRows.isEmpty {
                RackLoadingStateView(
                    String(
                        localized: "vfox.loading.plugins",
                        defaultValue: "Loading vfox plugins and installed SDK matrix…",
                        table: "CoreViews"
                    )
                )
            } else if store.pluginRows.isEmpty {
                emptyPluginsState
            } else {
                List(selection: $store.selectedPluginName) {
                    ForEach(store.pluginRows) { row in
                        VfoxPluginRow(
                            row: row,
                            isSelected: store.selectedPluginName == row.name,
                            isBusy: store.isMutating || isAppWriteTaskActive,
                            onAddPlugin: {
                                Task { await store.addPlugin(name: row.name, sourceURL: nil, alias: nil) }
                            },
                            onRefreshVersions: {
                                store.selectedPluginName = row.name
                                store.loadVersionsIfInstalled(forceRefresh: true)
                            },
                            onUpdatePlugin: {
                                Task { await store.updatePlugin(row.name) }
                            },
                            onRemovePlugin: {
                                store.requestRemovePlugin(row)
                            },
                            onCopyPluginName: { store.copyText(row.name) }
                        )
                        .tag(row.name)
                    }
                }
                .listStyle(.inset)
                .scrollEdgeEffectStyle(.soft, for: .top)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var emptyPluginsState: some View {
        let hasActiveFilters = store.pluginFilter != .all || !store.pluginSearchQuery.isEmpty

        return ContentUnavailableView {
            Label(
                String(
                    localized: "vfox.empty.plugins.title",
                    defaultValue: "No vfox Plugins Found",
                    table: "CoreViews"
                ),
                systemImage: "wrench.and.screwdriver"
            )
        } description: {
            Text(
                String(
                    localized: "vfox.empty.plugins.body",
                    defaultValue:
                        "Sync the official vfox plugin registry or clear your filter to browse supported SDKs.",
                    table: "CoreViews"
                )
            )
        } actions: {
            HStack(spacing: RackSpacing.xs) {
                if hasActiveFilters {
                    Button(
                        String(
                            localized: "brew.empty.reset_filters",
                            defaultValue: "Reset Search & Filters",
                            table: "CoreViews"
                        )
                    ) {
                        store.pluginFilter = .all
                        store.pluginSearchQuery = ""
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

                Button(
                    String(
                        localized: "vfox.action.sync_registry",
                        defaultValue: "Sync Registry",
                        table: "CoreViews"
                    )
                ) {
                    Task { await store.syncPluginCatalog() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(store.isSyncingRegistry)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct VfoxPluginRow: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.controlActiveState) private var controlActiveState

    let row: VfoxPluginRowItem
    let isSelected: Bool
    let isBusy: Bool
    let onAddPlugin: () -> Void
    let onRefreshVersions: () -> Void
    let onUpdatePlugin: () -> Void
    let onRemovePlugin: () -> Void
    let onCopyPluginName: () -> Void

    private var isActiveSelection: Bool {
        isSelected && controlActiveState == .key
    }

    var body: some View {
        HStack(alignment: .center, spacing: RackSpacing.xs) {
            Image(systemName: row.isInstalled ? "checkmark.circle.fill" : "plus.circle")
                .font(.callout)
                .foregroundStyle(
                    row.isInstalled
                        ? (isActiveSelection ? .white : RackSemanticColor.success)
                        : .secondary
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: RackSpacing.xxs) {
                    Text(row.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if row.localEntry?.isCustomSource == true {
                        RackStatusBadge(
                            String(
                                localized: "vfox.badge.custom_source",
                                defaultValue: "Custom",
                                table: "CoreViews"
                            ),
                            tone: .warning
                        )
                    }
                }

                if !row.sanitizedDescription.isEmpty {
                    Text(row.sanitizedDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: RackSpacing.xxs)

            if let active = row.localEntry?.activeVersion, !active.isEmpty {
                if isActiveSelection {
                    Text(active)
                        .font(RackTypography.badge)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.22), in: Capsule())
                } else {
                    RackStatusBadge(active, tone: .success)
                }
            } else if row.isInstalled {
                let count = row.localEntry?.installedVersions.count ?? 0
                Text(
                    count > 0
                        ? "\(count)"
                        : String(
                            localized: "vfox.badge.plugin_added",
                            defaultValue: "Added",
                            table: "CoreViews"
                        )
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .frame(minHeight: 40)
        .accessibilityIdentifier("cmdrack.vfox.plugin.\(row.name)")
        .contextMenu {
            if !row.isInstalled {
                Button(action: onAddPlugin) {
                    Label(
                        String(
                            localized: "vfox.action.add_plugin",
                            defaultValue: "Add '\(row.name)' Plugin",
                            table: "CoreViews"
                        ),
                        systemImage: "plus.circle"
                    )
                }
                .disabled(isBusy)
            } else {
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

            if let homepageURL = RackURLValidator.validatedHTTPURL(from: row.homepage) {
                Divider()
                Button {
                    openURL(homepageURL)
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
        }
    }
}
