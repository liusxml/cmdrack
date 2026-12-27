import AppKit
import Foundation
import Observation
import RackCore

extension VfoxStore {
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

    func activate(with appState: AppShellState) async {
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

    func start(with appState: AppShellState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

    func resetForCleanup(rebindTo appState: AppShellState) {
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
        disconnectedSDKVolumePath = nil
        customPluginAlias = ""
        customPluginSourceURLText = ""
        envInspectorStore.reset()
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

    internal func loadAll() async {
        guard let appState else { return }
        isLoading = true
        recoverableErrorMessage = nil
        refreshDisconnectedSDKVolumePath(using: appState)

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

    internal func reconcileLocalMatrixOnActivation() async {
        guard let appState else { return }
        refreshDisconnectedSDKVolumePath(using: appState)
        guard !appState.isUITestMode, !appState.isPreviewMode else { return }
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

    internal func rebuildPluginRows() {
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

    internal func ensureValidSelection() {
        if let selected = selectedPluginName, pluginRows.contains(where: { $0.name == selected }) {
            loadVersionsIfInstalled(forceRefresh: false)
        } else {
            selectedPluginName = pluginRows.first?.name
        }
    }

    internal func refreshDisconnectedSDKVolumePath(using appState: AppShellState) {
        if let configuredSDK = VfoxDiskInventoryScanner(paths: appState.paths).readConfiguredSDKPath() {
            let expanded = AppPaths.expandTilde(configuredSDK, homeDirectoryURL: appState.paths.homeDirectoryURL).path
            disconnectedSDKVolumePath = UnsafeDarwinBridge.isExternalStoragePathOnline(expanded) ? nil : expanded
        } else {
            disconnectedSDKVolumePath = nil
        }
    }

    internal func handleSelectedPluginChanged() {
        versionsTask?.cancel()
        availableVersionsResult = nil
        selectedRemoteVersion = nil
        versionSearchQuery = ""
        rateLimitNotice = nil
        versionsErrorMessage = nil
        lastVerificationMessage = nil
        envInspectorStore.resetIfPluginChanged(to: selectedPluginName)

        // Strict two-stage Lua guard: NEVER query remote versions for an uninstalled plugin!
        loadVersionsIfInstalled(forceRefresh: false)
    }

}
