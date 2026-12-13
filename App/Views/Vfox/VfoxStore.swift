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

    var id: String { rawValue }

    var title: String {
        switch self {
        case .installedAndProject:
            String(
                localized: "vfox.tab.installed_project",
                defaultValue: "Installed & Project",
                table: "CoreViews"
            )
        case .availableVersions:
            String(
                localized: "vfox.tab.available",
                defaultValue: "Available Versions",
                table: "CoreViews"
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

    private(set) var pluginRows: [VfoxPluginRowItem] = [] {
        didSet {
            recomputeSelectedPluginState()
        }
    }
    private(set) var installedPluginCount = 0
    private(set) var totalPluginCount = 0
    private(set) var localMatrix: [VfoxLocalSDKEntry] = [] {
        didSet {
            recomputeSelectedPluginState()
        }
    }
    private(set) var registrySyncState: SyncStateRecord?
    private(set) var isLoading = false
    private(set) var isSyncingRegistry = false
    private(set) var recoverableErrorMessage: String?
    private(set) var statusMessage: String?

    // MARK: - Selected Plugin & Remote Versions

    var selectedPluginName: String? {
        didSet {
            guard selectedPluginName != oldValue else { return }
            recomputeSelectedPluginState()
            handleSelectedPluginChanged()
        }
    }

    private(set) var selectedPluginRow: VfoxPluginRowItem?
    private(set) var selectedLocalEntry: VfoxLocalSDKEntry?
    private(set) var isSelectedPluginInstalled = false

    var selectedRemoteVersion: String?
    private(set) var availableVersionsResult: VfoxAvailableVersionsResult? {
        didSet {
            recomputeFilteredRemoteVersions()
        }
    }
    private(set) var filteredRemoteVersions: [VfoxAvailableVersionDTO] = []
    private(set) var sanitizedRemoteNotesByVersion: [String: String] = [:]
    private(set) var isLoadingVersions = false
    private(set) var rateLimitNotice: VfoxRateLimitNotice?
    private(set) var versionsErrorMessage: String?

    // MARK: - Mutation, Confirmation & Verification State

    var pendingVersionUninstall: VfoxPendingVersionUninstall?
    var pendingPluginRemoval: VfoxPendingPluginRemoval?
    private(set) var isAddingPlugin = false
    private(set) var isInstallingVersion = false
    private(set) var isReinstallingVersion = false
    private(set) var isUninstallingVersion = false
    private(set) var isSwitchingVersion = false
    private(set) var isUpdatingPlugins = false
    private(set) var isRemovingPlugin = false
    private(set) var isSyncingProjectSDKs = false
    private(set) var missingProjectSDKCount = 0
    private(set) var selectedProjectManifest = VfoxService.ProjectManifest()
    private(set) var showNewTerminalReminder = false

    var canInstallProjectSDKs: Bool {
        guard selectedProjectURL != nil else { return false }
        return missingProjectSDKCount > 0
            || (selectedProjectManifest.hasManifestFile && selectedProjectManifest.tools.isEmpty)
    }
    private(set) var lastChangedSummary: String?
    private(set) var lastVerificationMessage: String?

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
    private(set) var selectedProjectURL: URL?
    private(set) var recentProjects: [RecentProjectRecord] = []

    // MARK: - Non-Proxy vfox Settings Sheet State

    var isVfoxConfigSheetPresented = false
    var configPathMode = "baseline"
    var configLegacyVersionFileEnabled = true
    var configLegacyVersionFileStrategy = "specified"
    var configSDKPath = ""
    private(set) var isLoadingVfoxConfig = false
    private(set) var hasLoadedVfoxConfig = false
    private(set) var vfoxConfigLoadError: String?
    private(set) var isSavingVfoxConfig = false
    private(set) var vfoxConfigStatusMessage: String?

    // MARK: - Custom Source Plugin Sheet State (Advanced Mode)

    var isCustomPluginSheetPresented = false
    var customPluginAlias = ""
    var customPluginSourceURLText = ""

    // MARK: - Internal Wiring

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var versionsTask: Task<Void, Never>?
    @ObservationIgnored private var catalogPlugins: [VfoxPluginRecord] = []
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var needsRefresh = false
    @ObservationIgnored private var hasLoadedCatalog = false
    @ObservationIgnored private var pendingPluginSelection: String?
    @ObservationIgnored private var projectContextGeneration: UInt64 = 0
    @ObservationIgnored private var configLoadGeneration: UInt64 = 0
    @ObservationIgnored private var fixtureInstalledPlugins: Set<String> = ["nodejs"]

    // MARK: - Derived Property Caching

    private func recomputeSelectedPluginState() {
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

    private func recomputeMissingProjectSDKCount() {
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

    private func recomputeFilteredRemoteVersions() {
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

    // MARK: - Lifecycle & Cross-Module Navigation

    func applyNavigationSelection(_ pluginName: String?) {
        guard let trimmed = pluginName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return
        }
        pendingPluginSelection = trimmed
        if hasLoadedCatalog {
            consumePendingPluginSelection()
        }
    }

    func activate(with appState: AppState) async {
        let needsBind = self.appState !== appState || eventTask == nil
        self.appState = appState
        if needsBind {
            subscribeToEventBus(appState: appState)
        }
        if !hasStarted {
            needsRefresh = false
            await loadAll()
            if !Task.isCancelled {
                hasStarted = true
            } else {
                needsRefresh = true
            }
        } else if needsRefresh {
            needsRefresh = false
            await loadAll()
            if Task.isCancelled {
                needsRefresh = true
            }
        } else {
            consumePendingPluginSelection()
            await reconcileLocalMatrixOnActivation()
        }
    }

    func start(with appState: AppState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

    func resetForCleanup(rebindTo appState: AppState) {
        stop()
        projectContextGeneration &+= 1
        configLoadGeneration &+= 1
        self.appState = appState
        hasStarted = false
        needsRefresh = true
        hasLoadedCatalog = false
        isLoading = false
        isLoadingVfoxConfig = false
        pendingPluginSelection = nil
        catalogPlugins = []
        pluginSearchQuery = ""
        pluginFilter = .all
        activeWorkspaceTab = .installedAndProject
        versionSearchQuery = ""
        pluginRows = []
        installedPluginCount = 0
        totalPluginCount = 0
        localMatrix = []
        registrySyncState = nil
        selectedPluginName = nil
        selectedRemoteVersion = nil
        availableVersionsResult = nil
        rateLimitNotice = nil
        versionsErrorMessage = nil
        recoverableErrorMessage = nil
        statusMessage = nil
        pendingVersionUninstall = nil
        pendingPluginRemoval = nil
        isReinstallingVersion = false
        isUninstallingVersion = false
        isUpdatingPlugins = false
        isRemovingPlugin = false
        isSyncingProjectSDKs = false
        missingProjectSDKCount = 0
        selectedProjectManifest = VfoxService.ProjectManifest()
        showNewTerminalReminder = false
        lastChangedSummary = nil
        lastVerificationMessage = nil
        isProjectImporterPresented = false
        selectedProjectURL = nil
        recentProjects = []
        isVfoxConfigSheetPresented = false
        hasLoadedVfoxConfig = false
        vfoxConfigLoadError = nil
        vfoxConfigStatusMessage = nil
        isCustomPluginSheetPresented = false
        customPluginAlias = ""
        customPluginSourceURLText = ""
        subscribeToEventBus(appState: appState)
    }

    func stop() {
        projectContextGeneration &+= 1
        configLoadGeneration &+= 1
        eventTask?.cancel()
        eventTask = nil
        versionsTask?.cancel()
        versionsTask = nil
    }

    @discardableResult
    func consumePendingPluginSelection() -> Bool {
        guard hasLoadedCatalog, let pending = pendingPluginSelection else { return false }
        let trimmedPending = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPending.isEmpty else {
            pendingPluginSelection = nil
            return false
        }

        let previousQuery = pluginSearchQuery
        let previousFilter = pluginFilter
        if previousFilter != .all {
            pluginFilter = .all
        }
        if !previousQuery.isEmpty {
            pluginSearchQuery = ""
        }

        if let exact = pluginRows.first(where: {
            $0.name.caseInsensitiveCompare(trimmedPending) == .orderedSame
        }) {
            pendingPluginSelection = nil
            selectedPluginName = exact.name
            return true
        }

        if pluginRows.isEmpty {
            pluginFilter = previousFilter
            pluginSearchQuery = previousQuery
            return false
        }

        pendingPluginSelection = nil
        pluginSearchQuery = trimmedPending
        selectedPluginName = pluginRows.first?.name
        return true
    }

    func refreshAll() async {
        await loadAll()
    }

    // MARK: - Data Loading

    private func loadAll() async {
        guard let appState else { return }
        isLoading = true
        recoverableErrorMessage = nil

        do {
            catalogPlugins = try appState.catalogStore.listVfoxPlugins()
            registrySyncState = try appState.catalogStore.syncState(for: .vfoxRegistry)
            recentProjects = try appState.stateStore.listRecentProjects(limit: 12)
        } catch {
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
        }

        if appState.isUITestMode || appState.isPreviewMode {
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            hasLoadedCatalog = true
            isLoading = false
            if !consumePendingPluginSelection() {
                ensureValidSelection()
            }
            return
        }

        let generation = projectContextGeneration
        let projectURL = selectedProjectURL
        let workingDirectory = projectURL?.path
        selectedProjectManifest = projectURL.map(VfoxService.readProjectManifest(in:)) ?? VfoxService.ProjectManifest()
        do {
            let updated = try await appState.vfoxService.localSDKMatrix(
                workingDirectory: workingDirectory
            )
            if Task.isCancelled {
                needsRefresh = true
            } else if generation == projectContextGeneration {
                localMatrix = updated
            }
        } catch {
            if Task.isCancelled {
                needsRefresh = true
            } else if generation == projectContextGeneration {
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            }
        }

        if Task.isCancelled {
            needsRefresh = true
        }

        guard generation == projectContextGeneration else {
            isLoading = false
            return
        }

        rebuildPluginRows()
        hasLoadedCatalog = true
        isLoading = false
        if !consumePendingPluginSelection() {
            ensureValidSelection()
        }
    }

    private func reconcileLocalMatrixOnActivation() async {
        guard let appState, !appState.isUITestMode, !appState.isPreviewMode else { return }
        let generation = projectContextGeneration
        let projectURL = selectedProjectURL
        let workingDirectory = projectURL?.path
        selectedProjectManifest = projectURL.map(VfoxService.readProjectManifest(in:)) ?? VfoxService.ProjectManifest()
        do {
            let updated = try await appState.vfoxService.localSDKMatrix(
                workingDirectory: workingDirectory
            )
            if Task.isCancelled {
                needsRefresh = true
                return
            }
            guard generation == projectContextGeneration else { return }
            if updated != localMatrix {
                localMatrix = updated
                rebuildPluginRows()
                if !consumePendingPluginSelection() {
                    ensureValidSelection()
                }
            }
        } catch {
            if Task.isCancelled {
                needsRefresh = true
            }
        }
    }

    private func rebuildPluginRows() {
        let trimmed = pluginSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let primaryPluginsRoot = appState?.paths.vfoxPluginsDirURL.standardizedFileURL.path

        var matrixByName: [String: VfoxLocalSDKEntry] = [:]
        for entry in localMatrix {
            let key = entry.plugin.lowercased()
            if let existing = matrixByName[key] {
                if prefersLocalEntry(entry, over: existing, primaryPluginsRoot: primaryPluginsRoot) {
                    matrixByName[key] = entry
                }
            } else {
                matrixByName[key] = entry
            }
        }

        var catalogByName: [String: VfoxPluginRecord] = [:]
        for record in catalogPlugins {
            let key = record.name.lowercased()
            if let existing = catalogByName[key] {
                if existing.description.isEmpty && !record.description.isEmpty {
                    catalogByName[key] = record
                }
            } else {
                catalogByName[key] = record
            }
        }

        var allNames = Set(catalogByName.keys)
        allNames.formUnion(matrixByName.keys)

        var rows: [VfoxPluginRowItem] = []
        rows.reserveCapacity(allNames.count)
        var installedTotal = 0

        for key in allNames {
            let catalog = catalogByName[key]
            let local = matrixByName[key]
            let canonicalName = catalog?.name ?? local?.plugin ?? key
            let description = catalog?.description ?? ""

            let isInstalled: Bool
            if let appState, appState.isUITestMode || appState.isPreviewMode {
                isInstalled = fixtureInstalledPlugins.contains(canonicalName.lowercased()) || local != nil
            } else {
                isInstalled =
                    local?.pluginDirectoryPath != nil
                    || (appState?.vfoxService.installedPluginDirectory(for: canonicalName) != nil)
            }

            if isInstalled {
                installedTotal += 1
            }

            if pluginFilter == .installed && !isInstalled {
                continue
            }

            if !trimmed.isEmpty {
                let matchesName = canonicalName.lowercased().contains(trimmed)
                let matchesDesc = description.lowercased().contains(trimmed)
                if !matchesName && !matchesDesc {
                    continue
                }
            }

            let sanitizedDesc =
                description.isEmpty
                ? ""
                : CredentialRedactor.sanitizeUntrustedText(description, maxLength: 90)
            let sanitizedFullDesc =
                description.isEmpty
                ? ""
                : CredentialRedactor.sanitizeUntrustedText(description, maxLength: 240)
            let homepage = catalog?.homepage ?? ""
            let sanitizedHome =
                homepage.isEmpty
                ? ""
                : CredentialRedactor.sanitizeUntrustedText(homepage, maxLength: 160)
            rows.append(
                VfoxPluginRowItem(
                    name: canonicalName,
                    description: description,
                    sanitizedDescription: sanitizedDesc,
                    sanitizedFullDescription: sanitizedFullDesc,
                    homepage: homepage,
                    sanitizedHomepage: sanitizedHome,
                    registryURL: catalog?.registryURL ?? VfoxService.defaultRegistryAddress,
                    isInstalled: isInstalled,
                    localEntry: local
                )
            )
        }

        rows.sort { lhs, rhs in
            if lhs.isInstalled != rhs.isInstalled {
                return lhs.isInstalled && !rhs.isInstalled
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        totalPluginCount = allNames.count
        installedPluginCount = installedTotal
        pluginRows = rows
    }

    private func ensureValidSelection() {
        if let selected = selectedPluginName, pluginRows.contains(where: { $0.name == selected }) {
            loadVersionsIfInstalled(forceRefresh: false)
        } else {
            selectedPluginName = pluginRows.first?.name
        }
    }

    private func handleSelectedPluginChanged() {
        versionsTask?.cancel()
        availableVersionsResult = nil
        selectedRemoteVersion = nil
        versionSearchQuery = ""
        rateLimitNotice = nil
        versionsErrorMessage = nil
        lastVerificationMessage = nil

        // Strict two-stage Lua guard: NEVER query remote versions for an uninstalled plugin!
        loadVersionsIfInstalled(forceRefresh: false)
    }

    // MARK: - Registry Sync

    func syncPluginCatalog() async {
        guard let appState, !isSyncingRegistry else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.sync.offline_ready",
                defaultValue: "Local vfox plugin registry fixture ready.",
                table: "CoreViews"
            )
            return
        }

        isSyncingRegistry = true
        statusMessage = nil
        recoverableErrorMessage = nil
        defer { isSyncingRegistry = false }

        do {
            let result = try await appState.vfoxService.syncPluginCatalog()
            catalogPlugins = try appState.catalogStore.listVfoxPlugins()
            registrySyncState = try appState.catalogStore.syncState(for: .vfoxRegistry)
            rebuildPluginRows()
            hasLoadedCatalog = true
            if !consumePendingPluginSelection() {
                ensureValidSelection()
            }
            statusMessage = String(
                localized: "vfox.sync.completed",
                defaultValue: "Synced \(result.recordCount) vfox plugins in \(result.durationMS) ms.",
                table: "CoreViews"
            )
        } catch {
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Sync vfox Plugin Registry",
                retryAction: { [weak self] in
                    await self?.syncPluginCatalog()
                }
            )
        }
    }

    // MARK: - Stage 1: Explicit Plugin Addition (Two-Stage Lua Guard)

    func addSelectedPlugin() async {
        guard let pluginName = selectedPluginName else { return }
        await addPlugin(name: pluginName, sourceURL: nil, alias: nil)
    }

    func addPlugin(name: String, sourceURL: URL?, alias: String?) async {
        guard let appState, !isAddingPlugin else { return }
        let targetName =
            (alias?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else { return }

        isAddingPlugin = true
        statusMessage = nil
        defer { isAddingPlugin = false }

        if appState.isUITestMode || appState.isPreviewMode {
            fixtureInstalledPlugins.insert(targetName.lowercased())
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            selectedPluginName = targetName
            loadVersionsIfInstalled(forceRefresh: false)
            statusMessage = String(
                localized: "vfox.plugin.added",
                defaultValue: "Added vfox plugin '\(targetName)'. You can now fetch and install versions.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.addPlugin(name: name, sourceURL: sourceURL, alias: alias)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            selectedPluginName = targetName
            loadVersionsIfInstalled(forceRefresh: false)
            statusMessage = String(
                localized: "vfox.plugin.added",
                defaultValue: "Added vfox plugin '\(targetName)'. You can now fetch and install versions.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(
                error,
                context: "Add vfox Plugin (\(targetName))",
                retryAction: { [weak self] in
                    await self?.addPlugin(name: name, sourceURL: sourceURL, alias: alias)
                }
            )
        }
    }

    // MARK: - Stage 2: 12 h Cached Single-Flight Remote Version Loading

    func loadVersionsIfInstalled(forceRefresh: Bool) {
        versionsTask?.cancel()
        guard let appState, let pluginName = selectedPluginName else { return }

        // Strict Stage-1 guard: NEVER run Available Lua hook before plugin is installed.
        guard isSelectedPluginInstalled else {
            availableVersionsResult = nil
            isLoadingVersions = false
            return
        }

        if appState.isUITestMode || appState.isPreviewMode {
            isLoadingVersions = false
            rateLimitNotice = nil
            versionsErrorMessage = nil
            let sampleResult = buildOfflineAvailableVersions(for: pluginName, fromCache: !forceRefresh)
            availableVersionsResult = sampleResult
            if selectedRemoteVersion == nil {
                selectedRemoteVersion = sampleResult.versions.first?.version
            }
            return
        }

        isLoadingVersions = true
        versionsErrorMessage = nil
        if forceRefresh {
            rateLimitNotice = nil
        }

        let targetPlugin = pluginName
        versionsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do throws(RackError) {
                let result = try await appState.vfoxService.availableVersions(
                    for: targetPlugin,
                    forceRefresh: forceRefresh,
                    isBackgroundAutoRefresh: !forceRefresh
                )
                guard !Task.isCancelled, self.selectedPluginName == targetPlugin else { return }

                self.availableVersionsResult = result
                self.isLoadingVersions = false

                if case let .rateLimited(source, retryAfter) = result.fallbackError {
                    self.rateLimitNotice = VfoxRateLimitNotice(
                        source: source,
                        retryAfterSeconds: retryAfter,
                        hasCachedFallback: !result.versions.isEmpty
                    )
                } else {
                    self.rateLimitNotice = nil
                }

                if self.selectedRemoteVersion == nil
                    || !result.versions.contains(where: { $0.version == self.selectedRemoteVersion })
                {
                    self.selectedRemoteVersion = result.versions.first?.version
                }
            } catch let rackError {
                guard !Task.isCancelled, self.selectedPluginName == targetPlugin else { return }
                self.isLoadingVersions = false
                if case let .rateLimited(source, retryAfter) = rackError {
                    self.rateLimitNotice = VfoxRateLimitNotice(
                        source: source,
                        retryAfterSeconds: retryAfter,
                        hasCachedFallback: !(self.availableVersionsResult?.versions.isEmpty ?? true)
                    )
                } else {
                    self.versionsErrorMessage = CredentialRedactor.redact(rackError.localizedDescription())
                }
            }
        }
    }

    // MARK: - Sequential First-Version Install (add -> install -> use -g)

    func installSelectedRemoteVersion() async {
        guard let pluginName = selectedPluginName,
            let version = selectedRemoteVersion,
            !version.isEmpty
        else {
            return
        }
        await installVersion(plugin: pluginName, version: version)
    }

    func installVersion(plugin: String, version: String) async {
        guard let appState, !isInstallingVersion else { return }

        isInstallingVersion = true
        statusMessage = nil
        defer { isInstallingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        if appState.isUITestMode || appState.isPreviewMode {
            fixtureInstalledPlugins.insert(plugin.lowercased())
            localMatrix = buildOfflineFixtureMatrix(additionalInstalled: (plugin: plugin, version: version))
            rebuildPluginRows()
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.install.completed_global",
                defaultValue: "Installed \(sdkSpec) and set as global default.",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()

        do {
            let result = try await appState.vfoxService.installVersion(
                plugin: plugin,
                version: version,
                setGlobalIfFirst: true,
                interactiveRunner: appState.terminalRunner
            )
            if result.wasCancelled {
                statusMessage = String(
                    localized: "vfox.install.cancelled",
                    defaultValue: "Installation of \(sdkSpec) was cancelled.",
                    table: "CoreViews"
                )
                return
            }

            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            if result.didSetGlobalDefault {
                lastChangedSummary = String(
                    localized: "vfox.install.completed_global",
                    defaultValue: "Installed \(sdkSpec) and set as global default.",
                    table: "CoreViews"
                )
            } else {
                lastChangedSummary = String(
                    localized: "vfox.install.completed",
                    defaultValue: "Installed \(sdkSpec).",
                    table: "CoreViews"
                )
            }
        } catch {
            appState.errorCenter.present(
                error,
                context: "Install vfox SDK (\(plugin)@\(version))"
            )
        }
    }

    // MARK: - Global (`use -g`) & Project `.vfox.toml` (`use -p`) Switching

    func setGlobalVersion(plugin: String, version: String) async {
        guard let appState, !isSwitchingVersion else { return }
        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.global_done",
                defaultValue: "Switched global default for \(plugin) to \(version).",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.useGlobalVersion(plugin: plugin, version: version)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.global_done",
                defaultValue: "Switched global default for \(plugin) to \(version).",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox use -g \(plugin)@\(version)")
        }
    }

    func requestProjectDirectoryPicker() {
        isProjectImporterPresented = true
    }

    func handleProjectDirectoryImport(_ result: Result<URL, any Error>) async {
        switch result {
        case let .success(chosenURL):
            let accessed = chosenURL.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    chosenURL.stopAccessingSecurityScopedResource()
                }
            }
            guard isExistingDirectory(chosenURL) else {
                recoverableErrorMessage = String(
                    localized: "vfox.project.invalid_dir",
                    defaultValue: "Selected path is not a valid directory.",
                    table: "CoreViews"
                )
                return
            }
            await selectProjectDirectory(chosenURL)
        case let .failure(error):
            if let cocoaError = error as? CocoaError, cocoaError.code == .userCancelled {
                return
            }
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func selectProjectDirectory(_ url: URL) async {
        guard let appState else { return }
        guard isExistingDirectory(url) || appState.isUITestMode || appState.isPreviewMode else {
            recoverableErrorMessage = String(
                localized: "vfox.project.missing_dir",
                defaultValue: "Project directory no longer exists on disk.",
                table: "CoreViews"
            )
            return
        }

        let normalizedURL = url.standardizedFileURL
        selectedProjectURL = normalizedURL
        selectedProjectManifest = VfoxService.readProjectManifest(in: normalizedURL)
        projectContextGeneration &+= 1
        let generation = projectContextGeneration

        try? appState.stateStore.recordRecentProject(path: normalizedURL.path)
        recentProjects = (try? appState.stateStore.listRecentProjects(limit: 12)) ?? recentProjects

        if appState.isUITestMode || appState.isPreviewMode {
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            return
        }

        do {
            try await refreshLocalMatrix(
                workingDirectory: normalizedURL.path,
                expectedGeneration: generation,
                using: appState
            )
        } catch {
            if generation == projectContextGeneration {
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            }
        }
    }

    func clearSelectedProject() async {
        selectedProjectURL = nil
        selectedProjectManifest = VfoxService.ProjectManifest()
        projectContextGeneration &+= 1
        let generation = projectContextGeneration

        guard let appState else { return }
        if appState.isUITestMode || appState.isPreviewMode {
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            return
        }

        do {
            try await refreshLocalMatrix(
                workingDirectory: nil,
                expectedGeneration: generation,
                using: appState
            )
        } catch {
            if generation == projectContextGeneration {
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            }
        }
    }

    func removeRecentProject(_ path: String) async {
        guard let appState else { return }
        try? appState.stateStore.removeRecentProject(path: path)
        recentProjects = (try? appState.stateStore.listRecentProjects(limit: 12)) ?? []
        let normalizedPath = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        if selectedProjectURL?.standardizedFileURL.path == normalizedPath {
            await clearSelectedProject()
        }
    }

    func bindProjectVersion(plugin: String, version: String) async {
        guard let appState, let projectURL = selectedProjectURL, !isSwitchingVersion else { return }
        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        let projectName = projectURL.lastPathComponent
        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.project_done",
                defaultValue: "Bound \(sdkSpec) in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.useProjectVersion(
                plugin: plugin,
                version: version,
                projectDirectory: projectURL
            )
            recentProjects = (try? appState.stateStore.listRecentProjects(limit: 12)) ?? recentProjects
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.use.project_done",
                defaultValue: "Bound \(sdkSpec) in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox use -p \(plugin)@\(version)")
        }
    }

    // MARK: - Phase 6 Lifecycle Symmetry (Uninstall, Unset, Reinstall, Update/Remove Plugin, Install Project SDKs)

    func requestUninstallVersion(plugin: String, version: String) {
        pendingVersionUninstall = VfoxPendingVersionUninstall(plugin: plugin, version: version)
    }

    func uninstallVersion(plugin: String, version: String) async {
        pendingVersionUninstall = nil
        guard let appState, !isUninstallingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Uninstall vfox SDK (\(plugin)@\(version))"
            )
            return
        }

        isUninstallingVersion = true
        statusMessage = nil
        defer { isUninstallingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        if appState.isUITestMode || appState.isPreviewMode {
            localMatrix = localMatrix.map { entry in
                guard entry.plugin.caseInsensitiveCompare(plugin) == .orderedSame else { return entry }
                let remaining = entry.installedVersions.filter { $0 != version }
                return VfoxLocalSDKEntry(
                    plugin: entry.plugin,
                    pluginDirectoryPath: entry.pluginDirectoryPath,
                    installedVersions: remaining,
                    activeVersion: entry.activeVersion == version ? remaining.first : entry.activeVersion,
                    requiredVersion: entry.requiredVersion,
                    activeScope: entry.activeScope,
                    isCustomSource: entry.isCustomSource
                )
            }
            rebuildPluginRows()
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.uninstall.completed",
                defaultValue: "Uninstalled \(sdkSpec).",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.uninstallVersion(plugin: plugin, version: version)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.uninstall.completed",
                defaultValue: "Uninstalled \(sdkSpec).",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Uninstall vfox SDK (\(sdkSpec))")
        }
    }

    func reinstallVersion(plugin: String, version: String) async {
        guard let appState, !isReinstallingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Reinstall vfox SDK (\(plugin)@\(version))"
            )
            return
        }

        isReinstallingVersion = true
        statusMessage = nil
        defer { isReinstallingVersion = false }

        let sdkSpec = "\(plugin)@\(version)"
        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.reinstall.completed",
                defaultValue: "Reinstalled \(sdkSpec).",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()

        do {
            let result = try await appState.vfoxService.reinstallVersion(
                plugin: plugin,
                version: version,
                interactiveRunner: appState.terminalRunner
            )
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try? await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            if result.wasCancelled {
                statusMessage = String(
                    localized: "vfox.reinstall.cancelled",
                    defaultValue: "Reinstallation of \(sdkSpec) was cancelled.",
                    table: "CoreViews"
                )
                return
            }

            statusMessage = String(
                localized: "vfox.reinstall.completed",
                defaultValue: "Reinstalled \(sdkSpec).",
                table: "CoreViews"
            )
        } catch {
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try? await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            appState.errorCenter.present(error, context: "Reinstall vfox SDK (\(sdkSpec))")
        }
    }

    func unuseGlobalVersion(plugin: String) async {
        guard let appState, !isSwitchingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Unset Global vfox Version (\(plugin))"
            )
            return
        }

        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.global_done",
                defaultValue: "Unset global default for \(plugin).",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.unuseGlobalVersion(plugin: plugin)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.global_done",
                defaultValue: "Unset global default for \(plugin).",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox unuse -g \(plugin)")
        }
    }

    func unuseProjectVersion(plugin: String) async {
        guard let appState, let projectURL = selectedProjectURL, !isSwitchingVersion else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Unset Project vfox Version (\(plugin))"
            )
            return
        }

        isSwitchingVersion = true
        defer { isSwitchingVersion = false }

        let projectName = projectURL.lastPathComponent
        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.project_done",
                defaultValue: "Removed \(plugin) binding from \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.unuseProjectVersion(plugin: plugin, projectDirectory: projectURL)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.unuse.project_done",
                defaultValue: "Removed \(plugin) binding from \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "vfox unuse -p \(plugin)")
        }
    }

    func updatePlugin(_ plugin: String) async {
        guard let appState, !isUpdatingPlugins else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Update vfox Plugin (\(plugin))"
            )
            return
        }

        isUpdatingPlugins = true
        statusMessage = nil
        defer { isUpdatingPlugins = false }

        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.plugin.updated",
                defaultValue: "Updated vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.updatePlugin(plugin)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            if selectedPluginName?.caseInsensitiveCompare(plugin) == .orderedSame {
                loadVersionsIfInstalled(forceRefresh: true)
            }
            statusMessage = String(
                localized: "vfox.plugin.updated",
                defaultValue: "Updated vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Update vfox Plugin (\(plugin))")
        }
    }

    func updateAllPlugins() async {
        guard let appState, !isUpdatingPlugins else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Update All vfox Plugins"
            )
            return
        }

        isUpdatingPlugins = true
        statusMessage = nil
        defer { isUpdatingPlugins = false }

        if appState.isUITestMode || appState.isPreviewMode {
            statusMessage = String(
                localized: "vfox.plugin.updated_all",
                defaultValue: "Updated all installed vfox plugins.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.updateAllPlugins()
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            statusMessage = String(
                localized: "vfox.plugin.updated_all",
                defaultValue: "Updated all installed vfox plugins.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Update All vfox Plugins")
        }
    }

    func requestRemovePlugin(_ row: VfoxPluginRowItem) {
        pendingPluginRemoval = VfoxPendingPluginRemoval(
            plugin: row.name,
            installedVersionCount: row.localEntry?.installedVersions.count ?? 0
        )
    }

    func removePlugin(_ plugin: String) async {
        pendingPluginRemoval = nil
        guard let appState, !isRemovingPlugin else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Remove vfox Plugin (\(plugin))"
            )
            return
        }

        isRemovingPlugin = true
        statusMessage = nil
        defer { isRemovingPlugin = false }

        if appState.isUITestMode || appState.isPreviewMode {
            fixtureInstalledPlugins.remove(plugin.lowercased())
            localMatrix = buildOfflineFixtureMatrix()
            rebuildPluginRows()
            if selectedPluginName?.caseInsensitiveCompare(plugin) == .orderedSame {
                availableVersionsResult = nil
            }
            statusMessage = String(
                localized: "vfox.plugin.removed",
                defaultValue: "Removed vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.removePlugin(plugin)
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            if selectedPluginName?.caseInsensitiveCompare(plugin) == .orderedSame {
                versionsTask?.cancel()
                availableVersionsResult = nil
            }
            statusMessage = String(
                localized: "vfox.plugin.removed",
                defaultValue: "Removed vfox plugin '\(plugin)'.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Remove vfox Plugin (\(plugin))")
        }
    }

    func installProjectSDKs() async {
        guard let appState, let projectURL = selectedProjectURL, !isSyncingProjectSDKs else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Install Project SDKs"
            )
            return
        }

        isSyncingProjectSDKs = true
        statusMessage = nil
        defer { isSyncingProjectSDKs = false }

        let projectName = projectURL.lastPathComponent
        if appState.isUITestMode || appState.isPreviewMode {
            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.project.install_all_done",
                defaultValue: "Installed SDKs declared in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()

        do {
            let result = try await appState.vfoxService.installProjectSDKs(
                projectDirectory: projectURL,
                interactiveRunner: appState.terminalRunner
            )
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try? await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            if result.wasCancelled {
                statusMessage = String(
                    localized: "vfox.project.install_all_cancelled",
                    defaultValue: "Project SDK installation was cancelled.",
                    table: "CoreViews"
                )
                return
            }

            showNewTerminalReminder = true
            lastChangedSummary = String(
                localized: "vfox.project.install_all_done",
                defaultValue: "Installed SDKs declared in \(projectName)/.vfox.toml.",
                table: "CoreViews"
            )
        } catch {
            let generation = projectContextGeneration
            let workingDirectory = selectedProjectURL?.path
            try? await refreshLocalMatrix(
                workingDirectory: workingDirectory,
                expectedGeneration: generation,
                using: appState
            )
            appState.errorCenter.present(error, context: "Install Project SDKs (\(projectName))")
        }
    }

    // MARK: - Verify Version in New Terminal (`0o700` Script)

    func verifySelectedPluginInNewTerminal() async {
        guard let appState, let pluginName = selectedPluginName else { return }
        let expectedVersion = selectedLocalEntry?.activeVersion ?? selectedLocalEntry?.installedVersions.first
        let command = VfoxService.verificationCommand(for: pluginName)

        do {
            let scriptURL = try appState.vfoxService.generateVerificationScript(
                for: pluginName,
                expectedVersion: expectedVersion,
                projectDirectory: selectedProjectURL
            )

            if appState.isUITestMode || appState.isPreviewMode {
                lastVerificationMessage = String(
                    localized: "vfox.verify.fixture_ready",
                    defaultValue: "Generated 0700 verification script for '\(command)'.",
                    table: "CoreViews"
                )
                return
            }

            let config = NSWorkspace.OpenConfiguration()
            config.activates = true

            if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                _ = try await NSWorkspace.shared.open(
                    [scriptURL],
                    withApplicationAt: terminalURL,
                    configuration: config
                )
            } else {
                NSWorkspace.shared.open(scriptURL)
            }

            lastVerificationMessage = String(
                localized: "vfox.verify.opened",
                defaultValue: "Opened Terminal to run '\(command)'.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error: error, context: "Verify Version in New Terminal")
        }
    }

    // MARK: - Non-Proxy vfox Settings

    func loadVfoxConfig() async {
        guard let appState else { return }
        configLoadGeneration &+= 1
        let generation = configLoadGeneration
        isLoadingVfoxConfig = true
        hasLoadedVfoxConfig = false
        vfoxConfigLoadError = nil
        vfoxConfigStatusMessage = nil

        defer {
            if generation == configLoadGeneration {
                isLoadingVfoxConfig = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            configPathMode = "baseline"
            configLegacyVersionFileEnabled = true
            configLegacyVersionFileStrategy = "specified"
            configSDKPath = ""
            hasLoadedVfoxConfig = true
            return
        }

        do {
            let snapshot = try await appState.vfoxService.readConfig()
            guard generation == configLoadGeneration else { return }
            configPathMode = snapshot.pathMode ?? "baseline"
            configLegacyVersionFileEnabled = snapshot.legacyVersionFileEnabled
            configLegacyVersionFileStrategy = snapshot.legacyVersionFileStrategy ?? "specified"
            configSDKPath = snapshot.sdkPath ?? ""
            hasLoadedVfoxConfig = true
        } catch {
            guard generation == configLoadGeneration else { return }
            hasLoadedVfoxConfig = false
            let message = CredentialRedactor.redact(error.localizedDescription())
            vfoxConfigLoadError = message
            appState.errorCenter.present(
                error,
                context: "Read vfox Configuration",
                retryAction: { [weak self] in
                    await self?.loadVfoxConfig()
                }
            )
        }
    }

    func saveVfoxConfig(includeAdvanced: Bool) async {
        guard let appState, hasLoadedVfoxConfig, !isLoadingVfoxConfig, !isSavingVfoxConfig else { return }
        isSavingVfoxConfig = true
        vfoxConfigStatusMessage = nil
        defer { isSavingVfoxConfig = false }

        if appState.isUITestMode || appState.isPreviewMode {
            vfoxConfigStatusMessage = String(
                localized: "vfox.config.saved",
                defaultValue: "Saved vfox configuration.",
                table: "CoreViews"
            )
            return
        }

        do {
            try await appState.vfoxService.setConfig(
                key: "legacyVersionFile.enable",
                value: configLegacyVersionFileEnabled ? "true" : "false"
            )
            try await appState.vfoxService.setConfig(
                key: "legacyVersionFile.strategy",
                value: configLegacyVersionFileStrategy
            )
            if includeAdvanced {
                try await appState.vfoxService.setConfig(key: "path.mode", value: configPathMode)
                let trimmedPath = configSDKPath.trimmingCharacters(in: .whitespacesAndNewlines)
                try await appState.vfoxService.setConfig(
                    key: "storage.sdkPath",
                    value: trimmedPath.isEmpty ? nil : trimmedPath
                )
            }
            vfoxConfigStatusMessage = String(
                localized: "vfox.config.saved",
                defaultValue: "Saved vfox configuration.",
                table: "CoreViews"
            )
        } catch {
            appState.errorCenter.present(error, context: "Save vfox Configuration")
        }
    }

    // MARK: - Helpers

    private func refreshLocalMatrix(
        workingDirectory: String?,
        expectedGeneration: UInt64,
        using appState: AppState
    ) async throws(RackError) {
        let updated = try await appState.vfoxService.localSDKMatrix(workingDirectory: workingDirectory)
        guard expectedGeneration == projectContextGeneration else { return }
        localMatrix = updated
        rebuildPluginRows()
    }

    private func prefersLocalEntry(
        _ candidate: VfoxLocalSDKEntry,
        over existing: VfoxLocalSDKEntry,
        primaryPluginsRoot: String?
    ) -> Bool {
        let candidateInPrimary = isPath(candidate.pluginDirectoryPath, insideDirectory: primaryPluginsRoot)
        let existingInPrimary = isPath(existing.pluginDirectoryPath, insideDirectory: primaryPluginsRoot)
        if candidateInPrimary != existingInPrimary {
            return candidateInPrimary
        }

        let candidateHasDir = candidate.pluginDirectoryPath != nil
        let existingHasDir = existing.pluginDirectoryPath != nil
        if candidateHasDir != existingHasDir {
            return candidateHasDir
        }

        let candidateHasActive = candidate.activeVersion != nil
        let existingHasActive = existing.activeVersion != nil
        if candidateHasActive != existingHasActive {
            return candidateHasActive
        }

        if candidate.installedVersions.count != existing.installedVersions.count {
            return candidate.installedVersions.count > existing.installedVersions.count
        }

        return candidate.plugin == candidate.plugin.lowercased()
            && existing.plugin != existing.plugin.lowercased()
    }

    private func isPath(_ path: String?, insideDirectory rootPath: String?) -> Bool {
        guard let path, !path.isEmpty, let rootPath, !rootPath.isEmpty else { return false }
        let normalizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let normalizedRoot = URL(fileURLWithPath: rootPath).standardizedFileURL.path
        let prefix = normalizedRoot.hasSuffix("/") ? normalizedRoot : normalizedRoot + "/"
        return normalizedPath.hasPrefix(prefix)
    }

    private func isExistingDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private func subscribeToEventBus(appState: AppState) {
        eventTask?.cancel()
        let bus = appState.eventBus
        eventTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self, let currentAppState = self.appState else { break }
                let isActive = currentAppState.selectedSection == .vfox
                switch event {
                case .vfoxInventoryChanged:
                    if isActive {
                        await self.loadAll()
                    } else {
                        self.needsRefresh = true
                    }
                case let .catalogUpdated(source, _, _) where source == .vfoxRegistry:
                    if isActive {
                        await self.loadAll()
                    } else {
                        self.needsRefresh = true
                    }
                case .preferencesChanged:
                    if isActive, self.isVfoxConfigSheetPresented {
                        await self.loadVfoxConfig()
                    } else if !isActive {
                        self.needsRefresh = true
                    }
                case .brewInventoryChanged, .caskInventoryChanged, .catalogUpdated,
                    .diagnosticsUpdated, .proxyConfigChanged, .shellConfigChanged,
                    .activeTaskChanged, .networkStatusChanged:
                    break
                }
            }
        }
    }

    // MARK: - Offline UI Test & Preview Fixtures

    private func buildOfflineFixtureMatrix(
        additionalInstalled: (plugin: String, version: String)? = nil
    ) -> [VfoxLocalSDKEntry] {
        var entries: [VfoxLocalSDKEntry] = []
        for plugin in fixtureInstalledPlugins.sorted() {
            if plugin == "nodejs" {
                var versions = ["22.14.0", "20.18.1"]
                if let extra = additionalInstalled, extra.plugin.lowercased() == "nodejs",
                    !versions.contains(extra.version)
                {
                    versions.insert(extra.version, at: 0)
                }
                entries.append(
                    VfoxLocalSDKEntry(
                        plugin: "nodejs",
                        pluginDirectoryPath: "~/.vfox/plugin/nodejs",
                        installedVersions: versions,
                        activeVersion: "22.14.0",
                        requiredVersion: selectedProjectURL != nil ? "22.14.0" : nil,
                        activeScope: selectedProjectURL != nil ? "project" : "global"
                    )
                )
            } else {
                let versions: [String] =
                    if let extra = additionalInstalled, extra.plugin.lowercased() == plugin {
                        [extra.version]
                    } else {
                        []
                    }
                entries.append(
                    VfoxLocalSDKEntry(
                        plugin: plugin,
                        pluginDirectoryPath: "~/.vfox/plugin/\(plugin)",
                        installedVersions: versions,
                        activeVersion: versions.first,
                        activeScope: versions.isEmpty ? nil : "global"
                    )
                )
            }
        }
        return entries
    }

    private func buildOfflineAvailableVersions(
        for plugin: String,
        fromCache: Bool
    ) -> VfoxAvailableVersionsResult {
        let versions: [VfoxAvailableVersionDTO]
        switch plugin.lowercased() {
        case "nodejs":
            versions = [
                VfoxAvailableVersionDTO(
                    version: "22.14.0",
                    note: "LTS (Jod)",
                    addition: [VfoxAdditionDTO(name: "npm", version: "10.9.2")]
                ),
                VfoxAvailableVersionDTO(
                    version: "22.13.1",
                    note: "LTS",
                    addition: [VfoxAdditionDTO(name: "npm", version: "10.9.2")]
                ),
                VfoxAvailableVersionDTO(
                    version: "20.18.1",
                    note: "LTS (Iron)",
                    addition: [VfoxAdditionDTO(name: "npm", version: "10.8.2")]
                ),
                VfoxAvailableVersionDTO(version: "18.20.7", note: "Maintenance LTS"),
            ]
        case "python":
            versions = [
                VfoxAvailableVersionDTO(version: "3.13.2", note: "Latest"),
                VfoxAvailableVersionDTO(version: "3.12.9", note: "Stable"),
                VfoxAvailableVersionDTO(version: "3.11.11", note: "Security"),
            ]
        case "golang":
            versions = [
                VfoxAvailableVersionDTO(version: "1.24.0", note: "Latest"),
                VfoxAvailableVersionDTO(version: "1.23.6", note: "Stable"),
            ]
        default:
            versions = [
                VfoxAvailableVersionDTO(version: "1.0.0", note: "Latest")
            ]
        }

        return VfoxAvailableVersionsResult(
            plugin: plugin,
            versions: versions,
            fromCache: fromCache,
            isStale: false,
            fetchedAt: Date()
        )
    }
}
