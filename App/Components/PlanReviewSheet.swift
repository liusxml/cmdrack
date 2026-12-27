import RackCore
import SwiftUI

private struct ReviewedOperationItem: Identifiable {
    let id: Int
    var operation: PlanOperation
    var resolvedKind: PackageKind?
    var needsKindSelection = false
    var brewPlan: BrewMutationPlan?
    var vfoxPluginInstalled: Bool?
    var vfoxPreviewSummary: String?
    var previewError: String?
    var guardrailBypassed = false
    var switchedToVfox = false
    var isCompleted = false
    var isLoading = true
}

struct PlanReviewSheet: View {
    @Environment(AppShellState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    let presentedPlan: PresentedActionPlan

    @State private var items: [ReviewedOperationItem] = []
    @State private var isReverifying = true
    @State private var isSubmitting = false

    private var isAnyItemLoading: Bool { items.contains(where: \.isLoading) }

    var body: some View {
        RackSheetScaffold(
            title: String(localized: "plan.review.title", defaultValue: "Review Proposed Action Plan"),
            subtitle: headerMetadata,
            systemImage: "checkmark.shield.fill",
            tone: .accent,
            scrollsBody: true,
            sizing: RackSheetSizing(minWidth: 620, idealWidth: 680, minHeight: 440, idealHeight: 540),
            cancel: RackSheetCancelAction(
                String(localized: "common.cancel", defaultValue: "Cancel"),
                accessibilityID: "cmdrack.plan.cancel",
                isDisabled: isSubmitting || isAnyItemLoading
            ) {
                guard !isSubmitting else { return }
                dismiss()
            },
            primary: RackSheetPrimaryAction(
                String(localized: "plan.review.approve_execute", defaultValue: "Approve & Execute"),
                accessibilityID: "cmdrack.plan.confirm",
                isDisabled: !canApprove,
                isSubmitting: isSubmitting
            ) {
                approveAndLaunchExecution()
            }
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                RackInlineBanner(
                    severity: .info,
                    style: .insetCard,
                    title: String(
                        localized: "plan.review.security_notice_title",
                        defaultValue: "Single-Use Verification"
                    ),
                    message: String(
                        localized: "plan.review.security_notice",
                        defaultValue:
                            "This single-use plan has been consumed to prevent replay. Every operation below was re-verified locally with live Homebrew dry-run and vfox runtime guardrails before execution."
                    ),
                    symbolName: "lock.shield"
                )

                if isReverifying && items.isEmpty {
                    HStack(spacing: RackSpacing.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text(
                            String(
                                localized: "plan.review.running_live_preview",
                                defaultValue: "Re-running live dry-run and runtime guardrail checks…"
                            )
                        )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, RackSpacing.lg)
                } else {
                    ForEach(items) { item in
                        operationCard(for: item)
                    }
                }
            }
        }
        .headerTrailing {
            if isReverifying {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .secondaryFooter {
            Button {
                Task { await runLiveVerification() }
            } label: {
                Label(
                    String(localized: "plan.review.reverify", defaultValue: "Re-verify"),
                    systemImage: "arrow.clockwise"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(isReverifying)
        }
        .task(id: presentedPlan.id) {
            await runLiveVerification()
        }
    }

    // MARK: - Header Metadata

    private var headerMetadata: String {
        let sourceLabel =
            presentedPlan.plan.source == .mcp
            ? String(localized: "plan.source.mcp", defaultValue: "MCP Client")
            : String(localized: "plan.source.cli", defaultValue: "CLI")
        let timestamp = presentedPlan.plan.createdAt.formatted(date: .abbreviated, time: .shortened)
        let shortID = String(presentedPlan.plan.planID.uuidString.lowercased().prefix(8))

        return String(
            localized: "plan.review.metadata",
            defaultValue: "Source: \(sourceLabel) · Plan \(shortID) · Generated \(timestamp)"
        )
    }

    // MARK: - Operation Preview Card

    private func operationCard(for item: ReviewedOperationItem) -> some View {
        VStack(alignment: .leading, spacing: RackSpacing.sm) {
            HStack(spacing: RackSpacing.xs) {
                RackStatusBadge(
                    item.operation.engine == .brew ? "Homebrew" : "vfox",
                    tone: .accent,
                    systemImage: item.operation.engine == .brew ? "shippingbox" : "wrench.and.screwdriver"
                )

                Text(actionTitle(for: item.operation.action))
                    .font(RackTypography.cardTitle)

                Text(displayTarget(for: item.operation))
                    .font(.subheadline.monospaced())
                    .textSelection(.enabled)

                if let resolvedKind = item.resolvedKind, item.operation.engine == .brew {
                    RackStatusBadge(
                        resolvedKind == .cask ? "Cask" : "Formula",
                        tone: .neutral,
                        systemImage: resolvedKind == .cask ? "macwindow" : "terminal"
                    )
                }

                Spacer(minLength: RackSpacing.xs)

                if item.isCompleted {
                    RackStatusBadge(
                        String(localized: "plan.review.operation_completed", defaultValue: "Completed"),
                        tone: .success,
                        systemImage: "checkmark.circle.fill"
                    )
                } else if item.isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if item.isCompleted {
                Text(
                    String(
                        localized: "plan.review.operation_completed_note",
                        defaultValue: "Already completed in an earlier attempt and will be skipped on retry."
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } else if item.needsKindSelection {
                ambiguousKindWarning(for: item)
            }

            if !item.isCompleted, let errorText = item.previewError {
                RackInlineBanner(
                    severity: .error,
                    style: .insetCard,
                    message: errorText,
                    expandsMessage: true
                )
            }

            if !item.isCompleted, let brewPlan = item.brewPlan {
                brewPlanSection(for: item, brewPlan: brewPlan)
            }

            if !item.isCompleted, let vfoxSummary = item.vfoxPreviewSummary {
                Text(vfoxSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rackSectionCardSurface(padding: RackSpacing.md)
    }

    private func ambiguousKindWarning(for item: ReviewedOperationItem) -> some View {
        VStack(alignment: .leading, spacing: RackSpacing.xs) {
            Label(
                String(
                    localized: "plan.review.ambiguous_kind",
                    defaultValue:
                        "'\(item.operation.target)' exists as both a Homebrew Formula and Cask. Choose which package kind to verify and execute:"
                ),
                systemImage: "questionmark.circle.fill"
            )
            .font(.callout.weight(.medium))
            .foregroundStyle(RackSemanticTone.warning.foregroundColor)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: RackSpacing.xs) {
                Button(String(localized: "plan.review.choose_formula", defaultValue: "Choose Formula")) {
                    Task { await selectBrewPackageKind(itemID: item.id, kind: .formula) }
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(item.isLoading || isSubmitting)

                Button(String(localized: "plan.review.choose_cask", defaultValue: "Choose Cask")) {
                    Task { await selectBrewPackageKind(itemID: item.id, kind: .cask) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(item.isLoading || isSubmitting)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(RackSpacing.sm)
        .background(
            RackSemanticTone.warning.backgroundTint(contrast: colorSchemeContrast),
            in: RackRadius.controlShape
        )
        .overlay {
            RackRadius.controlShape.strokeBorder(
                RackSemanticTone.warning.borderColor(
                    contrast: colorSchemeContrast,
                    differentiateWithoutColor: differentiateWithoutColor
                ),
                lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
            )
        }
    }

    @ViewBuilder
    private func brewPlanSection(for item: ReviewedOperationItem, brewPlan: BrewMutationPlan) -> some View {
        if brewPlan.shouldRedirectToVfox, let classification = brewPlan.guardrailClassification {
            VStack(alignment: .leading, spacing: RackSpacing.xs) {
                Label(
                    String(
                        localized: "plan.review.guardrail_warning",
                        defaultValue:
                            "Language runtime '\(item.operation.target)' should be managed by vfox plugin '\(classification.vfoxPlugin ?? "vfox")' to avoid PATH shadowing."
                    ),
                    systemImage: "arrow.triangle.branch"
                )
                .font(.callout.weight(.medium))
                .foregroundStyle(RackSemanticTone.warning.foregroundColor)
                .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: RackSpacing.xs) {
                    if let plugin = classification.vfoxPlugin {
                        Button {
                            Task {
                                await switchOperationToVfox(
                                    itemID: item.id,
                                    plugin: plugin,
                                    version: classification.suggestedVersion ?? "latest"
                                )
                            }
                        } label: {
                            Label(
                                String(
                                    localized: "plan.review.switch_to_vfox",
                                    defaultValue: "Switch to vfox (\(plugin))"
                                ),
                                systemImage: "wrench.and.screwdriver"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                        .disabled(item.isLoading || isSubmitting)
                    }

                    Button(
                        String(
                            localized: "plan.review.bypass_guardrail",
                            defaultValue: "Still Plan via Homebrew"
                        )
                    ) {
                        Task { await bypassGuardrailForOperation(itemID: item.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(item.isLoading || isSubmitting)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(RackSpacing.sm)
            .background(
                RackSemanticTone.warning.backgroundTint(contrast: colorSchemeContrast),
                in: RackRadius.controlShape
            )
            .overlay {
                RackRadius.controlShape.strokeBorder(
                    RackSemanticTone.warning.borderColor(
                        contrast: colorSchemeContrast,
                        differentiateWithoutColor: differentiateWithoutColor
                    ),
                    lineWidth: RackSurface.borderLineWidth(contrast: colorSchemeContrast)
                )
            }
        } else {
            if brewPlan.requiresElevation {
                RackInlineBanner(
                    severity: .warning,
                    style: .insetCard,
                    message: String(
                        localized: "plan.review.elevation_warning",
                        defaultValue:
                            "Administrator privileges required (\(brewPlan.elevationReasons.joined(separator: ", "))). The terminal drawer will open for secure authentication."
                    ),
                    symbolName: "lock.fill"
                )
            }

            if !brewPlan.affectedPackages.isEmpty {
                Text(
                    String(
                        localized: "plan.review.affected_packages",
                        defaultValue: "Affected packages: \(brewPlan.affectedPackages.joined(separator: ", "))"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }

            if !brewPlan.dryRunOutput.isEmpty {
                DisclosureGroup(
                    String(localized: "plan.review.live_dry_run", defaultValue: "Live Dry-Run Output")
                ) {
                    RackCodeContainer(
                        text: brewPlan.dryRunOutput,
                        axes: .horizontal
                    )
                    .padding(.top, RackSpacing.xxs)
                }
                .font(.caption.weight(.medium))
            }
        }
    }

    // MARK: - Live Verification & Execution Logic

    private var canApprove: Bool {
        let unfinished = items.filter { !$0.isCompleted }
        guard !isReverifying, !isSubmitting, !isAnyItemLoading, !appState.hasActiveWriteTask, !unfinished.isEmpty else {
            return false
        }
        return unfinished.allSatisfy { item in
            guard !item.isLoading, !item.needsKindSelection, item.previewError == nil else {
                return false
            }
            if let brewPlan = item.brewPlan, brewPlan.shouldRedirectToVfox {
                return false
            }
            return true
        }
    }

    private func runLiveVerification() async {
        isReverifying = true
        defer { isReverifying = false }
        let completedSet = presentedPlan.completedOperationIndices
        items = presentedPlan.plan.operations.enumerated().map { index, operation in
            let done = completedSet.contains(index)
            return ReviewedOperationItem(
                id: index,
                operation: operation,
                resolvedKind: operation.packageKind,
                isCompleted: done,
                isLoading: !done
            )
        }

        for index in items.indices where !items[index].isCompleted {
            if Task.isCancelled {
                for idx in items.indices where items[idx].isLoading {
                    items[idx].isLoading = false
                }
                return
            }
            await verifyOperation(at: index, bypassRuntimeGuardrail: false)
        }
        if Task.isCancelled {
            for idx in items.indices where items[idx].isLoading {
                items[idx].isLoading = false
            }
        }
    }

    private func verifyOperation(
        at index: Int,
        bypassRuntimeGuardrail: Bool,
        explicitKindOverride: PackageKind? = nil
    ) async {
        guard items.indices.contains(index), !items[index].isCompleted else { return }
        items[index].isLoading = true
        items[index].previewError = nil
        items[index].needsKindSelection = false

        let operation = items[index].operation
        switch operation.engine {
        case .brew:
            let kindResolution = resolveBrewPackageKind(
                for: operation,
                explicitOverride: explicitKindOverride ?? items[index].resolvedKind
            )
            guard let kind = kindResolution.kind else {
                items[index].resolvedKind = nil
                items[index].brewPlan = nil
                items[index].needsKindSelection = kindResolution.isAmbiguous
                items[index].isLoading = false
                return
            }
            items[index].resolvedKind = kind
            let mutationAction: BrewMutationAction
            switch operation.action {
            case .install:
                mutationAction = .install
            case .upgrade:
                mutationAction = .upgrade
            case .uninstall:
                mutationAction = .uninstall
            case .switchSDK:
                items[index].previewError = String(
                    localized: "plan.review.error.brew_switch_unsupported",
                    defaultValue: "Homebrew does not support switch_sdk operations."
                )
                items[index].isLoading = false
                return
            }

            do {
                let plan = try await appState.brewService.plan(
                    action: mutationAction,
                    kind: kind,
                    target: operation.target,
                    bypassRuntimeGuardrail: bypassRuntimeGuardrail
                )
                items[index].brewPlan = plan
                items[index].guardrailBypassed = bypassRuntimeGuardrail
            } catch {
                items[index].previewError = error.localizedDescription()
            }

        case .vfox:
            let pluginInstalled = appState.vfoxService.installedPluginDirectory(for: operation.target) != nil
            items[index].vfoxPluginInstalled = pluginInstalled

            if operation.action == .uninstall {
                guard let concreteVersion = operation.version?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !concreteVersion.isEmpty,
                    concreteVersion.lowercased() != "latest"
                else {
                    items[index].previewError = String(
                        localized: "plan.review.error.vfox_uninstall_requires_version",
                        defaultValue:
                            "vfox uninstall requires an explicit concrete version (cannot be omitted or 'latest')."
                    )
                    items[index].isLoading = false
                    return
                }
                guard pluginInstalled else {
                    items[index].previewError = String(
                        localized: "plan.review.error.vfox_plugin_not_installed",
                        defaultValue: "vfox plugin '\(operation.target)' is not installed."
                    )
                    items[index].isLoading = false
                    return
                }
                items[index].vfoxPreviewSummary = String(
                    localized: "plan.review.vfox.uninstall",
                    defaultValue: "Will run vfox uninstall \(operation.target)@\(concreteVersion)."
                )
                items[index].isLoading = false
                return
            }

            if let projectPath = operation.projectPath {
                let projectURL = URL(fileURLWithPath: projectPath)
                let isDir = (try? projectURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if !isDir {
                    items[index].previewError = String(
                        localized: "plan.review.error.project_missing",
                        defaultValue: "Project directory does not exist: \(projectPath)"
                    )
                    items[index].isLoading = false
                    return
                }
            }

            let versionDisplay = operation.version ?? "latest"
            let sdkSpec = "\(operation.target)@\(versionDisplay)"
            switch operation.action {
            case .switchSDK:
                if let projectPath = operation.projectPath {
                    items[index].vfoxPreviewSummary = String(
                        localized: "plan.review.vfox.project_switch",
                        defaultValue: "Will bind \(sdkSpec) in \(projectPath)/.vfox.toml via vfox use -p."
                    )
                } else {
                    items[index].vfoxPreviewSummary = String(
                        localized: "plan.review.vfox.global_switch",
                        defaultValue:
                            "Will switch global default for \(operation.target) to \(versionDisplay) via vfox use -g."
                    )
                }
            case .install, .upgrade:
                let pluginStepNote =
                    pluginInstalled
                    ? String(
                        localized: "plan.review.vfox.plugin_present",
                        defaultValue:
                            "Plugin '\(operation.target)' is already installed. Will run vfox install \(sdkSpec) (and set global default if first version)."
                    )
                    : String(
                        localized: "plan.review.vfox.plugin_will_add",
                        defaultValue: "Will run vfox add \(operation.target) → vfox install \(sdkSpec) → vfox use -g."
                    )
                items[index].vfoxPreviewSummary = pluginStepNote
            case .uninstall:
                break
            }
        }

        items[index].isLoading = false
    }

    private func switchOperationToVfox(itemID: Int, plugin: String, version: String) async {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        items[index].operation = PlanOperation(
            engine: .vfox,
            action: .install,
            target: plugin,
            version: version,
            projectPath: items[index].operation.projectPath
        )
        items[index].brewPlan = nil
        items[index].switchedToVfox = true
        await verifyOperation(at: index, bypassRuntimeGuardrail: false)
    }

    private func selectBrewPackageKind(itemID: Int, kind: PackageKind) async {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let existing = items[index].operation
        items[index].operation = PlanOperation(
            engine: existing.engine,
            action: existing.action,
            target: existing.target,
            version: existing.version,
            projectPath: existing.projectPath,
            packageKind: kind
        )
        items[index].resolvedKind = kind
        items[index].needsKindSelection = false
        await verifyOperation(
            at: index, bypassRuntimeGuardrail: items[index].guardrailBypassed, explicitKindOverride: kind)
    }

    private func bypassGuardrailForOperation(itemID: Int) async {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        await verifyOperation(at: index, bypassRuntimeGuardrail: true)
    }

    private func approveAndLaunchExecution() {
        guard canApprove else { return }
        isSubmitting = true
        let unfinished =
            items
            .filter { !$0.isCompleted }
            .map { item in
                ApprovedPlanOperation(
                    index: item.id,
                    operation: item.operation,
                    brewPlan: item.brewPlan
                )
            }
        // Dismiss this modal sheet before running interactive PTY tasks so the parent window's
        // TerminalDrawerView can accept sudo/Touch ID input and Cancel (⌘.) without modal blocking.
        appState.executeApprovedPlan(presentedPlan, approvedOperations: unfinished)
        dismiss()
    }

    private func resolveBrewPackageKind(
        for operation: PlanOperation,
        explicitOverride: PackageKind?
    ) -> (kind: PackageKind?, isAmbiguous: Bool) {
        if let chosen = explicitOverride ?? operation.packageKind {
            return (chosen, false)
        }

        let token = operation.target
        let installedCask = (try? appState.catalogStore.installedRecord(kind: .cask, token: token)) != nil
        let installedFormula = (try? appState.catalogStore.installedRecord(kind: .formula, token: token)) != nil

        if operation.action == .upgrade || operation.action == .uninstall {
            if installedCask && !installedFormula {
                return (.cask, false)
            }
            if installedFormula && !installedCask {
                return (.formula, false)
            }
            if installedCask && installedFormula {
                return (nil, true)
            }
        }

        let catalogCask =
            installedCask || ((try? appState.catalogStore.catalogRecord(kind: .cask, token: token)) != nil)
        let catalogFormula =
            installedFormula || ((try? appState.catalogStore.catalogRecord(kind: .formula, token: token)) != nil)

        if catalogCask && catalogFormula {
            return (nil, true)
        }
        if catalogCask {
            return (.cask, false)
        }
        return (.formula, false)
    }

    private func actionTitle(for action: PlanActionKind) -> String {
        switch action {
        case .install:
            String(localized: "plan.action.install", defaultValue: "Install")
        case .upgrade:
            String(localized: "plan.action.upgrade", defaultValue: "Upgrade")
        case .uninstall:
            String(localized: "plan.action.uninstall", defaultValue: "Uninstall")
        case .switchSDK:
            String(localized: "plan.action.switch_sdk", defaultValue: "Switch SDK")
        }
    }

    private func displayTarget(for operation: PlanOperation) -> String {
        if let version = operation.version, !version.isEmpty {
            return "\(operation.target)@\(version)"
        }
        return operation.target
    }
}

#Preview("Plan Review") {
    let plan = ActionPlan(
        source: .mcp,
        operations: [
            PlanOperation(engine: .brew, action: .install, target: "jq"),
            PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22.14.0"),
        ]
    )
    PlanReviewSheet(presentedPlan: PresentedActionPlan(plan: plan))
        .environment(AppShellState.preview())
}
