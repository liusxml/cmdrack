import RackCore
import SwiftUI

/// Zone 1 of Overview: 4 compact clickable readiness tiles (`Homebrew`, `vfox`, `Xcode CLT`, `Network & Proxy`).
struct OverviewReadinessStrip: View {
    let probeReport: EnvironmentProbeReport?
    let sanitizedHomebrewError: String?
    let proxyMode: ProxyMode
    let isOnlineFallback: Bool
    let columnCount: Int
    let onOpenBrew: () -> Void
    let onOpenVfox: () -> Void
    let onOpenOnboarding: () -> Void
    let onOpenSettings: () -> Void

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: RackSpacing.sm), count: max(1, columnCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            Text(
                String(
                    localized: "overview.section.components",
                    defaultValue: "Core Components & Readiness",
                    table: "CoreViews"
                )
            )
            .font(RackTypography.sectionTitle)

            LazyVGrid(columns: columns, spacing: RackSpacing.sm) {
                OverviewReadinessTile(
                    title: String(
                        localized: "overview.component.homebrew", defaultValue: "Homebrew", table: "CoreViews"),
                    systemImage: "shippingbox",
                    versionText: homebrewVersionText,
                    detailText: homebrewDetailText,
                    isReady: probeReport?.homebrew.isReady ?? false,
                    accessibilityID: "cmdrack.overview.openBrew",
                    action: onOpenBrew
                )

                OverviewReadinessTile(
                    title: String(localized: "overview.component.vfox", defaultValue: "vfox", table: "CoreViews"),
                    systemImage: "wrench.and.screwdriver",
                    versionText: probeReport?.vfox.version
                        ?? String(
                            localized: "overview.component.not_installed",
                            defaultValue: "Not installed",
                            table: "CoreViews"
                        ),
                    detailText: probeReport?.vfox.isInstalled == true
                        ? String(
                            localized: "overview.component.vfox_ready",
                            defaultValue: "SDK runtime manager ready",
                            table: "CoreViews"
                        )
                        : String(
                            localized: "overview.component.vfox_missing",
                            defaultValue: "Install via Setup Wizard",
                            table: "CoreViews"
                        ),
                    isReady: probeReport?.vfox.isInstalled ?? false,
                    accessibilityID: "cmdrack.overview.openVfox",
                    action: onOpenVfox
                )

                OverviewReadinessTile(
                    title: String(localized: "overview.component.clt", defaultValue: "Xcode CLT", table: "CoreViews"),
                    systemImage: "hammer",
                    versionText: probeReport?.xcodeCLT.isInstalled == true
                        ? String(
                            localized: "overview.component.installed",
                            defaultValue: "Installed",
                            table: "CoreViews"
                        )
                        : String(
                            localized: "overview.component.missing",
                            defaultValue: "Missing",
                            table: "CoreViews"
                        ),
                    detailText: probeReport?.xcodeCLT.developerDirectory
                        ?? String(
                            localized: "overview.component.clt_missing_detail",
                            defaultValue: "Required for compiling and git tooling",
                            table: "CoreViews"
                        ),
                    isReady: probeReport?.xcodeCLT.isInstalled ?? false,
                    accessibilityID: "cmdrack.overview.openCLT",
                    action: onOpenOnboarding
                )

                OverviewReadinessTile(
                    title: String(
                        localized: "overview.component.network_proxy",
                        defaultValue: "Network & Proxy",
                        table: "CoreViews"
                    ),
                    systemImage: "network",
                    versionText: proxyModeLabel,
                    detailText: networkDetailText,
                    isReady: probeReport?.network.isOnline ?? isOnlineFallback,
                    accessibilityID: "cmdrack.overview.openProxySettings",
                    action: onOpenSettings
                )
            }
        }
    }

    private var homebrewVersionText: String {
        guard let brew = probeReport?.homebrew else {
            return String(
                localized: "overview.component.checking", defaultValue: "Checking status…", table: "CoreViews")
        }
        if brew.status == .probeFailed {
            return String(
                localized: "overview.component.probe_failed",
                defaultValue: "Probe Failed",
                table: "CoreViews"
            )
        }
        return brew.version
            ?? String(localized: "overview.component.not_installed", defaultValue: "Not installed", table: "CoreViews")
    }

    private var homebrewDetailText: String {
        guard let brew = probeReport?.homebrew else {
            return String(
                localized: "overview.component.checking", defaultValue: "Checking status…", table: "CoreViews")
        }
        switch brew.status {
        case .ready:
            return String(
                localized: "overview.component.brew_ready",
                defaultValue: "Prefix writable (\(brew.prefixPath))",
                table: "CoreViews"
            )
        case .prefixNotWritable:
            return String(
                localized: "overview.component.brew_readonly",
                defaultValue: "Prefix not writable by current user",
                table: "CoreViews"
            )
        case .notInstalled:
            return String(
                localized: "overview.component.brew_missing",
                defaultValue: "Install Homebrew in Setup Wizard",
                table: "CoreViews"
            )
        case .probeFailed:
            if let sanitizedHomebrewError {
                return sanitizedHomebrewError
            }
            return String(
                localized: "overview.component.brew_probe_failed",
                defaultValue: "Homebrew probe failed. Check permissions or verify in Setup Wizard.",
                table: "CoreViews"
            )
        }
    }

    private var proxyModeLabel: String {
        switch proxyMode {
        case .disabled:
            String(localized: "overview.proxy.disabled", defaultValue: "Direct", table: "CoreViews")
        case .system:
            String(localized: "overview.proxy.system", defaultValue: "System Proxy", table: "CoreViews")
        case .manual:
            String(localized: "overview.proxy.manual", defaultValue: "Manual Proxy", table: "CoreViews")
        }
    }

    private var networkDetailText: String {
        if let network = probeReport?.network {
            if network.isOnline {
                return String(
                    localized: "overview.network.online_latency",
                    defaultValue: "Official registry reachable (\(network.latencyMS) ms)",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "overview.network.offline_detail",
                defaultValue: "Offline — local catalog search remains available",
                table: "CoreViews"
            )
        }
        return isOnlineFallback
            ? String(localized: "overview.network.online", defaultValue: "Online", table: "CoreViews")
            : String(localized: "overview.network.offline", defaultValue: "Offline", table: "CoreViews")
    }
}

private struct OverviewReadinessTile: View {
    let title: String
    let systemImage: String
    let versionText: String
    let detailText: String
    let isReady: Bool
    let accessibilityID: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                HStack(spacing: RackSpacing.xs) {
                    Image(systemName: systemImage)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(isReady ? RackSemanticColor.accent : RackSemanticColor.warning)
                        .accessibilityHidden(true)

                    Text(title)
                        .font(RackTypography.cardTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: RackSpacing.xxs)

                    Image(systemName: isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(isReady ? RackSemanticColor.success : RackSemanticColor.warning)
                        .accessibilityHidden(true)

                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }

                Text(versionText)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RackSpacing.sm)
        }
        .buttonStyle(RackInteractiveCardButtonStyle())
        .accessibilityIdentifier(accessibilityID)
    }
}
