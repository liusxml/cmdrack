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
    var isImporting = false
    var isExecuting = false
    var statusMessage: String?
    var errorMessage: String?

    @ObservationIgnored private let orchestrator: BrewBundleOrchestrator
    @ObservationIgnored private let router: CommandExecutionRouter

    init(appState: AppShellState) {
        self.orchestrator = BrewBundleOrchestrator(
            paths: appState.paths,
            runtimeGuardrail: appState.runtimeGuardrail
        )
        self.router = CommandExecutionRouter(
            paths: appState.paths,
            pipeRunner: appState.commandRunner,
            coordinator: appState.engineCoordinator,
            eventBus: appState.eventBus
        )
    }

    var canExecute: Bool {
        guard let bundlePlan else { return false }
        return bundlePlan.isSafe && bundlePlan.totalBrewInstallCount > 0 && !isExecuting
    }

    func importBrewfile(from url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        isImporting = true
        errorMessage = nil
        statusMessage = nil
        defer { isImporting = false }

        do {
            let plan = try orchestrator.readAndPlan(from: url)
            selectedFileURL = url
            bundlePlan = plan
            if !plan.isSafe {
                errorMessage = String(
                    localized: "brewops.bundle.error.unsafe",
                    defaultValue: "Unsafe Brewfile constructs detected. Dynamic Ruby code is blocked.",
                    table: "BrewOps"
                )
            }
        } catch {
            bundlePlan = nil
            errorMessage = error.localizedDescription
        }
    }

    func executeSanitizedBundle() async {
        guard let bundlePlan, bundlePlan.isSafe, !isExecuting else { return }
        isExecuting = true
        errorMessage = nil
        statusMessage = nil
        defer { isExecuting = false }

        do {
            let pkg = try orchestrator.prepareExecution(for: bundlePlan)
            defer { BrewBundleOrchestrator.cleanupTempBrewfile(at: pkg.tempBrewfileURL) }
            _ = try await router.execute(pkg.descriptor, taskTitle: "brew bundle install")
            statusMessage = String(
                localized: "brewops.bundle.action.completed",
                defaultValue: "Sanitized Brewfile installation completed.",
                table: "BrewOps"
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func copySanitizedBrewfile() {
        guard let text = bundlePlan?.sanitizedBrewfileText, !text.isEmpty else { return }
        RackPasteboard.copy(text)
        statusMessage = String(
            localized: "brewops.common.copied",
            defaultValue: "Copied CLI command.",
            table: "BrewOps"
        )
    }
}
