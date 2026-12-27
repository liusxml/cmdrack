import RackCore
import SwiftUI

/// Zone 2b of Overview: a single grouped `RackSectionCard` replacing 4 standalone diagnostic cards.
///
/// Healthy checks remain single-line summaries; findings, high-severity advisories, and Zsh
/// conflicts expand automatically inline with `.textSelection(.enabled)` and stable row IDs.
struct OverviewDiagnosticsList: View {
    let store: OverviewStore
    let isAppWriteTaskActive: Bool
    let onUpgradeVulnerable: () -> Void
    let onNavigate: (AppNavigationIntent) -> Void

    var body: some View {
        RackSectionCard(
            title: String(
                localized: "overview.section.diagnostics",
                defaultValue: "Security & Doctor Diagnostics",
                table: "CoreViews"
            ),
            systemImage: "stethoscope",
            contentSpacing: RackSpacing.sm
        ) {
            OverviewVulnsRow(
                report: store.vulnsReport,
                osvFindings: store.osvFindingItems,
                osvDegradedMessage: store.osvDegradedMessage,
                updatedAt: store.vulnsUpdatedAt,
                fixableHighCount: store.highSeverityFixableVulnsCount,
                fixableItems: store.fixableHighVulnItems,
                isRunning: store.isRunningVulns,
                isAppWriteTaskActive: isAppWriteTaskActive,
                onScan: { Task { await store.runVulnerabilityScan() } },
                onUpgrade: onUpgradeVulnerable
            )

            Divider()

            OverviewBrewDoctorRow(
                report: store.brewDoctorReport,
                updatedAt: store.brewDoctorUpdatedAt,
                findings: store.brewDoctorFindingItems,
                onOpenBrew: { onNavigate(.brew()) }
            )

            Divider()

            OverviewVfoxDoctorRow(
                report: store.vfoxDoctorReport,
                updatedAt: store.vfoxDoctorUpdatedAt,
                findings: store.vfoxDoctorFindingItems,
                hasAdoptableReceipts: store.hasAdoptableVfoxReceipts,
                isAdopting: store.isAdoptingVfoxReceipts,
                isAppWriteTaskActive: isAppWriteTaskActive,
                onAdoptReceipts: { Task { await store.adoptVfoxDoctorReceipts() } },
                onOpenVfox: { onNavigate(.vfox()) }
            )

            Divider()

            OverviewZshChainRow(
                scan: store.shellScan,
                conflicts: store.shellConflictItems,
                onOpenTerminal: { onNavigate(.terminal(focusSection: .startupChain)) }
            )
        }
    }
}

// MARK: - Shared Row Skeleton (Single Structural Source of Truth)

private struct OverviewDiagnosticRow<TitleAccessory: View, Trailing: View, Details: View>: View {
    let symbolName: String
    let symbolColor: Color
    let title: String
    let summary: String
    let updatedAt: Date?
    let hasDetails: Bool
    @ViewBuilder let titleAccessory: () -> TitleAccessory
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let details: () -> Details

    init(
        symbolName: String,
        symbolColor: Color,
        title: String,
        summary: String,
        updatedAt: Date? = nil,
        hasDetails: Bool = false,
        @ViewBuilder titleAccessory: @escaping () -> TitleAccessory = { EmptyView() },
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder details: @escaping () -> Details = { EmptyView() }
    ) {
        self.symbolName = symbolName
        self.symbolColor = symbolColor
        self.title = title
        self.summary = summary
        self.updatedAt = updatedAt
        self.hasDetails = hasDetails
        self.titleAccessory = titleAccessory
        self.trailing = trailing
        self.details = details
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            HStack(alignment: .center, spacing: RackSpacing.sm) {
                Image(systemName: symbolName)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(symbolColor)
                    .frame(width: 20)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: RackSpacing.xs) {
                        Text(title)
                            .font(RackTypography.cardTitle)
                        titleAccessory()
                    }

                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: RackSpacing.xs)

                if let updatedAt {
                    Text(updatedAt.formatted(.relative(presentation: .named)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                trailing()
            }

            if hasDetails {
                VStack(alignment: .leading, spacing: RackSpacing.xxs) {
                    details()
                }
                .padding(.leading, 28)
            }
        }
    }
}

// MARK: - Row 1: Homebrew Security Audit

private struct OverviewVulnsRow: View {
    let report: BrewVulnsReport?
    let osvFindings: [OverviewOSVFindingItem]
    let osvDegradedMessage: String?
    let updatedAt: Date?
    let fixableHighCount: Int
    let fixableItems: [OverviewVulnFindingItem]
    let isRunning: Bool
    let isAppWriteTaskActive: Bool
    let onScan: () -> Void
    let onUpgrade: () -> Void

    var body: some View {
        let hasOSVAffected = osvFindings.contains { $0.status == .affected }
        let isIncomplete = report?.complete == false || osvDegradedMessage != nil
        let tone: RackSemanticTone =
            (fixableHighCount > 0 || hasOSVAffected) ? .destructive : (isIncomplete ? .warning : .success)
        let symbolName =
            (fixableHighCount > 0 || hasOSVAffected)
            ? "shield.lefthalf.filled.badge.checkmark"
            : (isIncomplete ? "exclamationmark.shield.fill" : "checkmark.shield.fill")

        OverviewDiagnosticRow(
            symbolName: symbolName,
            symbolColor: tone.foregroundColor,
            title: String(
                localized: "overview.vulns.title",
                defaultValue: "Homebrew Security Audit",
                table: "CoreViews"
            ),
            summary: summaryText,
            updatedAt: updatedAt,
            hasDetails: !fixableItems.isEmpty || !osvFindings.isEmpty || osvDegradedMessage != nil
        ) {
            Button(action: onScan) {
                HStack(spacing: RackSpacing.xxs) {
                    if isRunning {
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
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(isRunning)

            if fixableHighCount > 0 {
                Button(action: onUpgrade) {
                    Label(
                        String(
                            localized: "overview.vulns.upgrade_vulnerable_action",
                            defaultValue: "Upgrade Vulnerable…",
                            table: "CoreViews"
                        ),
                        systemImage: "arrow.up.circle.fill"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(isAppWriteTaskActive)
                .accessibilityIdentifier("cmdrack.overview.upgradeVulnerable")
            }
        } details: {
            ForEach(fixableItems) { item in
                HStack(alignment: .firstTextBaseline, spacing: RackSpacing.xs) {
                    Text(item.formula)
                        .font(RackTypography.code.weight(.semibold))
                        .textSelection(.enabled)
                    Text(item.version)
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer(minLength: RackSpacing.xs)
                    HStack(spacing: RackSpacing.xxs) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.caption2)
                            .foregroundStyle(RackSemanticColor.destructive)
                            .accessibilityHidden(true)
                        Text(item.advisorySummary)
                            .font(RackTypography.code)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
            }
            if let osvDegradedMessage {
                Text(osvDegradedMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(osvFindings) { item in
                HStack(alignment: .firstTextBaseline, spacing: RackSpacing.xs) {
                    Text(item.formula)
                        .font(RackTypography.code.weight(.semibold))
                        .textSelection(.enabled)
                    Text(item.version)
                        .font(RackTypography.code)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    RackStatusBadge(
                        item.source == .osv
                            ? "OSV"
                            : String(
                                localized: "overview.vulns.source_advisory",
                                defaultValue: "Advisory",
                                table: "CoreViews"
                            ),
                        tone: item.status == .affected ? .destructive : .warning
                    )
                    if item.status == .unverifiedCommitRange {
                        RackStatusBadge(
                            String(
                                localized: "overview.vulns.status_unverified",
                                defaultValue: "Unverified Range",
                                table: "CoreViews"
                            ),
                            tone: .warning
                        )
                    }
                    Spacer(minLength: RackSpacing.xs)
                    Text(item.advisorySummary)
                        .font(RackTypography.code)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private var summaryText: String {
        let osvAffectedCount = osvFindings.filter { $0.status == .affected }.count
        guard let report else {
            if osvAffectedCount > 0 {
                return String(
                    localized: "overview.vulns.osv_affected_summary",
                    defaultValue: "\(osvAffectedCount) affected advisory(ies) detected by dual-layer OSV scan.",
                    table: "CoreViews"
                )
            }
            if !osvFindings.isEmpty {
                return String(
                    localized: "overview.vulns.osv_unverified_summary",
                    defaultValue: "\(osvFindings.count) unverified commit-range advisory(ies) reported by OSV scan.",
                    table: "CoreViews"
                )
            }
            return String(
                localized: "overview.vulns.never_scanned",
                defaultValue:
                    "Not scanned yet. Runs asynchronously in the background (~12 s) and caches results locally.",
                table: "CoreViews"
            )
        }
        if fixableHighCount > 0 {
            return String(
                localized: "overview.vulns.summary_found",
                defaultValue:
                    "\(fixableHighCount) fixable high-severity advisory(ies) across \(report.checked) checked Formulae.",
                table: "CoreViews"
            )
        }
        if osvAffectedCount > 0 {
            return String(
                localized: "overview.vulns.osv_affected_summary",
                defaultValue: "\(osvAffectedCount) affected advisory(ies) detected by dual-layer OSV scan.",
                table: "CoreViews"
            )
        }
        if !report.complete {
            let unscannedCount = report.unscannedFormulae.count
            return String(
                localized: "overview.vulns.summary_incomplete",
                defaultValue: "Audit incomplete (\(unscannedCount) Formulae unscanned; \(report.checked) checked).",
                table: "CoreViews"
            )
        }
        return String(
            localized: "overview.vulns.summary_clean",
            defaultValue: "No fixable high-severity vulnerabilities found (\(report.checked) Formulae checked).",
            table: "CoreViews"
        )
    }
}

// MARK: - Row 2: Homebrew Doctor

private struct OverviewBrewDoctorRow: View {
    let report: BrewDoctorReport?
    let updatedAt: Date?
    let findings: [OverviewBrewDoctorFindingItem]
    let onOpenBrew: () -> Void

    var body: some View {
        let isOK = report?.ok ?? true
        let findingCount = report?.findings.count ?? 0

        OverviewDiagnosticRow(
            symbolName: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            symbolColor: isOK ? RackSemanticColor.success : RackSemanticColor.warning,
            title: String(
                localized: "overview.brew_doctor.title",
                defaultValue: "Homebrew Health (brew doctor)",
                table: "CoreViews"
            ),
            summary: summaryText(findingCount: findingCount),
            updatedAt: updatedAt,
            hasDetails: !findings.isEmpty,
            titleAccessory: {
                if report?.tier == .unsupported {
                    RackStatusBadge(
                        String(
                            localized: "overview.brew_doctor.tier_unsupported",
                            defaultValue: "Unsupported Tier",
                            table: "CoreViews"
                        ),
                        tone: .warning
                    )
                }
            },
            trailing: {
                Button(
                    String(
                        localized: "overview.jump.open_brew_short",
                        defaultValue: "Apps · brew",
                        table: "CoreViews"
                    ),
                    action: onOpenBrew
                )
                .buttonStyle(.bordered)
                .controlSize(.regular)
            },
            details: {
                ForEach(findings) { finding in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(finding.sanitizedText)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        if let command = finding.redactedCommand {
                            Text(command)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        )
    }

    private func summaryText(findingCount: Int) -> String {
        guard let report else {
            return String(
                localized: "overview.doctor.not_run",
                defaultValue: "No cached snapshot yet. Run Doctor to inspect.",
                table: "CoreViews"
            )
        }
        return report.ok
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
    }
}

// MARK: - Row 3: vfox Doctor

private struct OverviewVfoxDoctorRow: View {
    let report: VfoxDoctorReport?
    let updatedAt: Date?
    let findings: [OverviewVfoxDoctorFindingItem]
    let hasAdoptableReceipts: Bool
    let isAdopting: Bool
    let isAppWriteTaskActive: Bool
    let onAdoptReceipts: () -> Void
    let onOpenVfox: () -> Void

    var body: some View {
        let isOK = report?.ok ?? true
        let findingCount = report?.findings.count ?? 0

        OverviewDiagnosticRow(
            symbolName: isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            symbolColor: isOK ? RackSemanticColor.success : RackSemanticColor.warning,
            title: String(
                localized: "overview.vfox_doctor.title",
                defaultValue: "vfox Runtime Health (vfox doctor)",
                table: "CoreViews"
            ),
            summary: summaryText(findingCount: findingCount),
            updatedAt: updatedAt,
            hasDetails: !findings.isEmpty,
            trailing: {
                if hasAdoptableReceipts {
                    Button(action: onAdoptReceipts) {
                        HStack(spacing: RackSpacing.xxs) {
                            if isAdopting {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "checkmark.seal")
                            }
                            Text(
                                String(
                                    localized: "overview.vfox_doctor.adopt_receipts",
                                    defaultValue: "Adopt Existing Receipts",
                                    table: "CoreViews"
                                )
                            )
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(isAdopting || isAppWriteTaskActive)
                    .accessibilityIdentifier("cmdrack.overview.adoptVfoxReceipts")
                }

                Button(
                    String(
                        localized: "overview.jump.open_vfox_short",
                        defaultValue: "SDKs · vfox",
                        table: "CoreViews"
                    ),
                    action: onOpenVfox
                )
                .buttonStyle(.bordered)
                .controlSize(.regular)
            },
            details: {
                ForEach(findings) { finding in
                    HStack(alignment: .firstTextBaseline, spacing: RackSpacing.xs) {
                        RackStatusBadge(finding.severityLabel, tone: .warning)
                        Text(finding.sanitizedMessage)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        )
    }

    private func summaryText(findingCount: Int) -> String {
        guard let report else {
            return String(
                localized: "overview.doctor.not_run",
                defaultValue: "No cached snapshot yet. Run Doctor to inspect.",
                table: "CoreViews"
            )
        }
        return report.ok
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
    }
}

// MARK: - Row 4: Zsh Startup Chain

private struct OverviewZshChainRow: View {
    let scan: ZshStartupChainScanResult?
    let conflicts: [OverviewShellConflictItem]
    let onOpenTerminal: () -> Void

    var body: some View {
        let isOptimal = (scan?.initOrderStatus == .optimal) && conflicts.isEmpty

        OverviewDiagnosticRow(
            symbolName: isOptimal ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            symbolColor: isOptimal ? RackSemanticColor.success : RackSemanticColor.warning,
            title: String(
                localized: "overview.shell.title",
                defaultValue: "Zsh Startup-Chain & PATH Order",
                table: "CoreViews"
            ),
            summary: shellOrderSummary,
            hasDetails: !conflicts.isEmpty,
            trailing: {
                Button(
                    String(
                        localized: "overview.jump.terminal_tools",
                        defaultValue: "Fix in Terminal Tools",
                        table: "CoreViews"
                    ),
                    action: onOpenTerminal
                )
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityIdentifier("cmdrack.overview.openTerminal")
            },
            details: {
                ForEach(conflicts) { conflict in
                    HStack(alignment: .firstTextBaseline, spacing: RackSpacing.xxs) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(RackSemanticColor.warning)
                            .accessibilityHidden(true)
                        Text(
                            String(
                                localized: "overview.shell.conflict_row",
                                defaultValue:
                                    "Conflicting manager '\(conflict.manager)' in \(conflict.filename):\(conflict.lineNumber)",
                                table: "CoreViews"
                            )
                        )
                        .font(RackTypography.code)
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                    }
                }
            }
        )
    }

    private var shellOrderSummary: String {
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
}
