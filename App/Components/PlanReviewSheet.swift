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
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let presentedPlan: PresentedActionPlan

    @State private var items: [ReviewedOperationItem] = []
    @State private var isReverifying = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    singleUseNoticeBanner

                    if isReverifying && items.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(
                                String(
                                    localized: "plan.review.running_live_preview",
                                    defaultValue: "Re-running live --dry-run and runtime guardrail checks…"
                                )
                            )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 20)
                    } else {
                        ForEach(items) { item in
                            operationCard(for: item)
                        }
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footerActions
        }
        .frame(width: 660, height: 540)
        .task(id: presentedPlan.id) {
            await runLiveVerification()
        }
    }

    // MARK: - Header & Security Banner

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.shield.fill")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(String(localized: "plan.review.title", defaultValue: "Review Proposed Action Plan"))
                    .font(.headline)

                let sourceLabel =
                    presentedPlan.plan.source == .mcp
                    ? String(localized: "plan.source.mcp", defaultValue: "MCP Client")
                    : String(localized: "plan.source.cli", defaultValue: "CLI")
                let timestamp = presentedPlan.plan.createdAt.formatted(date: .abbreviated, time: .shortened)
                let shortID = String(presentedPlan.plan.planID.uuidString.lowercased().prefix(8))

                Text(
                    String(
                        localized: "plan.review.metadata",
                        defaultValue: "Source: \(sourceLabel) · Plan \(shortID) · Generated \(timestamp)"
                    )
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if isReverifying {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var singleUseNoticeBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.shield")
                .foregroundStyle(.secondary)
            Text(
                String(
                    localized: "plan.review.security_notice",
                    defaultValue:
                        "This single-use plan has been consumed to prevent replay. Every operation below was re-verified locally with live Homebrew --dry-run and vfox runtime guardrails before execution."
                )
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - Operation Preview Card

    private func operationCard(for item: ReviewedOperationItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(item.operation.engine == .brew ? "Homebrew" : "vfox")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())

                Text(actionTitle(for: item.operation.action))
                    .font(.subheadline.weight(.semibold))

                Text(displayTarget(for: item.operation))
                    .font(.subheadline.monospaced())
                    .textSelection(.enabled)

                if let resolvedKind = item.resolvedKind, item.operation.engine == .brew {
                    Text(resolvedKind == .cask ? "Cask" : "Formula")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }

                Spacer()

                if item.isCompleted {
                    Label(
                        String(localized: "plan.review.operation_completed", defaultValue: "Completed"),
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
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
            } else if item.needsKindSelection {
                VStack(alignment: .leading, spacing: 8) {
                    Label(
                        String(
                            localized: "plan.review.ambiguous_kind",
                            defaultValue:
                                "'\(item.operation.target)' exists as both a Homebrew Formula and Cask. Choose which package kind to verify and execute:"
                        ),
                        systemImage: "questionmark.circle.fill"
                    )
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)

                    HStack(spacing: 10) {
                        Button {
                            Task { await selectBrewPackageKind(itemID: item.id, kind: .formula) }
                        } label: {
                            Text(String(localized: "plan.review.choose_formula", defaultValue: "Choose Formula"))
                                .frame(minHeight: 36)
                                .padding(.horizontal, 10)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.bordered)

                        Button {
                            Task { await selectBrewPackageKind(itemID: item.id, kind: .cask) }
                        } label: {
                            Text(String(localized: "plan.review.choose_cask", defaultValue: "Choose Cask"))
                                .frame(minHeight: 36)
                                .padding(.horizontal, 10)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if !item.isCompleted, let errorText = item.previewError {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if !item.isCompleted, let brewPlan = item.brewPlan {
                if brewPlan.shouldRedirectToVfox, let classification = brewPlan.guardrailClassification {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(
                            String(
                                localized: "plan.review.guardrail_warning",
                                defaultValue:
                                    "Language runtime '\(item.operation.target)' should be managed by vfox plugin '\(classification.vfoxPlugin ?? "vfox")' to avoid PATH shadowing."
                            ),
                            systemImage: "arrow.triangle.branch"
                        )
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)

                        HStack(spacing: 10) {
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
                                    .frame(minHeight: 36)
                                    .padding(.horizontal, 8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderedProminent)
                            }

                            Button {
                                Task { await bypassGuardrailForOperation(itemID: item.id) }
                            } label: {
                                Text(
                                    String(
                                        localized: "plan.review.bypass_guardrail",
                                        defaultValue: "Still Plan via Homebrew"
                                    )
                                )
                                .frame(minHeight: 36)
                                .padding(.horizontal, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(10)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    if brewPlan.requiresElevation {
                        Label(
                            String(
                                localized: "plan.review.elevation_warning",
                                defaultValue:
                                    "Administrator privileges required (\(brewPlan.elevationReasons.joined(separator: ", "))). The terminal drawer will open for secure authentication."
                            ),
                            systemImage: "lock.fill"
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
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
                    }

                    if !brewPlan.dryRunOutput.isEmpty {
                        DisclosureGroup(
                            String(localized: "plan.review.live_dry_run", defaultValue: "Live --dry-run Output")
                        ) {
                            ScrollView {
                                Text(brewPlan.dryRunOutput)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                            }
                            .frame(maxHeight: 110)
                            .background(
                                Color(nsColor: .textBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                        }
                        .font(.caption.weight(.medium))
                    }
                }
            }

            if !item.isCompleted, let vfoxSummary = item.vfoxPreviewSummary {
                Text(vfoxSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Footer Buttons (Locked Accessibility Identifiers)

    private var footerActions: some View {
        HStack(spacing: 10) {
            Button {
                appState.dismissPlanReview(id: presentedPlan.id)
                dismiss()
            } label: {
                Text(String(localized: "common.cancel", defaultValue: "Cancel"))
                    .frame(minWidth: 84, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("cmdrack.plan.cancel")

            Spacer()

            Button {
                Task { await runLiveVerification() }
            } label: {
                Label(
                    String(localized: "plan.review.reverify", defaultValue: "Re-verify"),
                    systemImage: "arrow.clockwise"
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .disabled(isReverifying)

            Button {
                approveAndLaunchExecution()
            } label: {
                Label(
                    String(localized: "plan.review.approve_execute", defaultValue: "Approve & Execute"),
                    systemImage: "play.fill"
                )
                .frame(minHeight: 36)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canApprove)
            .accessibilityIdentifier("cmdrack.plan.confirm")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Live Verification & Execution Logic

    private var canApprove: Bool {
        let unfinished = items.filter { !$0.isCompleted }
        guard !isReverifying, !appState.hasActiveWriteTask, !unfinished.isEmpty else {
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
            await verifyOperation(at: index, bypassRuntimeGuardrail: false)
        }
        isReverifying = false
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
            if operation.action == .uninstall {
                items[index].previewError = String(
                    localized: "plan.review.error.vfox_uninstall_unsupported",
                    defaultValue: "vfox uninstall via ActionPlan is not yet supported."
                )
                items[index].isLoading = false
                return
            }

            let pluginInstalled = appState.vfoxService.installedPluginDirectory(for: operation.target) != nil
            items[index].vfoxPluginInstalled = pluginInstalled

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

#Preview {
    let plan = ActionPlan(
        source: .mcp,
        operations: [
            PlanOperation(engine: .brew, action: .install, target: "jq"),
            PlanOperation(engine: .vfox, action: .install, target: "nodejs", version: "22.14.0"),
        ]
    )
    PlanReviewSheet(presentedPlan: PresentedActionPlan(plan: plan))
        .environment(AppState.preview())
}
