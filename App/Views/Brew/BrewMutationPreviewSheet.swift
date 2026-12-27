import RackCore
import SwiftUI

/// Two-stage `--dry-run` mutation confirmation sheet unified on `RackSheetScaffold`.
struct BrewMutationPreviewSheet: View {
    let presentedPlan: PresentedBrewMutationPlan
    let sanitizedDryRunOutput: String
    let isExecuting: Bool
    let onSwitchToVfox: (String) -> Void
    let onBypassGuardrail: () -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @State private var isBypassExpanded = false

    private var plan: BrewMutationPlan { presentedPlan.plan }

    private var planSubtitle: String {
        let kindLabel = plan.kind == .cask ? "Cask" : "Formula"
        switch plan.action {
        case .upgradeAll:
            return String(
                localized: "brew.plan.subtitle.upgrade_all",
                defaultValue: "Upgrade All Outdated Packages",
                table: "CoreViews"
            )
        case .upgradeVulnerable:
            return String(
                localized: "brew.plan.subtitle.upgrade_vulnerable",
                defaultValue: "Upgrade Vulnerable Formulae",
                table: "CoreViews"
            )
        case .reinstall:
            return "Reinstall · \(kindLabel) · \(plan.target)"
        case .install, .upgrade, .uninstall:
            return "\(plan.action.rawValue.capitalized) · \(kindLabel) · \(plan.target)"
        }
    }

    var body: some View {
        RackSheetScaffold(
            title: String(
                localized: "brew.plan.sheet.title",
                defaultValue: "Review Homebrew Execution Plan",
                table: "CoreViews"
            ),
            subtitle: planSubtitle,
            isMonospacedSubtitle: plan.action != .upgradeAll && plan.action != .upgradeVulnerable,
            systemImage: "doc.text.magnifyingglass",
            tone: plan.action == .uninstall ? .destructive : .accent,
            sizing: RackSheetSizing(minWidth: 560, idealWidth: 600, minHeight: 420, idealHeight: 480),
            cancel: RackSheetCancelAction(
                String(localized: "brew.plan.sheet.cancel", defaultValue: "Cancel", table: "CoreViews"),
                accessibilityID: "cmdrack.brew.planCancel",
                isDisabled: isExecuting,
                action: onCancel
            ),
            primary: RackSheetPrimaryAction(
                plan.arguments.isEmpty && plan.skippedSelfUpgradeCommand != nil
                    ? String(
                        localized: "brew.plan.sheet.copy_terminal_cmd",
                        defaultValue: "View Terminal Command",
                        table: "CoreViews"
                    )
                    : String(
                        localized: "brew.plan.sheet.confirm",
                        defaultValue: "Confirm & Execute",
                        table: "CoreViews"
                    ),
                role: plan.action == .uninstall ? .destructive : nil,
                accessibilityID: "cmdrack.brew.planConfirm",
                isDisabled: plan.shouldRedirectToVfox
                    || (plan.arguments.isEmpty && plan.skippedSelfUpgradeCommand == nil),
                isSubmitting: isExecuting,
                action: onConfirm
            )
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                commandSummarySection

                if plan.shouldRedirectToVfox, let guardrail = plan.guardrailClassification {
                    guardrailRedirectSection(guardrail: guardrail)
                } else {
                    if let skippedCommand = plan.skippedSelfUpgradeCommand {
                        RackInlineBanner(
                            severity: .warning,
                            style: .insetCard,
                            title: String(
                                localized: "brew.plan.sheet.self_upgrade_skipped_title",
                                defaultValue: "CmdRack Self-Upgrade Skipped (ADR-5)",
                                table: "CoreViews"
                            ),
                            message: String(
                                localized: "brew.plan.sheet.self_upgrade_skipped_body",
                                defaultValue:
                                    "Quit CmdRack and run this command in Terminal to upgrade the app safely:\n\(skippedCommand)",
                                table: "CoreViews"
                            ),
                            symbolName: "exclamationmark.shield.fill"
                        )
                    }

                    if plan.requiresElevation {
                        elevationNoticeBanner
                    }

                    if !plan.affectedPackages.isEmpty {
                        affectedPackagesSection
                    }

                    dryRunOutputSection
                }
            }
        }
    }

    private var commandSummarySection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xxs) {
            Text(
                String(
                    localized: "brew.plan.sheet.command",
                    defaultValue: "Command",
                    table: "CoreViews"
                )
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            RackCodeContainer(
                text: plan.arguments.isEmpty
                    ? (plan.skippedSelfUpgradeCommand
                        ?? String(
                            localized: "brew.plan.sheet.no_command",
                            defaultValue: "No executable command.",
                            table: "CoreViews"
                        ))
                    : "brew \(plan.arguments.joined(separator: " "))",
                axes: .horizontal
            )
        }
    }

    private func guardrailRedirectSection(guardrail: OwnershipClassification) -> some View {
        let plugin = guardrail.vfoxPlugin ?? "vfox"
        return VStack(alignment: .leading, spacing: RackSpacing.sm) {
            RackInlineBanner(
                severity: .warning,
                style: .insetCard,
                message: String(
                    localized: "brew.plan.sheet.guardrail_blocked",
                    defaultValue:
                        "Blocked by runtime guardrail: '\(plan.target)' is a language runtime recommended for vfox plugin '\(plugin)'.",
                    table: "CoreViews"
                ),
                symbolName: "arrow.triangle.branch",
                actionTitle: String(
                    localized: "brew.guardrail.jump_vfox",
                    defaultValue: "Open '\(plugin)' in SDKs · vfox",
                    table: "CoreViews"
                ),
                actionProminent: true,
                onAction: { onSwitchToVfox(plugin) }
            )

            DisclosureGroup(
                isExpanded: $isBypassExpanded,
                content: {
                    Button(
                        String(
                            localized: "brew.plan.sheet.bypass_replan",
                            defaultValue: "Override Guardrail & Preview Homebrew --dry-run",
                            table: "CoreViews"
                        ),
                        action: onBypassGuardrail
                    )
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .padding(.top, RackSpacing.xs)
                },
                label: {
                    Text(
                        String(
                            localized: "brew.guardrail.escape_toggle",
                            defaultValue: "Advanced Override: Install via Homebrew Instead",
                            table: "CoreViews"
                        )
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .rackTouchHitTarget()
                }
            )
        }
    }

    private var elevationNoticeBanner: some View {
        let reasonsText = plan.elevationReasons.joined(separator: ", ")
        return RackInlineBanner(
            severity: .warning,
            style: .insetCard,
            title: String(
                localized: "brew.plan.sheet.elevation_title",
                defaultValue: "Administrator Authentication Required",
                table: "CoreViews"
            ),
            message: String(
                localized: "brew.plan.sheet.elevation_body",
                defaultValue:
                    "Reasons: \(reasonsText). The interactive terminal drawer will open and focus automatically for password or Touch ID.",
                table: "CoreViews"
            ),
            symbolName: "lock.fill"
        )
    }

    private var affectedPackagesSection: some View {
        RackSectionCard(
            title: String(
                localized: "brew.plan.sheet.affected",
                defaultValue: "Affected Packages (\(plan.affectedPackages.count))",
                table: "CoreViews"
            ),
            systemImage: "shippingbox"
        ) {
            Text(plan.affectedPackages.joined(separator: ", "))
                .font(RackTypography.code)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var dryRunOutputSection: some View {
        VStack(alignment: .leading, spacing: RackSpacing.xxs) {
            Text(
                plan.action == .reinstall
                    ? String(
                        localized: "brew.plan.sheet.reinstall_preview",
                        defaultValue: "Package Summary",
                        table: "CoreViews"
                    )
                    : String(
                        localized: "brew.plan.sheet.dry_run_output",
                        defaultValue: "Live Dry-Run Output",
                        table: "CoreViews"
                    )
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            RackCodeContainer(
                text: sanitizedDryRunOutput,
                emptyPlaceholder: String(
                    localized: "brew.plan.sheet.dry_run_empty",
                    defaultValue: "No additional dry-run output reported.",
                    table: "CoreViews"
                ),
                minHeight: 100,
                axes: .horizontal
            )
        }
    }
}
