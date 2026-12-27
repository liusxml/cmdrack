import Foundation
import Observation
import RackCore

/// Per-module `@Observable @MainActor` store powering the `Env Inspector` tab in `SDKs · vfox`.
///
/// Wraps `VfoxEnvInspector` (Fail-Closed provenance verification prior to invoking `vfox env --json`,
/// `include-path`, and `lib-path`) and opens isolated multi-tab verified shells via `TerminalSessionManager`.
@Observable
@MainActor
final class VfoxEnvInspectorStore {
    var selectedVersion: String?
    var includeFullEnvironment = false
    var isLoading = false
    var isOpeningShell = false
    var snapshot: VfoxEnvSnapshot? {
        didSet {
            recomputeCachedEntries()
        }
    }
    var sortedEnvEntries: [(key: String, value: String)] = []
    var sortedActiveSDKs: [(name: String, version: String)] = []
    var errorMessage: String?
    var statusMessage: String?
    var lastInspectedPlugin: String?
    var lastInspectedKey: String?

    @ObservationIgnored private var loadGeneration: UInt64 = 0

    private func recomputeCachedEntries() {
        guard let snapshot else {
            sortedEnvEntries = []
            sortedActiveSDKs = []
            return
        }
        sortedEnvEntries = snapshot.envVars.keys.sorted().compactMap { key in
            guard let raw = snapshot.envVars[key] else { return nil }
            return (key: key, value: CredentialRedactor.redact(raw))
        }
        sortedActiveSDKs = snapshot.activeSDKs.keys.sorted().compactMap { name in
            snapshot.activeSDKs[name].map { (name: name, version: $0) }
        }
    }

    func reset() {
        loadGeneration &+= 1
        selectedVersion = nil
        includeFullEnvironment = false
        isLoading = false
        isOpeningShell = false
        snapshot = nil
        errorMessage = nil
        statusMessage = nil
        lastInspectedPlugin = nil
        lastInspectedKey = nil
    }

    func resetIfPluginChanged(to plugin: String?) {
        guard let plugin else {
            if lastInspectedPlugin != nil || snapshot != nil || errorMessage != nil || isLoading {
                loadGeneration &+= 1
                lastInspectedPlugin = nil
                selectedVersion = nil
                isLoading = false
                snapshot = nil
                errorMessage = nil
                statusMessage = nil
                lastInspectedKey = nil
            }
            return
        }
        if lastInspectedPlugin != plugin {
            loadGeneration &+= 1
            lastInspectedPlugin = plugin
            selectedVersion = nil
            isLoading = false
            snapshot = nil
            errorMessage = nil
            statusMessage = nil
            lastInspectedKey = nil
        }
    }

    func load(
        plugin: String,
        version: String?,
        workingDirectory: URL?,
        appState: AppShellState,
        force: Bool = false
    ) async {
        resetIfPluginChanged(to: plugin)
        let effectiveVersion = version?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedVersion = (effectiveVersion?.isEmpty == false) ? effectiveVersion : nil
        let cacheKey = [
            plugin,
            normalizedVersion ?? "active",
            workingDirectory?.path ?? "home",
            String(includeFullEnvironment),
        ].joined(separator: "|")
        if !force, lastInspectedKey == cacheKey, snapshot != nil {
            return
        }

        loadGeneration &+= 1
        let expectedGen = loadGeneration
        isLoading = true
        errorMessage = nil
        statusMessage = nil
        defer {
            if loadGeneration == expectedGen {
                isLoading = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            snapshot = VfoxEnvSnapshot(
                isHookEnv: true,
                pathEntries: [appState.paths.vfoxSDKsDirURL().appendingPathComponent("\(plugin)/bin").path],
                envVars: [
                    "\(plugin.uppercased())_HOME": appState.paths.vfoxSDKsDirURL().appendingPathComponent(plugin).path
                ],
                activeSDKs: [plugin: normalizedVersion ?? "fixture"],
                includePaths: [appState.paths.vfoxSDKsDirURL().appendingPathComponent("\(plugin)/include").path],
                libraryPaths: [appState.paths.vfoxSDKsDirURL().appendingPathComponent("\(plugin)/lib").path]
            )
            lastInspectedKey = cacheKey
            return
        }

        let inspector = VfoxEnvInspector(
            paths: appState.paths,
            provenanceVerifier: appState.vfoxService.provenanceVerifier,
            commandRunner: appState.commandRunner,
            processRole: .gui
        )
        do {
            let result = try await inspector.inspect(
                plugin: plugin,
                version: normalizedVersion,
                workingDirectory: workingDirectory,
                full: includeFullEnvironment
            )
            guard loadGeneration == expectedGen else { return }
            snapshot = result
            lastInspectedKey = cacheKey
        } catch {
            guard loadGeneration == expectedGen else { return }
            snapshot = nil
            errorMessage = error.localizedDescription(locale: .current)
        }
    }

    func openVerifiedShell(
        plugin: String,
        version: String?,
        projectDirectory: URL?,
        appState: AppShellState
    ) async {
        guard !isOpeningShell else { return }
        isOpeningShell = true
        errorMessage = nil
        statusMessage = nil
        defer { isOpeningShell = false }

        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.env.shell.opened_fixture",
                defaultValue: "Verified shell tab preview ready.",
                table: "VfoxWorkbench"
            )
            appState.expandAndFocusTerminalDrawer()
            return
        }

        let target: VfoxTerminalSessionTarget
        let label: String
        if let version, !version.isEmpty {
            target = .explicitSDK(plugin: plugin, version: version, projectDirectory: projectDirectory)
            label = "Shell · \(plugin)@\(version)"
        } else if let projectDirectory {
            target = .projectDirectory(projectDirectory)
            label = "Shell · \(projectDirectory.lastPathComponent)"
        } else {
            errorMessage = String(
                localized: "vfox.env.shell.select_version",
                defaultValue: "Select an installed version or project folder before opening a verified shell tab.",
                table: "VfoxWorkbench"
            )
            return
        }

        do {
            _ = try await appState.terminalSessionManager.openVerifiedShellTab(target: target, title: label)
            appState.expandAndFocusTerminalDrawer()
            statusMessage = String(
                localized: "vfox.env.shell.opened",
                defaultValue: "Opened verified shell tab.",
                table: "VfoxWorkbench"
            )
        } catch {
            errorMessage = error.localizedDescription(locale: .current)
        }
    }

    func copyText(_ text: String) {
        RackPasteboard.copy(text)
    }
}
