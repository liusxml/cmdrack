import AppKit
import Foundation
import Observation
import RackCore

enum VfoxPluginFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case installed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            String(localized: "vfox.filter.all", defaultValue: "All", table: "CoreViews")
        case .installed:
            String(localized: "vfox.filter.installed", defaultValue: "Installed", table: "CoreViews")
        }
    }

    var accessibilityID: String {
        "cmdrack.vfox.filter.\(rawValue)"
    }
}

enum VfoxWorkspaceTab: String, CaseIterable, Identifiable, Sendable {
    case installedAndProject
    case availableVersions
    case envInspector

    var id: String { rawValue }

    var title: String {
        switch self {
        case .installedAndProject:
            String(
                localized: "vfox.tab.installed_aliases",
                defaultValue: "Installed & Aliases",
                table: "VfoxWorkbench"
            )
        case .availableVersions:
            String(
                localized: "vfox.tab.available",
                defaultValue: "Available",
                table: "VfoxWorkbench"
            )
        case .envInspector:
            String(
                localized: "vfox.tab.env_inspector",
                defaultValue: "Env Inspector",
                table: "VfoxWorkbench"
            )
        }
    }
}

struct VfoxPluginRowItem: Identifiable, Sendable, Equatable {
    var id: String { name }
    let name: String
    let description: String
    let sanitizedDescription: String
    let sanitizedFullDescription: String
    let homepage: String
    let sanitizedHomepage: String
    let registryURL: String
    let isInstalled: Bool
    let localEntry: VfoxLocalSDKEntry?
}

struct VfoxRateLimitNotice: Sendable, Equatable {
    let source: String
    let retryAfterSeconds: Int?
    let hasCachedFallback: Bool
}

struct VfoxPendingVersionUninstall: Identifiable, Sendable, Equatable {
    var id: String { "\(plugin)@\(version)" }
    let plugin: String
    let version: String
}

struct VfoxPendingPluginRemoval: Identifiable, Sendable, Equatable {
    var id: String { plugin }
    let plugin: String
    let installedVersionCount: Int
}

/// Per-module `@Observable @MainActor` store for `SDKs · vfox`.
///
/// Manages cached registry plugins, strict two-stage plugin addition (never executing Lua
/// before a plugin is installed), `12 h` cached Single-Flight remote version queries with
/// `RackError.rateLimited` guidance, local SDK version matrices, global/project `.vfox.toml`
/// switching, sequential first-version installs, and `0o700` Terminal verification scripts.
@Observable
@MainActor
final class VfoxStore {
    // MARK: - Search & Registry State

    var pluginSearchQuery = "" {
        didSet {
            guard pluginSearchQuery != oldValue else { return }
            rebuildPluginRows()
        }
    }

    var pluginFilter: VfoxPluginFilter = .all {
        didSet {
            guard pluginFilter != oldValue else { return }
            rebuildPluginRows()
            if hasLoadedCatalog {
                ensureValidSelection()
            }
        }
    }

    var activeWorkspaceTab: VfoxWorkspaceTab = .installedAndProject

    var versionSearchQuery = "" {
        didSet {
            guard versionSearchQuery != oldValue else { return }
            recomputeFilteredRemoteVersions()
        }
    }

    var pluginRows: [VfoxPluginRowItem] = [] {
        didSet {
            recomputeSelectedPluginState()
        }
    }
    var installedPluginCount = 0
    var totalPluginCount = 0
    var localMatrix: [VfoxLocalSDKEntry] = [] {
        didSet {
            recomputeSelectedPluginState()
        }
    }
    var registrySyncState: SyncStateRecord?
    var isLoading = false
    var isSyncingRegistry = false
    var recoverableErrorMessage: String?
    var statusMessage: String?

    // MARK: - Selected Plugin & Remote Versions

    var selectedPluginName: String? {
        didSet {
            guard selectedPluginName != oldValue else { return }
            recomputeSelectedPluginState()
            handleSelectedPluginChanged()
        }
    }

    var selectedPluginRow: VfoxPluginRowItem?
    var selectedLocalEntry: VfoxLocalSDKEntry?
    var isSelectedPluginInstalled = false

    var selectedRemoteVersion: String?
    var availableVersionsResult: VfoxAvailableVersionsResult? {
        didSet {
            recomputeFilteredRemoteVersions()
        }
    }
    var filteredRemoteVersions: [VfoxAvailableVersionDTO] = []
    var sanitizedRemoteNotesByVersion: [String: String] = [:]
    var isLoadingVersions = false
    var rateLimitNotice: VfoxRateLimitNotice?
    var versionsErrorMessage: String?

    // MARK: - Mutation, Confirmation & Verification State

    var pendingVersionUninstall: VfoxPendingVersionUninstall?
    var pendingPluginRemoval: VfoxPendingPluginRemoval?
    var isAddingPlugin = false
    var isInstallingVersion = false
    var isReinstallingVersion = false
    var isUninstallingVersion = false
    var isSwitchingVersion = false
    var isUpdatingPlugins = false
    var isRemovingPlugin = false
    var isSyncingProjectSDKs = false
    var missingProjectSDKCount = 0
    var selectedProjectManifest = VfoxService.ProjectManifest()
    var showNewTerminalReminder = false

    var canInstallProjectSDKs: Bool {
        guard selectedProjectURL != nil else { return false }
        return missingProjectSDKCount > 0
            || (selectedProjectManifest.hasManifestFile && selectedProjectManifest.tools.isEmpty)
    }
    var lastChangedSummary: String?
    var lastVerificationMessage: String?

    var isMutating: Bool {
        isAddingPlugin
            || isInstallingVersion
            || isReinstallingVersion
            || isUninstallingVersion
            || isSwitchingVersion
            || isUpdatingPlugins
            || isRemovingPlugin
            || isSyncingProjectSDKs
    }

    // MARK: - Project `.vfox.toml` Binding State

    var isProjectImporterPresented = false
    var selectedProjectURL: URL?
    var recentProjects: [RecentProjectRecord] = []

    // MARK: - Non-Proxy vfox Settings Sheet State

    var isVfoxConfigSheetPresented = false
    var configPathMode = "baseline"
    var configLegacyVersionFileEnabled = true
    var configLegacyVersionFileStrategy = "specified"
    var configSDKPath = ""
    var isLoadingVfoxConfig = false
    var hasLoadedVfoxConfig = false
    var vfoxConfigLoadError: String?
    var isSavingVfoxConfig = false
    var vfoxConfigStatusMessage: String?

    // MARK: - Custom Source Plugin Sheet State (Advanced Mode)

    var isCustomPluginSheetPresented = false
    var customPluginAlias = ""
    var customPluginSourceURLText = ""
    var disconnectedSDKVolumePath: String?

    let envInspectorStore = VfoxEnvInspectorStore()

    // MARK: - Internal Wiring

    @ObservationIgnored internal weak var appState: AppShellState?
    @ObservationIgnored internal var eventTask: Task<Void, Never>?
    @ObservationIgnored internal var versionsTask: Task<Void, Never>?
    @ObservationIgnored internal var catalogPlugins: [VfoxPluginRecord] = []
    @ObservationIgnored internal var hasStarted = false
    @ObservationIgnored internal var needsRefresh = false
    @ObservationIgnored internal var hasLoadedCatalog = false
    @ObservationIgnored internal var pendingPluginSelection: String?
    @ObservationIgnored internal var projectContextGeneration: UInt64 = 0
    @ObservationIgnored internal var configLoadGeneration: UInt64 = 0
    @ObservationIgnored internal var fixtureInstalledPlugins: Set<String> = ["nodejs"]

    // MARK: - Derived Property Caching

    internal func recomputeSelectedPluginState() {
        recomputeMissingProjectSDKCount()
        guard let selectedPluginName else {
            selectedPluginRow = nil
            selectedLocalEntry = nil
            isSelectedPluginInstalled = false
            return
        }
        let row = pluginRows.first { $0.name == selectedPluginName }
        selectedPluginRow = row
        selectedLocalEntry =
            row?.localEntry
            ?? localMatrix.first { $0.plugin.caseInsensitiveCompare(selectedPluginName) == .orderedSame }
        isSelectedPluginInstalled = row?.isInstalled ?? false
    }

    internal func recomputeMissingProjectSDKCount() {
        guard selectedProjectURL != nil else {
            missingProjectSDKCount = 0
            return
        }

        var requiredByPlugin: [String: String] = [:]
        for (tool, version) in selectedProjectManifest.tools {
            let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            requiredByPlugin[tool.lowercased()] = trimmed
        }
        for entry in localMatrix {
            guard let required = entry.requiredVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
                !required.isEmpty
            else {
                continue
            }
            requiredByPlugin[entry.plugin.lowercased()] = required
        }

        let installedByPlugin: [String: [String]] = Dictionary(
            localMatrix.map { ($0.plugin.lowercased(), $0.installedVersions) },
            uniquingKeysWith: { lhs, rhs in Array(Set(lhs).union(rhs)) }
        )

        missingProjectSDKCount =
            requiredByPlugin.filter { pluginKey, required in
                let installed = installedByPlugin[pluginKey] ?? []
                return !installed.contains { candidate in
                    candidate == required || candidate == "v\(required)" || "v\(candidate)" == required
                }
            }.count
    }

    internal func recomputeFilteredRemoteVersions() {
        let versions = availableVersionsResult?.versions ?? []
        let trimmed = versionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [VfoxAvailableVersionDTO]
        if trimmed.isEmpty {
            filtered = Array(versions.prefix(120))
        } else {
            let lowered = trimmed.lowercased()
            filtered = Array(
                versions.filter { item in
                    item.version.lowercased().contains(lowered)
                        || (item.note?.lowercased().contains(lowered) ?? false)
                }.prefix(120)
            )
        }
        filteredRemoteVersions = filtered
        var notes: [String: String] = [:]
        notes.reserveCapacity(filtered.count)
        for item in filtered {
            if let note = item.note, !note.isEmpty {
                notes[item.version] = CredentialRedactor.sanitizeUntrustedText(note, maxLength: 60)
            }
        }
        sanitizedRemoteNotesByVersion = notes
    }

    func dismissStatusMessage() {
        statusMessage = nil
    }

    func dismissVerificationMessage() {
        lastVerificationMessage = nil
    }

    func dismissNewTerminalReminder() {
        showNewTerminalReminder = false
    }

    func copyText(_ text: String) {
        RackPasteboard.copy(text)
    }

}
