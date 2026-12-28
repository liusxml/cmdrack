import RackCore
import SwiftUI

/// Stage 2 Card C: 12-hour cached remote version selector rendered inline inside the outer
/// workbench `ScrollView` (eliminating nested vertical `ScrollView` scroll-capture bugs).
struct VfoxRemoteVersionsCard: View {
    @Bindable var store: VfoxStore
    let pluginRow: VfoxPluginRowItem
    let isAppWriteTaskActive: Bool
    let onOpenTerminalTools: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        let installedVersions = Set(pluginRow.localEntry?.installedVersions ?? [])
        let isInstallDisabled = store.isInstallingVersion || isAppWriteTaskActive

        RackSectionCard(
            title: String(
                localized: "vfox.remote.title",
                defaultValue: "Available Remote Versions (12 h Cache)",
                table: "CoreViews"
            ),
            systemImage: "cloud.fill",
            subtitle: cacheSubtitleText,
            trailing: {
                Button {
                    store.loadVersionsIfInstalled(forceRefresh: true)
                } label: {
                    HStack(spacing: RackSpacing.xxs) {
                        if store.isLoadingVersions {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(
                            String(
                                localized: "vfox.action.refresh_versions",
                                defaultValue: "Refresh Versions",
                                table: "CoreViews"
                            )
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(store.isLoadingVersions)
                .accessibilityIdentifier("cmdrack.vfox.refreshVersions")
            }
        ) {
            if let rateLimit = store.rateLimitNotice {
                rateLimitBanner(notice: rateLimit)
            }

            if store.availableVersionsResult?.skippedBackgroundAutoRefresh == true {
                RackInlineBanner(
                    severity: .warning,
                    style: .insetCard,
                    message: String(
                        localized: "vfox.remote.custom_manual_only",
                        defaultValue:
                            "Background auto-refresh is disabled for custom --source plugins. Click 'Refresh Versions' to query manually.",
                        table: "CoreViews"
                    ),
                    symbolName: "hand.raised.fill"
                )
            }

            if let versionsError = store.versionsErrorMessage {
                RackInlineBanner(
                    severity: .warning,
                    style: .insetCard,
                    message: versionsError,
                    actionTitle: String(localized: "vfox.action.retry", defaultValue: "Retry", table: "CoreViews"),
                    onAction: { store.loadVersionsIfInstalled(forceRefresh: true) }
                )
            }

            HStack(spacing: RackSpacing.xs) {
                TextField(
                    String(
                        localized: "vfox.remote.filter_placeholder",
                        defaultValue: "Filter version (e.g. 22, 3.13, LTS)…",
                        table: "CoreViews"
                    ),
                    text: $store.versionSearchQuery
                )
                .textFieldStyle(.roundedBorder)

                Button {
                    Task { await store.installSelectedRemoteVersion() }
                } label: {
                    HStack(spacing: RackSpacing.xxs) {
                        if store.isInstallingVersion {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                        }
                        Text(installButtonLabel)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(store.selectedRemoteVersion == nil || isInstallDisabled)
                .accessibilityIdentifier("cmdrack.vfox.installVersion")
            }

            if store.isLoadingVersions && store.filteredRemoteVersions.isEmpty {
                HStack(spacing: RackSpacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text(
                        String(
                            localized: "vfox.remote.loading",
                            defaultValue: "Fetching remote versions via vfox plugin run --json --timeout 25s…",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, RackSpacing.sm)
            } else if store.filteredRemoteVersions.isEmpty {
                Text(
                    String(
                        localized: "vfox.remote.empty",
                        defaultValue: "No matching remote versions cached. Click 'Refresh Versions' to fetch.",
                        table: "CoreViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, RackSpacing.xs)
            } else {
                LazyVStack(spacing: RackSpacing.xxs) {
                    ForEach(store.filteredRemoteVersions, id: \.version) { item in
                        VfoxRemoteVersionRow(
                            item: item,
                            sanitizedNote: store.sanitizedRemoteNotesByVersion[item.version],
                            isSelected: store.selectedRemoteVersion == item.version,
                            isInstalled: installedVersions.contains(item.version),
                            isBusy: isInstallDisabled,
                            onSelect: { store.selectedRemoteVersion = item.version },
                            onInstall: {
                                store.selectedRemoteVersion = item.version
                                Task { await store.installVersion(plugin: pluginRow.name, version: item.version) }
                            },
                            onCopyVersion: { store.copyText(item.version) }
                        )
                    }
                }
            }
        }
    }

    private var cacheSubtitleText: String {
        if let result = store.availableVersionsResult, let fetchedAt = result.fetchedAt {
            let relative = fetchedAt.formatted(.relative(presentation: .named))
            if result.isStale {
                return String(
                    localized: "vfox.remote.cache_stale",
                    defaultValue: "Showing stale cache from \(relative) (\(result.versions.count) versions)",
                    table: "CoreViews"
                )
            }
            if result.fromCache {
                return String(
                    localized: "vfox.remote.cache_hit",
                    defaultValue: "Cached \(relative) · \(result.versions.count) versions",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "vfox.remote.cache_live",
                defaultValue: "Updated \(relative) · \(result.versions.count) versions",
                table: "CoreViews"
            )
        }
        return String(
            localized: "vfox.remote.subtitle_default",
            defaultValue: "Single-Flight coalesced queries with 12-hour cache to prevent GitHub rate limits.",
            table: "CoreViews"
        )
    }

    private var installButtonLabel: String {
        if let version = store.selectedRemoteVersion {
            let isFirst = pluginRow.localEntry?.installedVersions.isEmpty ?? true
            if isFirst {
                return String(
                    localized: "vfox.action.install_first",
                    defaultValue: "Install \(version) & Set Global",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "vfox.action.install_version",
                defaultValue: "Install \(version)",
                table: "CoreViews"
            )
        }
        return String(
            localized: "vfox.action.install_generic",
            defaultValue: "Install Version",
            table: "CoreViews"
        )
    }

    private func rateLimitBanner(notice: VfoxRateLimitNotice) -> some View {
        let message: String =
            if let retryAfter = notice.retryAfterSeconds {
                String(
                    localized: "vfox.ratelimit.body_retry",
                    defaultValue:
                        "Anonymous GitHub API requests are limited to 60/hour. Retry after ~\(retryAfter)s or export GITHUB_TOKEN in Terminal Tools to raise limits.",
                    table: "CoreViews"
                )
            } else {
                String(
                    localized: "vfox.ratelimit.body_generic",
                    defaultValue:
                        "Anonymous GitHub API requests are limited to 60/hour. Configure GITHUB_TOKEN in Terminal Tools or check your proxy in Settings.",
                    table: "CoreViews"
                )
            }

        return VStack(alignment: .leading, spacing: RackSpacing.xs) {
            RackInlineBanner(
                severity: .warning,
                style: .insetCard,
                title: String(
                    localized: "vfox.ratelimit.title",
                    defaultValue: "Upstream GitHub Rate Limit Reached (\(notice.source))",
                    table: "CoreViews"
                ),
                message: message,
                symbolName: "hourglass.badge.exclamationmark",
                actionTitle: String(
                    localized: "vfox.ratelimit.open_terminal_tools",
                    defaultValue: "Configure GITHUB_TOKEN in Terminal Tools",
                    table: "CoreViews"
                ),
                onAction: onOpenTerminalTools
            )

            Button(
                String(
                    localized: "vfox.ratelimit.open_settings",
                    defaultValue: "Proxy Settings",
                    table: "CoreViews"
                ),
                action: onOpenSettings
            )
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}

private struct VfoxRemoteVersionRow: View {
    let item: VfoxAvailableVersionDTO
    let sanitizedNote: String?
    let isSelected: Bool
    let isInstalled: Bool
    let isBusy: Bool
    let onSelect: () -> Void
    let onInstall: () -> Void
    let onCopyVersion: () -> Void

    var body: some View {
        HStack(spacing: RackSpacing.xs) {
            Button(action: onSelect) {
                HStack(spacing: RackSpacing.xs) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .font(.callout)
                        .foregroundStyle(isSelected ? RackSemanticColor.accent : .secondary)
                        .accessibilityHidden(true)

                    Text(item.version)
                        .font(.callout.monospaced().weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)

                    if let sanitizedNote {
                        RackStatusBadge(sanitizedNote, tone: .neutral)
                    }

                    if let additions = item.addition, !additions.isEmpty {
                        let names = additions.prefix(2).map(\.name).joined(separator: ", ")
                        Text(verbatim: "+\(names)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: RackSpacing.xs)
                }
                .padding(.vertical, RackSpacing.xxs)
                .rackTouchHitTarget()
            }
            .buttonStyle(RackPlainPressButtonStyle())

            if isInstalled {
                RackStatusBadge(
                    String(localized: "vfox.badge.installed", defaultValue: "Installed", table: "CoreViews"),
                    tone: .success,
                    systemImage: "checkmark.circle.fill"
                )
            } else {
                Button(
                    String(
                        localized: "vfox.action.install_version",
                        defaultValue: "Install \(item.version)",
                        table: "CoreViews"
                    ),
                    action: onInstall
                )
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
                .accessibilityIdentifier("cmdrack.vfox.installVersion.\(item.version)")
            }
        }
        .padding(.horizontal, RackSpacing.sm)
        .padding(.vertical, 3)
        .background(
            isSelected ? RackSemanticColor.accent.opacity(0.14) : Color.clear,
            in: RackRadius.controlShape
        )
        .contextMenu {
            if !isInstalled {
                Button(action: onInstall) {
                    Label(
                        String(
                            localized: "vfox.action.install_version",
                            defaultValue: "Install \(item.version)",
                            table: "CoreViews"
                        ),
                        systemImage: "arrow.down.circle"
                    )
                }
                .disabled(isBusy)
            }

            Button(action: onCopyVersion) {
                Label(
                    String(
                        localized: "vfox.action.copy_version",
                        defaultValue: "Copy Version",
                        table: "CoreViews"
                    ),
                    systemImage: "doc.on.doc"
                )
            }
        }
    }
}
