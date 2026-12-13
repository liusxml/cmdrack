import RackCore
import SwiftUI

struct OverviewView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let store: OverviewStore

    var body: some View {
        VStack(spacing: 0) {
            headerChromeBar
            Divider()
            contentBody
        }
        .task {
            await store.activate(with: appState)
        }
        .rackSectionTriggers(
            appState: appState,
            section: .overview,
            onRefresh: { await store.refreshAll() },
            onForegroundRefresh: { await store.handleForegroundChange() }
        )
    }

    // MARK: - Top Control Chrome (Liquid Glass on Control Layer Only)

    private var headerChromeBar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(
                            String(
                                localized: "overview.header.title",
                                defaultValue: "Environment Overview",
                                table: "CoreViews"
                            )
                        )
                        .font(.title3.weight(.semibold))

                        overallStatusBadge
                    }

                    if let updatedAt = store.lastUpdatedAt {
                        Text(
                            String(
                                localized: "overview.header.updated_at",
                                defaultValue: "Last checked \(updatedAt.formatted(date: .omitted, time: .shortened))",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        Text(
                            String(
                                localized: "overview.header.subtitle",
                                defaultValue:
                                    "Read-only status across Homebrew, vfox, security checks, and Zsh startup order.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 12)

                Button {
                    Task { await store.runDoctorDiagnostics() }
                } label: {
                    HStack(spacing: 6) {
                        if store.isRunningDoctor {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "stethoscope")
                        }
                        Text(
                            String(
                                localized: "overview.action.run_doctor",
                                defaultValue: "Run Doctor",
                                table: "CoreViews"
                            )
                        )
                    }
                    .font(.callout.weight(.medium))
                    .frame(minWidth: 36, minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.isRunningDoctor)
                .modifier(OverviewChromePillStyle(reduceTransparency: reduceTransparency))
                .accessibilityIdentifier("cmdrack.overview.runDiagnostics")

                Button {
                    Task { await store.refreshAll() }
                } label: {
                    HStack(spacing: 6) {
                        if store.isProbing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(
                            String(
                                localized: "overview.action.refresh",
                                defaultValue: "Refresh",
                                table: "CoreViews"
                            )
                        )
                    }
                    .font(.callout.weight(.medium))
                    .frame(minWidth: 36, minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.isProbing)
                .modifier(OverviewChromePillStyle(reduceTransparency: reduceTransparency))
                .accessibilityIdentifier("cmdrack.overview.refresh")

                Button {
                    appState.presentOnboarding()
                } label: {
                    Label(
                        String(
                            localized: "overview.action.setup_wizard",
                            defaultValue: "Setup Wizard",
                            table: "CoreViews"
                        ),
                        systemImage: "wand.and.stars"
                    )
                    .font(.callout.weight(.medium))
                    .frame(minWidth: 36, minHeight: 36)
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(OverviewChromePillStyle(reduceTransparency: reduceTransparency))
                .accessibilityIdentifier("cmdrack.overview.openOnboarding")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    private var overallStatusBadge: some View {
        let isHealthy = store.isEnvironmentReady && !store.hasAnyDiagnosticWarning
        let tint: Color = isHealthy ? .green : .orange
        let label =
            isHealthy
            ? String(localized: "overview.status.healthy", defaultValue: "All Ready", table: "CoreViews")
            : String(localized: "overview.status.attention", defaultValue: "Needs Attention", table: "CoreViews")

        return Label(label, systemImage: isHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }

    // MARK: - Main Scrollable Dashboard (Zero Liquid Glass on Content Surfaces)

    @ViewBuilder
    private var contentBody: some View {
        if store.isLoading && !store.hasLoadedOnce {
            VStack(spacing: 12) {
                ProgressView()
                Text(
                    String(
                        localized: "overview.loading.message",
                        defaultValue: "Loading environment status and cached diagnostics…",
                        table: "CoreViews"
                    )
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let errorMessage = store.recoverableErrorMessage {
                        recoverableErrorBanner(message: errorMessage)
                    }

                    if let probe = store.probeReport, !probe.isReadyForCoreWorkflows {
                        prerequisitesCalloutBanner(probe: probe)
                    }

                    readinessSection
                    inventorySummarySection
                    diagnosticsSection
                    syncFreshnessSection
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func recoverableErrorBanner(message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button {
                Task { await store.refreshAll() }
            } label: {
                Text(String(localized: "overview.action.retry", defaultValue: "Retry", table: "CoreViews"))
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
        }
        .padding(12)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func prerequisitesCalloutBanner(probe: EnvironmentProbeReport) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "wrench.and.screwdriver.fill")
                .font(.title3)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    String(
                        localized: "overview.prereq.banner.title",
                        defaultValue: "Core Developer Prerequisites Incomplete",
                        table: "CoreViews"
                    )
                )
                .font(.subheadline.weight(.semibold))
                Text(
                    String(
                        localized: "overview.prereq.banner.body",
                        defaultValue:
                            "Complete Xcode CLT, Homebrew, and vfox setup in the Onboarding wizard to unlock full management.",
                        table: "CoreViews"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                appState.presentOnboarding()
            } label: {
                Text(
                    String(
                        localized: "overview.prereq.banner.action",
                        defaultValue: "Continue Setup",
                        table: "CoreViews"
                    )
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Section 1: Component Versions & Readiness

    private var readinessSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                String(
                    localized: "overview.section.components",
                    defaultValue: "Core Components & Readiness",
                    table: "CoreViews"
                )
            )
            .font(.headline)

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 220), spacing: 12)],
                spacing: 12
            ) {
                componentCard(
                    title: String(
                        localized: "overview.component.homebrew",
                        defaultValue: "Homebrew",
                        table: "CoreViews"
                    ),
                    systemImage: "shippingbox",
                    versionText: homebrewVersionText,
                    detailText: homebrewReadinessDetail,
                    isReady: store.probeReport?.homebrew.isReady ?? false,
                    actionTitle: String(
                        localized: "overview.jump.brew",
                        defaultValue: "Open Apps · brew",
                        table: "CoreViews"
                    ),
                    actionID: "cmdrack.overview.openBrew"
                ) {
                    appState.navigate(to: .brew())
                }

                componentCard(
                    title: String(
                        localized: "overview.component.vfox",
                        defaultValue: "vfox",
                        table: "CoreViews"
                    ),
                    systemImage: "wrench.and.screwdriver",
                    versionText: store.probeReport?.vfox.version
                        ?? String(
                            localized: "overview.component.not_installed",
                            defaultValue: "Not installed",
                            table: "CoreViews"
                        ),
                    detailText: store.probeReport?.vfox.isInstalled == true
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
                    isReady: store.probeReport?.vfox.isInstalled ?? false,
                    actionTitle: String(
                        localized: "overview.jump.vfox",
                        defaultValue: "Open SDKs · vfox",
                        table: "CoreViews"
                    ),
                    actionID: "cmdrack.overview.openVfox"
                ) {
                    appState.navigate(to: .vfox())
                }

                componentCard(
                    title: String(
                        localized: "overview.component.clt",
                        defaultValue: "Xcode CLT",
                        table: "CoreViews"
                    ),
                    systemImage: "hammer",
                    versionText: store.probeReport?.xcodeCLT.isInstalled == true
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
                    detailText: store.probeReport?.xcodeCLT.developerDirectory
                        ?? String(
                            localized: "overview.component.clt_missing_detail",
                            defaultValue: "Required for compiling and git tooling",
                            table: "CoreViews"
                        ),
                    isReady: store.probeReport?.xcodeCLT.isInstalled ?? false,
                    actionTitle: String(
                        localized: "overview.jump.setup",
                        defaultValue: "Verify in Setup",
                        table: "CoreViews"
                    ),
                    actionID: "cmdrack.overview.openCLT"
                ) {
                    appState.presentOnboarding()
                }

                componentCard(
                    title: String(
                        localized: "overview.component.network_proxy",
                        defaultValue: "Network & Proxy",
                        table: "CoreViews"
                    ),
                    systemImage: "network",
                    versionText: proxyModeLabel,
                    detailText: networkStatusDetail,
                    isReady: store.probeReport?.network.isOnline ?? appState.isOnline,
                    actionTitle: String(
                        localized: "overview.jump.proxy_settings",
                        defaultValue: "Proxy Settings",
                        table: "CoreViews"
                    ),
                    actionID: "cmdrack.overview.openProxySettings"
                ) {
                    openSettings()
                }
            }
        }
    }

    private var homebrewVersionText: String {
        guard let brew = store.probeReport?.homebrew else {
            return String(
                localized: "overview.component.checking", defaultValue: "Checking status…", table: "CoreViews")
        }
        if brew.status == .probeFailed {
            return String(
                localized: "overview.component.probe_failed", defaultValue: "Probe Failed", table: "CoreViews")
        }
        return brew.version
            ?? String(
                localized: "overview.component.not_installed",
                defaultValue: "Not installed",
                table: "CoreViews"
            )
    }

    private var homebrewReadinessDetail: String {
        guard let brew = store.probeReport?.homebrew else {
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
            if let error = brew.error {
                return CredentialRedactor.sanitizeUntrustedText(error.localizedDescription(), maxLength: 140)
            }
            return String(
                localized: "overview.component.brew_probe_failed",
                defaultValue: "Homebrew probe failed. Check permissions or verify in Setup Wizard.",
                table: "CoreViews"
            )
        }
    }

    private var proxyModeLabel: String {
        switch store.proxyConfig?.mode ?? .disabled {
        case .disabled:
            String(localized: "overview.proxy.disabled", defaultValue: "Direct", table: "CoreViews")
        case .system:
            String(localized: "overview.proxy.system", defaultValue: "System Proxy", table: "CoreViews")
        case .manual:
            String(localized: "overview.proxy.manual", defaultValue: "Manual Proxy", table: "CoreViews")
        }
    }

    private var networkStatusDetail: String {
        if let network = store.probeReport?.network {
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
        return appState.isOnline
            ? String(localized: "overview.network.online", defaultValue: "Online", table: "CoreViews")
            : String(localized: "overview.network.offline", defaultValue: "Offline", table: "CoreViews")
    }

    private func componentCard(
        title: String,
        systemImage: String,
        versionText: String,
        detailText: String,
        isReady: Bool,
        actionTitle: String,
        actionID: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isReady ? Color.accentColor : Color.orange)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Image(systemName: isReady ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(isReady ? .green : .orange)
                    .accessibilityHidden(true)
            }

            Text(versionText)
                .font(.title3.monospacedDigit().weight(.semibold))
                .lineLimit(1)

            Text(detailText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(minHeight: 28, alignment: .topLeading)

            Button(action: action) {
                HStack(spacing: 4) {
                    Text(actionTitle)
                        .font(.caption.weight(.semibold))
                    Image(systemName: "arrow.right")
                        .font(.caption2)
                }
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier(actionID)
        }
        .padding(14)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    // MARK: - Section 2: Inventory & Outdated Counts

    private var inventorySummarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                String(
                    localized: "overview.section.inventory",
                    defaultValue: "Installed & Outdated Summary",
                    table: "CoreViews"
                )
            )
            .font(.headline)

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 170), spacing: 12)],
                spacing: 12
            ) {
                metricCard(
                    title: String(
                        localized: "overview.metric.formulae",
                        defaultValue: "Installed Formulae",
                        table: "CoreViews"
                    ),
                    value: "\(store.installedFormulaCount)",
                    subtitle: String(
                        localized: "overview.metric.catalog_total",
                        defaultValue: "\(store.catalogFormulaCount) in local catalog",
                        table: "CoreViews"
                    ),
                    tint: .accentColor
                ) {
                    appState.navigate(to: .brew(filter: .formula))
                }

                metricCard(
                    title: String(
                        localized: "overview.metric.casks",
                        defaultValue: "Installed Casks",
                        table: "CoreViews"
                    ),
                    value: "\(store.installedCaskCount)",
                    subtitle: String(
                        localized: "overview.metric.catalog_total",
                        defaultValue: "\(store.catalogCaskCount) in local catalog",
                        table: "CoreViews"
                    ),
                    tint: .accentColor
                ) {
                    appState.navigate(to: .brew(filter: .cask))
                }

                metricCard(
                    title: String(
                        localized: "overview.metric.outdated",
                        defaultValue: "Outdated Packages",
                        table: "CoreViews"
                    ),
                    value: "\(store.outdatedCount)",
                    subtitle: store.outdatedCount > 0
                        ? String(
                            localized: "overview.metric.outdated_action",
                            defaultValue: "Review updates in Apps · brew",
                            table: "CoreViews"
                        )
                        : String(
                            localized: "overview.metric.up_to_date",
                            defaultValue: "Everything up to date",
                            table: "CoreViews"
                        ),
                    tint: store.outdatedCount > 0 ? .orange : .green
                ) {
                    appState.navigate(to: .brew(filter: .outdated))
                }

                metricCard(
                    title: String(
                        localized: "overview.metric.vfox_plugins",
                        defaultValue: "vfox Registry Plugins",
                        table: "CoreViews"
                    ),
                    value: "\(store.vfoxPluginCount)",
                    subtitle: String(
                        localized: "overview.metric.vfox_subtitle",
                        defaultValue: "Manage language SDKs in vfox",
                        table: "CoreViews"
                    ),
                    tint: .accentColor
                ) {
                    appState.navigate(to: .vfox())
                }
            }
        }
    }

    private func metricCard(
        title: String,
        value: String,
        subtitle: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(value)
                    .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(tint)

                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 82, alignment: .leading)
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    // MARK: - Section 3: Security & Doctor Diagnostics

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(
                String(
                    localized: "overview.section.diagnostics",
                    defaultValue: "Security & Doctor Diagnostics",
                    table: "CoreViews"
                )
            )
            .font(.headline)

            VStack(spacing: 12) {
                vulnsDiagnosticCard
                brewDoctorCard
                vfoxDoctorCard
                zshStartupChainCard
            }
        }
    }

    private var vulnsDiagnosticCard: some View {
        let fixableHigh = store.highSeverityFixableVulnsCount
        let isIncomplete = store.vulnsReport?.complete == false
        let tint: Color = fixableHigh > 0 ? .red : (isIncomplete ? .orange : .green)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(
                    systemName: fixableHigh > 0
                        ? "shield.lefthalf.filled.badge.checkmark"
                        : (isIncomplete ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                )
                .font(.title3)
                .foregroundStyle(tint)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "overview.vulns.title",
                            defaultValue: "Homebrew Security Audit (brew vulns --json)",
                            table: "CoreViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    if let report = store.vulnsReport {
                        Text(vulnsSummaryText(for: report, fixableHigh: fixableHigh))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(
                            String(
                                localized: "overview.vulns.never_scanned",
                                defaultValue:
                                    "Not scanned yet. Runs asynchronously in the background (~12 s) and caches results locally.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if let updatedAt = store.vulnsUpdatedAt {
                    Text(updatedAt.formatted(.relative(presentation: .named)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Button {
                    Task { await store.runVulnerabilityScan() }
                } label: {
                    HStack(spacing: 6) {
                        if store.isRunningVulns {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "magnifyingglass")
                        }
                        Text(
                            String(
                                localized: "overview.vulns.scan_action",
                                defaultValue: "Scan Now",
                                table: "CoreViews"
                            )
                        )
                    }
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(store.isRunningVulns)

                if fixableHigh > 0 {
                    Button {
                        appState.navigate(to: .brew(filter: .outdated))
                    } label: {
                        Text(
                            String(
                                localized: "overview.vulns.upgrade_action",
                                defaultValue: "Upgrade in Apps · brew",
                                table: "CoreViews"
                            )
                        )
                        .frame(minHeight: 36)
                        .padding(.horizontal, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            if let report = store.vulnsReport {
                let fixableHighFindings: [(finding: BrewVulnerabilityFinding, entries: [BrewVulnerabilityEntry])] =
                    report.findings.compactMap { finding in
                        let highEntries = finding.vulnerabilities.filter { $0.isHighOrCritical && $0.hasFixAvailable }
                        guard !highEntries.isEmpty else { return nil }
                        return (finding, highEntries)
                    }
                if !fixableHighFindings.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(fixableHighFindings.prefix(5).enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 8) {
                                Text(item.finding.formula)
                                    .font(.caption.monospaced().weight(.semibold))
                                Text(item.finding.version)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let first = item.entries.first {
                                    let label = first.aliases.first ?? first.id
                                    let fix = first.fixedVersions.first ?? ""
                                    Text(fix.isEmpty ? "\(label) (\(first.severity))" : "\(label) → \(fix)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    private func vulnsSummaryText(for report: BrewVulnsReport, fixableHigh: Int) -> String {
        if fixableHigh > 0 {
            return String(
                localized: "overview.vulns.summary_found",
                defaultValue:
                    "\(fixableHigh) fixable high-severity advisory(ies) across \(report.checked) checked Formulae.",
                table: "CoreViews"
            )
        }
        if !report.complete {
            let unscannedCount = report.unscannedFormulae.count
            return String(
                localized: "overview.vulns.summary_incomplete",
                defaultValue:
                    "Audit incomplete (\(unscannedCount) Formulae unscanned; \(report.checked) checked).",
                table: "CoreViews"
            )
        }
        return String(
            localized: "overview.vulns.summary_clean",
            defaultValue: "No fixable high-severity vulnerabilities found (\(report.checked) Formulae checked).",
            table: "CoreViews"
        )
    }

    private func brewDoctorTierBadgeText(_ tier: BrewDoctorTier) -> String? {
        switch tier {
        case .numeric:
            nil
        case .unsupported:
            String(
                localized: "overview.brew_doctor.tier_unsupported",
                defaultValue: "Unsupported Tier",
                table: "CoreViews"
            )
        }
    }

    private var brewDoctorCard: some View {
        let isOK = store.brewDoctorReport?.ok ?? true
        let findingCount = store.brewDoctorReport?.findings.count ?? 0
        let tierBadge = store.brewDoctorReport.flatMap { brewDoctorTierBadgeText($0.tier) }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(isOK ? .green : .orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(
                            String(
                                localized: "overview.brew_doctor.title",
                                defaultValue: "Homebrew Health (brew doctor)",
                                table: "CoreViews"
                            )
                        )
                        .font(.subheadline.weight(.semibold))

                        if let tierBadge {
                            Text(tierBadge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.orange.opacity(0.14), in: Capsule())
                        }
                    }

                    if let report = store.brewDoctorReport {
                        Text(
                            report.ok
                                ? String(
                                    localized: "overview.brew_doctor.ok",
                                    defaultValue: "Your Homebrew installation is ready to brew.",
                                    table: "CoreViews"
                                )
                                : String(
                                    localized: "overview.brew_doctor.warnings",
                                    defaultValue: "\(findingCount) warning(s) reported by brew doctor.",
                                    table: "CoreViews"
                                )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        Text(
                            String(
                                localized: "overview.doctor.not_run",
                                defaultValue: "No cached snapshot yet. Run Doctor to inspect.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if let updatedAt = store.brewDoctorUpdatedAt {
                    Text(updatedAt.formatted(.relative(presentation: .named)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Button {
                    appState.navigate(to: .brew())
                } label: {
                    Text(
                        String(
                            localized: "overview.jump.open_brew_short",
                            defaultValue: "Apps · brew",
                            table: "CoreViews"
                        )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }

            if let report = store.brewDoctorReport, !report.findings.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(report.findings.prefix(4).enumerated()), id: \.offset) { _, finding in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(CredentialRedactor.sanitizeUntrustedText(finding.text, maxLength: 220))
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                            if let cmd = finding.remediation?.commands.first, !cmd.isEmpty {
                                Text(CredentialRedactor.redact(cmd))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    private var vfoxDoctorCard: some View {
        let isOK = store.vfoxDoctorReport?.ok ?? true
        let findingCount = store.vfoxDoctorReport?.findings.count ?? 0

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(isOK ? .green : .orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "overview.vfox_doctor.title",
                            defaultValue: "vfox Runtime Health (vfox doctor)",
                            table: "CoreViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    if let report = store.vfoxDoctorReport {
                        Text(
                            report.ok
                                ? String(
                                    localized: "overview.vfox_doctor.ok",
                                    defaultValue: "vfox environment and hooks are healthy.",
                                    table: "CoreViews"
                                )
                                : String(
                                    localized: "overview.vfox_doctor.warnings",
                                    defaultValue: "\(findingCount) finding(s) reported by vfox doctor.",
                                    table: "CoreViews"
                                )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else {
                        Text(
                            String(
                                localized: "overview.doctor.not_run",
                                defaultValue: "No cached snapshot yet. Run Doctor to inspect.",
                                table: "CoreViews"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if let updatedAt = store.vfoxDoctorUpdatedAt {
                    Text(updatedAt.formatted(.relative(presentation: .named)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Button {
                    appState.navigate(to: .vfox())
                } label: {
                    Text(
                        String(
                            localized: "overview.jump.open_vfox_short",
                            defaultValue: "SDKs · vfox",
                            table: "CoreViews"
                        )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }

            if let report = store.vfoxDoctorReport, !report.findings.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(report.findings.prefix(4).enumerated()), id: \.offset) { _, finding in
                        HStack(alignment: .top, spacing: 8) {
                            Text(finding.severity.uppercased())
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(.orange)
                            Text(CredentialRedactor.sanitizeUntrustedText(finding.message, maxLength: 200))
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    private var zshStartupChainCard: some View {
        let scan = store.shellScan
        let isOptimal = (scan?.initOrderStatus == .optimal) && (scan?.conflicts.isEmpty ?? true)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: isOptimal ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(isOptimal ? .green : .orange)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        String(
                            localized: "overview.shell.title",
                            defaultValue: "Zsh Startup-Chain & PATH Order",
                            table: "CoreViews"
                        )
                    )
                    .font(.subheadline.weight(.semibold))

                    Text(shellOrderSummary(for: scan))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                Button {
                    appState.navigate(to: .terminal(focusSection: .startupChain))
                } label: {
                    Text(
                        String(
                            localized: "overview.jump.terminal_tools",
                            defaultValue: "Fix in Terminal Tools",
                            table: "CoreViews"
                        )
                    )
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("cmdrack.overview.openTerminal")
            }

            if let scan, !scan.conflicts.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(scan.conflicts.prefix(4).enumerated()), id: \.offset) { _, conflict in
                        Label(
                            String(
                                localized: "overview.shell.conflict_row",
                                defaultValue:
                                    "Conflicting manager '\(conflict.manager)' in \(conflict.fileRole.filename):\(conflict.lineNumber)",
                                table: "CoreViews"
                            ),
                            systemImage: "exclamationmark.circle"
                        )
                        .font(.caption.monospaced())
                        .foregroundStyle(.orange)
                    }
                }
            }
        }
        .padding(14)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    private func shellOrderSummary(for scan: ZshStartupChainScanResult?) -> String {
        guard let scan else {
            return String(
                localized: "overview.shell.scanning",
                defaultValue: "Inspecting .zshenv → .zprofile → .zshrc…",
                table: "CoreViews"
            )
        }
        switch scan.initOrderStatus {
        case .optimal:
            if scan.conflicts.isEmpty {
                return String(
                    localized: "overview.shell.optimal",
                    defaultValue: "Homebrew shellenv initializes strictly before vfox activate zsh with no conflicts.",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "overview.shell.optimal_with_conflicts",
                defaultValue:
                    "Init order is optimal, but \(scan.conflicts.count) conflicting version manager(s) were detected.",
                table: "CoreViews"
            )
        case .outOfOrder:
            return String(
                localized: "overview.shell.out_of_order",
                defaultValue: "brew shellenv runs after vfox activate zsh and may shadow vfox SDKs in PATH.",
                table: "CoreViews"
            )
        case .missingBrew:
            return String(
                localized: "overview.shell.missing_brew",
                defaultValue: "brew shellenv was not detected in Zsh startup files.",
                table: "CoreViews"
            )
        case .missingVfox:
            return String(
                localized: "overview.shell.missing_vfox",
                defaultValue: "vfox activate zsh was not detected in Zsh startup files.",
                table: "CoreViews"
            )
        case .bothMissing:
            return String(
                localized: "overview.shell.both_missing",
                defaultValue: "Neither brew shellenv nor vfox activate zsh was detected in Zsh startup files.",
                table: "CoreViews"
            )
        }
    }

    // MARK: - Section 4: Catalog Sync Freshness (`sync_state`)

    private var syncFreshnessSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(
                    String(
                        localized: "overview.section.sync_state",
                        defaultValue: "Local Catalog & Index Freshness",
                        table: "CoreViews"
                    )
                )
                .font(.headline)

                Spacer()

                Button {
                    Task { await store.syncAllCatalogs() }
                } label: {
                    HStack(spacing: 6) {
                        if store.isSyncingCatalogs {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text(
                            String(
                                localized: "overview.sync.sync_all",
                                defaultValue: "Sync All Catalogs",
                                table: "CoreViews"
                            )
                        )
                    }
                    .frame(minHeight: 36)
                    .padding(.horizontal, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .disabled(store.isSyncingCatalogs)
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 220), spacing: 10)],
                spacing: 10
            ) {
                ForEach(SyncSource.allCases, id: \.self) { source in
                    syncBadgeCard(source: source, record: store.syncState(for: source))
                }
            }
        }
    }

    private func syncBadgeCard(source: SyncSource, record: SyncStateRecord?) -> some View {
        let hasError = record?.lastError != nil
        let isSynced = record?.lastOKAt != nil
        let statusTint: Color = hasError ? .orange : (isSynced ? .green : .secondary)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusTint)
                    .frame(width: 8, height: 8)
                Text(syncSourceTitle(source))
                    .font(.caption.weight(.semibold))
                Spacer()
                if let count = record?.recordCount, count > 0 {
                    Text("\(count)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            if let lastOK = record?.lastOKAt {
                Text(
                    String(
                        localized: "overview.sync.synced_relative",
                        defaultValue: "Synced \(lastOK.formatted(.relative(presentation: .named)))",
                        table: "CoreViews"
                    )
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            } else {
                Text(
                    String(
                        localized: "overview.sync.never",
                        defaultValue: "Not synced yet",
                        table: "CoreViews"
                    )
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            if let errorText = record?.lastError, !errorText.isEmpty {
                Text(CredentialRedactor.sanitizeUntrustedText(errorText, maxLength: 100))
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            } else if record?.schemaFallbackUsed == true {
                Text(
                    String(
                        localized: "overview.sync.fallback_used",
                        defaultValue: "CLI fallback used",
                        table: "CoreViews"
                    )
                )
                .font(.caption2)
                .foregroundStyle(.orange)
            }
        }
        .padding(12)
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
        }
    }

    private func syncSourceTitle(_ source: SyncSource) -> String {
        switch source {
        case .brewFormula:
            String(localized: "overview.sync.source.formula", defaultValue: "Homebrew Formula", table: "CoreViews")
        case .brewCask:
            String(localized: "overview.sync.source.cask", defaultValue: "Homebrew Cask", table: "CoreViews")
        case .brewInstalled:
            String(
                localized: "overview.sync.source.installed",
                defaultValue: "Homebrew Installed",
                table: "CoreViews"
            )
        case .vfoxRegistry:
            String(localized: "overview.sync.source.vfox", defaultValue: "vfox Registry", table: "CoreViews")
        }
    }
}

private struct OverviewChromePillStyle: ViewModifier {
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
    let previewState = AppState.preview()
    OverviewView(store: previewState.workspaceStores.overview)
        .environment(previewState)
        .frame(width: 960, height: 720)
}
