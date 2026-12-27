import Foundation
import Observation
import RackCore

/// Tier 3B transient `@Observable @MainActor` store for `BrewBundleSheet`.
/// Held strictly inside `@State private var` so dismissal releases memory immediately.
@Observable
@MainActor
final class BrewBundleSheetStore {
    var selectedFileURL: URL?
    var bundlePlan: BrewBundlePlan?
    var dedupedVfoxRedirects: [OwnershipClassification] = []
    var brewEnvWarnings: [BrewEnvOverrideFinding] = []
    var sanitizedBrewEnvWarnings: [String] = []
    var isImporting = false
    var isExecuting = false
    var statusMessage: String?
    var errorMessage: String?

    @ObservationIgnored private weak var appState: AppShellState?
    @ObservationIgnored private var orchestrator: BrewBundleOrchestrator?

    init() {}

    func configureIfNeeded(appState: AppShellState) {
        guard self.appState !== appState else { return }
        self.appState = appState
        self.orchestrator = BrewBundleOrchestrator(
            paths: appState.paths,
            runtimeGuardrail: appState.runtimeGuardrail
        )
        refreshBrewEnvWarnings()
    }

    var canExecute: Bool {
        guard let bundlePlan else { return false }
        return bundlePlan.isSafe && bundlePlan.totalBrewInstallCount > 0 && !isExecuting
    }

    func refreshBrewEnvWarnings() {
        guard let appState else { return }
        let findings = CommandEnvironmentBuilder.auditBrewEnvOverrides(paths: appState.paths)
        brewEnvWarnings = findings
        sanitizedBrewEnvWarnings = findings.map { finding in
            let fileName = CredentialRedactor.redact(finding.fileURL.lastPathComponent)
            let safeValue = CredentialRedactor.redact(finding.value)
            return "[\(finding.scope.rawValue)] \(fileName): \(finding.key)=\(safeValue)"
        }
    }

    func importBrewfile(from url: URL) {
        guard let orchestrator else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        isImporting = true
        errorMessage = nil
        statusMessage = nil
        defer { isImporting = false }

        refreshBrewEnvWarnings()
        do {
            let plan = try orchestrator.readAndPlan(from: url)
            selectedFileURL = url
            bundlePlan = plan
            var seenTokens: Set<String> = []
            dedupedVfoxRedirects = plan.vfoxRedirects.filter { seenTokens.insert($0.formulaToken).inserted }
            if !plan.isSafe {
                errorMessage = String(
                    localized: "brewops.bundle.error.unsafe",
                    defaultValue: "Unsafe Brewfile constructs detected. Dynamic Ruby code is blocked.",
                    table: "BrewOps"
                )
            }
        } catch {
            bundlePlan = nil
            dedupedVfoxRedirects = []
            errorMessage = error.localizedDescription
        }
    }

    func executeSanitizedBundle(onDismissBeforePTY: () -> Void) {
        guard let appState, let orchestrator, let bundlePlan, bundlePlan.isSafe, !isExecuting else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            errorMessage = RackError.engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask)
                .localizedDescription()
            return
        }

        isExecuting = true
        errorMessage = nil
        statusMessage = nil

        let pkg: BrewBundleExecutionPackage
        do {
            pkg = try orchestrator.prepareExecution(for: bundlePlan)
        } catch {
            isExecuting = false
            errorMessage = error.localizedDescription
            return
        }

        if appState.isUITestMode || appState.isPreviewMode {
            BrewBundleOrchestrator.cleanupTempBrewfile(at: pkg.tempBrewfileURL)
            isExecuting = false
            statusMessage = String(
                localized: "brewops.bundle.action.completed",
                defaultValue: "Sanitized Brewfile installation completed.",
                table: "BrewOps"
            )
            return
        }

        // Dismiss the sheet and focus the terminal drawer BEFORE launching Lane B PTY.
        onDismissBeforePTY()
        appState.expandAndFocusTerminalDrawer()

        let router = appState.commandExecutionRouter
        let errorCenter = appState.errorCenter
        let brewStore = appState.workspaceStores.brew
        let tempURL = pkg.tempBrewfileURL
        let descriptor = pkg.descriptor
        Task { @MainActor in
            defer { BrewBundleOrchestrator.cleanupTempBrewfile(at: tempURL) }
            do throws(RackError) {
                let result = try await router.execute(descriptor, taskTitle: "brew bundle install")
                if !result.brewEnvWarnings.isEmpty {
                    let summary = result.brewEnvWarnings
                        .map { "\($0.key)=\(CredentialRedactor.redact($0.value))" }
                        .joined(separator: ", ")
                    brewStore.syncStatusMessage = String(
                        localized: "brewops.bundle.env_warnings_banner",
                        defaultValue: "brew.env override warnings detected: \(summary)",
                        table: "BrewOps"
                    )
                } else {
                    brewStore.syncStatusMessage = String(
                        localized: "brewops.bundle.action.completed",
                        defaultValue: "Sanitized Brewfile installation completed.",
                        table: "BrewOps"
                    )
                }
            } catch {
                errorCenter.present(error, context: "brew bundle install")
            }
        }
    }

    func copySanitizedBrewfile() {
        guard let text = bundlePlan?.sanitizedBrewfileText, !text.isEmpty else { return }
        RackPasteboard.copy(text)
        statusMessage = String(
            localized: "brewops.bundle.copied",
            defaultValue: "Copied sanitized Brewfile.",
            table: "BrewOps"
        )
    }
}
