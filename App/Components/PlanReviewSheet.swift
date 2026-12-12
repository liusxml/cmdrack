import RackCore
import SwiftUI

private struct ReviewedOperationItem: Identifiable {
    let id: Int
    var operation: PlanOperation
    var resolvedKind: PackageKind?
    var brewPlan: BrewMutationPlan?
    var vfoxPluginInstalled: Bool?
    var vfoxPreviewSummary: String?
    var previewError: String?
    var guardrailBypassed = false
    var switchedToVfox = false
    var isLoading = true
}

struct PlanReviewSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let presentedPlan: PresentedActionPlan

    @State private var items: [ReviewedOperationItem] = []
    @State private var isReverifying = true
    @State private var isExecuting = false
    @State private var executionStatusText: String?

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

                    if let status = executionStatusText {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(status)
                                .font(.callout)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            Color.accentColor.opacity(0.1),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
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

                Spacer()

                if item.isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if let errorText = item.previewError {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let brewPlan = item.brewPlan {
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

            if let vfoxSummary = item.vfoxPreviewSummary {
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
                appState.pendingPlanReview = nil
                dismiss()
            } label: {
                Text(String(localized: "common.cancel", defaultValue: "Cancel"))
                    .frame(minWidth: 84, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .keyboardShortcut(.cancelAction)
            .disabled(isExecuting)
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
            .disabled(isReverifying || isExecuting)

            Button {
                Task { await approveAndExecute() }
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
        guard !isReverifying, !isExecuting, !items.isEmpty else {
            return false
        }
        return items.allSatisfy { item in
            guard !item.isLoading, item.previewError == nil else {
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
        items = presentedPlan.plan.operations.enumerated().map { index, operation in
            ReviewedOperationItem(id: index, operation: operation)
        }

        for index in items.indices {
            await verifyOperation(at: index, bypassRuntimeGuardrail: false)
        }
        isReverifying = false
    }

    private func verifyOperation(at index: Int, bypassRuntimeGuardrail: Bool) async {
        guard items.indices.contains(index) else { return }
        items[index].isLoading = true
        items[index].previewError = nil

        let operation = items[index].operation
        switch operation.engine {
        case .brew:
            let kind = inferBrewPackageKind(for: operation.target)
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

    private func bypassGuardrailForOperation(itemID: Int) async {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        await verifyOperation(at: index, bypassRuntimeGuardrail: true)
    }

    private func approveAndExecute() async {
        guard canApprove else { return }
        isExecuting = true
        appState.expandAndFocusTerminalDrawer()

        let snapshot = items
        do {
            for item in snapshot {
                executionStatusText = String(
                    localized: "plan.review.executing_item",
                    defaultValue:
                        "Executing \(item.operation.engine.rawValue) \(item.operation.action.rawValue) \(item.operation.target)…"
                )

                switch item.operation.engine {
                case .brew:
                    guard let brewPlan = item.brewPlan else { continue }
                    let result = try await appState.brewService.execute(
                        plan: brewPlan,
                        interactiveRunner: appState.terminalRunner
                    )
                    if result.wasCancelled {
                        isExecuting = false
                        executionStatusText = nil
                        return
                    }

                case .vfox:
                    let version = item.operation.version ?? "latest"
                    switch item.operation.action {
                    case .install, .upgrade:
                        let result = try await appState.vfoxService.installVersion(
                            plugin: item.operation.target,
                            version: version,
                            setGlobalIfFirst: true,
                            interactiveRunner: appState.terminalRunner
                        )
                        if result.wasCancelled {
                            isExecuting = false
                            executionStatusText = nil
                            return
                        }
                    case .switchSDK:
                        if let projectPath = item.operation.projectPath {
                            try await appState.vfoxService.useProjectVersion(
                                plugin: item.operation.target,
                                version: version,
                                projectDirectory: URL(fileURLWithPath: projectPath, isDirectory: true)
                            )
                        } else {
                            try await appState.vfoxService.useGlobalVersion(
                                plugin: item.operation.target,
                                version: version
                            )
                        }
                    case .uninstall:
                        throw RackError.commandFailed(
                            command: "vfox uninstall \(item.operation.target)",
                            exitCode: CLIExitCode.validationError.rawValue,
                            stderrSummary: "Uninstall via ActionPlan is not yet supported for vfox."
                        )
                    }
                }
            }

            isExecuting = false
            executionStatusText = nil
            appState.pendingPlanReview = nil
            dismiss()
        } catch {
            isExecuting = false
            executionStatusText = nil
            appState.errorCenter.present(error: error, context: "Execute Reviewed ActionPlan")
        }
    }

    private func inferBrewPackageKind(for token: String) -> PackageKind {
        if (try? appState.catalogStore.installedRecord(kind: .cask, token: token)) != nil {
            return .cask
        }
        if (try? appState.catalogStore.installedRecord(kind: .formula, token: token)) != nil {
            return .formula
        }
        if (try? appState.catalogStore.catalogRecord(kind: .cask, token: token)) != nil,
            (try? appState.catalogStore.catalogRecord(kind: .formula, token: token)) == nil
        {
            return .cask
        }
        return .formula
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
