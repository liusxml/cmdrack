import AppKit
import Foundation
import Observation
import RackCore

enum VfoxAdvancedWorkflowTab: String, CaseIterable, Identifiable, Sendable {
    case installAlias
    case linkLocal
    case aliases
    case migrate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .installAlias:
            String(localized: "vfox.adv.tab.install", defaultValue: "Install", table: "VfoxWorkbench")
        case .linkLocal:
            String(localized: "vfox.adv.tab.link", defaultValue: "Link", table: "VfoxWorkbench")
        case .aliases:
            String(localized: "vfox.adv.tab.aliases", defaultValue: "Aliases", table: "VfoxWorkbench")
        case .migrate:
            String(localized: "vfox.adv.tab.migrate", defaultValue: "Migrate", table: "VfoxWorkbench")
        }
    }
}

/// Transient sheet-scoped `@Observable @MainActor` store backing `VfoxAdvancedWorkflowsSheet`.
/// Owned via `@State private var` in the sheet so dismissal frees memory immediately.
@Observable
@MainActor
final class VfoxMigrationSheetStore {
    var activeTab: VfoxAdvancedWorkflowTab = .installAlias
    var statusMessage: String?
    var errorMessage: String?
    var isWorking = false

    // Install --as <alias>
    var installVersionText = ""
    var installAliasText = ""

    // Link local SDK (hooks/detect.lua preflight -> .fileImporter fallback)
    var detectLinkOutcome: VfoxDetectLinkOutcome?
    var manualLinkVersionText = ""
    var manualLinkPathText = ""
    var isManualPathImporterPresented = false

    // 3-arg alias CRUD
    var aliasesState: LoadableState<[String: String]> = .idle
    var aliasNameDraft = ""
    var aliasVersionDraft = ""

    // >= 1.5x SDK storage migration (deferred-TCC safe)
    var destinationPathText = ""
    var isDestinationImporterPresented = false
    var migrationPreflight: VfoxSDKMigrationPreflight?

    func installWithAlias(plugin: String, appState: AppShellState) async {
        guard !isWorking else { return }
        let workflows = VfoxAdvancedWorkflows(paths: appState.paths)
        errorMessage = nil
        statusMessage = nil

        do {
            let descriptor = try workflows.installWithAliasDescriptor(
                plugin: plugin,
                version: installVersionText,
                alias: installAliasText
            )
            if appState.isPreviewMode || appState.isUITestMode {
                statusMessage = descriptor.arguments.joined(separator: " ")
                return
            }
            isWorking = true
            defer { isWorking = false }
            _ = try await run(descriptor, appState: appState, provenancePlugin: plugin)
            statusMessage = String(
                localized: "vfox.adv.install.success",
                defaultValue: "Installed \(plugin)@\(installVersionText) as '\(installAliasText)'.",
                table: "VfoxWorkbench"
            )
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func checkDetectHook(plugin: String, appState: AppShellState) {
        errorMessage = nil
        statusMessage = nil
        let workflows = VfoxAdvancedWorkflows(paths: appState.paths)
        let pluginDir = appState.paths.vfoxPluginsDirURL.appendingPathComponent(plugin, isDirectory: true)
        do {
            detectLinkOutcome = try workflows.detectAndLinkPlan(plugin: plugin, pluginDir: pluginDir)
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func runAutoDetectLink(plugin: String, appState: AppShellState) async {
        guard !isWorking, case let .ready(descriptor) = detectLinkOutcome else { return }
        errorMessage = nil
        statusMessage = nil
        if appState.isPreviewMode || appState.isUITestMode {
            statusMessage = descriptor.arguments.joined(separator: " ")
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await run(descriptor, appState: appState, provenancePlugin: plugin)
            statusMessage = String(
                localized: "vfox.adv.link.success",
                defaultValue: "Linked local SDK for '\(plugin)'.",
                table: "VfoxWorkbench"
            )
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func handleManualPathImport(_ result: Result<URL, any Error>) {
        if case let .success(url) = result {
            manualLinkPathText = url.standardizedFileURL.path
        } else if case let .failure(error) = result {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func runManualLink(plugin: String, appState: AppShellState) async {
        guard !isWorking else { return }
        errorMessage = nil
        statusMessage = nil
        let workflows = VfoxAdvancedWorkflows(paths: appState.paths)
        do {
            let descriptor = try workflows.manualLinkDescriptor(
                plugin: plugin,
                version: manualLinkVersionText,
                targetPath: manualLinkPathText
            )
            if appState.isPreviewMode || appState.isUITestMode {
                statusMessage = descriptor.arguments.joined(separator: " ")
                return
            }
            isWorking = true
            defer { isWorking = false }
            _ = try await run(descriptor, appState: appState, provenancePlugin: plugin)
            statusMessage = String(
                localized: "vfox.adv.link.success",
                defaultValue: "Linked local SDK for '\(plugin)'.",
                table: "VfoxWorkbench"
            )
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func refreshAliases(plugin: String, appState: AppShellState) async {
        aliasesState.beginLoading()
        if appState.isPreviewMode || appState.isUITestMode {
            aliasesState = .loaded([:])
            return
        }
        let descriptor = TypedCommandDescriptor.vfoxRead(paths: appState.paths, arguments: ["alias", "list", plugin])
        do {
            let output = try await run(descriptor, appState: appState)
            aliasesState = .loaded(VfoxAdvancedWorkflows.parseAliasListOutput(output.stdoutString))
        } catch {
            aliasesState.fail(message: CredentialRedactor.redact(error.localizedDescription))
        }
    }

    func setAlias(plugin: String, appState: AppShellState) async {
        guard !isWorking else { return }
        errorMessage = nil
        statusMessage = nil
        let workflows = VfoxAdvancedWorkflows(paths: appState.paths)
        do {
            let descriptor = try workflows.aliasSetDescriptor(
                plugin: plugin,
                alias: aliasNameDraft,
                version: aliasVersionDraft
            )
            if appState.isPreviewMode || appState.isUITestMode {
                var next = aliasesState.value ?? [:]
                next[aliasNameDraft] = aliasVersionDraft
                aliasesState = .loaded(next)
                aliasNameDraft = ""
                aliasVersionDraft = ""
                return
            }
            isWorking = true
            defer { isWorking = false }
            _ = try await run(descriptor, appState: appState)
            aliasNameDraft = ""
            aliasVersionDraft = ""
            await refreshAliases(plugin: plugin, appState: appState)
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func unsetAlias(plugin: String, alias: String, appState: AppShellState) async {
        guard !isWorking else { return }
        errorMessage = nil
        statusMessage = nil
        let workflows = VfoxAdvancedWorkflows(paths: appState.paths)
        do {
            let descriptor = try workflows.aliasUnsetDescriptor(plugin: plugin, alias: alias)
            if appState.isPreviewMode || appState.isUITestMode {
                var next = aliasesState.value ?? [:]
                next.removeValue(forKey: alias)
                aliasesState = .loaded(next)
                return
            }
            isWorking = true
            defer { isWorking = false }
            _ = try await run(descriptor, appState: appState)
            await refreshAliases(plugin: plugin, appState: appState)
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func runEnvCleanup(appState: AppShellState) async {
        guard !isWorking else { return }
        errorMessage = nil
        statusMessage = nil
        let descriptor = VfoxAdvancedWorkflows(paths: appState.paths).envCleanupDescriptor()
        if appState.isPreviewMode || appState.isUITestMode {
            statusMessage = descriptor.arguments.joined(separator: " ")
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            _ = try await run(descriptor, appState: appState)
            statusMessage = String(
                localized: "vfox.adv.cleanup.success",
                defaultValue: "Cleaned stale vfox transient environment directories.",
                table: "VfoxWorkbench"
            )
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func handleDestinationImport(_ result: Result<URL, any Error>) {
        if case let .success(url) = result {
            destinationPathText = url.standardizedFileURL.path
        } else if case let .failure(error) = result {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func runMigrationPreflight(recentProjects: [RecentProjectRecord], appState: AppShellState) {
        errorMessage = nil
        statusMessage = nil
        migrationPreflight = nil
        let trimmedDest = destinationPathText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDest.isEmpty else {
            errorMessage = String(
                localized: "vfox.adv.migrate.missing_dest",
                defaultValue: "Choose a destination directory before running migration preflight.",
                table: "VfoxWorkbench"
            )
            return
        }
        let configured = VfoxDiskInventoryScanner(paths: appState.paths).readConfiguredSDKPath()
        let sourceURL =
            if let configured {
                AppPaths.expandTilde(configured, homeDirectoryURL: appState.paths.homeDirectoryURL)
            } else {
                appState.paths.vfoxPluginsDirURL
                    .deletingLastPathComponent()
                    .appendingPathComponent("cache", isDirectory: true)
            }
        let destURL = AppPaths.expandTilde(trimmedDest, homeDirectoryURL: appState.paths.homeDirectoryURL)
        do {
            migrationPreflight = try VfoxAdvancedWorkflows(paths: appState.paths).preflightMigrateSDKPath(
                sourceDir: sourceURL,
                destinationDir: destURL,
                recentProjects: recentProjects.map(\.path)
            )
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func revealProjectExplicitly(_ path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func run(
        _ descriptor: TypedCommandDescriptor,
        appState: AppShellState,
        provenancePlugin: String? = nil
    ) async throws(RackError) -> CommandOutput {
        if let provenancePlugin {
            _ = try appState.vfoxService.provenanceVerifier.verifyTrustedForAutoExecution(plugin: provenancePlugin)
        }
        let paths = appState.paths
        let commandRunner = appState.commandRunner
        let proxyConfig = try? appState.proxySyncService.currentEffectiveProxyConfig()
        return try await Self.execute(
            descriptor,
            paths: paths,
            commandRunner: commandRunner,
            proxyConfig: proxyConfig
        )
    }

    private nonisolated static func execute(
        _ descriptor: TypedCommandDescriptor,
        paths: AppPaths,
        commandRunner: StructuredPipeRunner,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> CommandOutput {
        try await CommandEnvironmentBuilder.withPreparedEnvironment(
            for: descriptor,
            paths: paths,
            processRole: .gui,
            proxyConfig: proxyConfig
        ) { prepared async throws(RackError) -> CommandOutput in
            try await commandRunner.run(
                descriptor.toCommandSpec(
                    environmentAdditions: prepared.environment,
                    environmentRemovals: prepared.removals
                )
            )
        }
    }
}
