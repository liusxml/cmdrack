import Foundation
import Observation
import RackCore

extension BrewStore {
    // MARK: - Lifecycle & Cross-Module Navigation

    func bindAppStateIfNeeded(_ appState: AppShellState) {
        if self.appState == nil {
            self.appState = appState
        }
    }

    func applyNavigationIntent(
        filter: BrewFilterCategory?,
        query: String?,
        selectToken: String?
    ) {
        searchGate.cancel()
        isApplyingNavigationIntent = true
        if let filter {
            selectedFilter = filter
        }
        if let query {
            searchQuery = query
        } else if filter != nil && !searchQuery.isEmpty {
            searchQuery = ""
        }
        pendingSelectedToken = selectToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        isApplyingNavigationIntent = false

        if hasStarted {
            executeSearchImmediately()
        }
    }

    func activate(with appState: AppShellState) async {
        let needsBind = self.appState !== appState || eventTask == nil
        self.appState = appState
        isInspectorPresented = appState.isBrewInspectorPresented
        if needsBind {
            subscribeToEventBus(appState: appState)
        }
        if !hasStarted {
            hasStarted = true
            needsRefresh = false
            refreshMetadataCounts()
            executeSearchImmediately()
            loadBrewEnvSettings()
        } else if needsRefresh {
            needsRefresh = false
            refreshMetadataCounts()
            executeSearchImmediately()
            loadBrewEnvSettings()
            if let current = selectedResult {
                loadDetail(for: current)
            }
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
        self.appState = appState
        hasStarted = false
        needsRefresh = true
        pendingSelectedToken = nil
        isApplyingNavigationIntent = true
        searchQuery = ""
        selectedFilter = .all
        isApplyingNavigationIntent = false
        results = []
        selectedResultID = nil
        selectedResult = nil
        selectedDetail = nil
        isLoadingDetail = false
        detailErrorMessage = nil
        selectedRequiredBy = []
        isLoadingRequiredBy = false
        queryGuardrail = nil
        selectedGuardrail = nil
        isSearching = false
        catalogFormulaCount = 0
        catalogCaskCount = 0
        totalCatalogCount = 0
        installedCount = 0
        outdatedCount = 0
        lastCatalogSyncAt = nil
        lastSearchDurationMS = nil
        recoverableErrorMessage = nil
        syncStatusMessage = nil
        isPinningPackage = false
        presentedPlan = nil
        isMaintenanceSheetPresented = false
        maintenanceRunAutoremove = true
        maintenanceRunCleanup = true
        maintenanceScrubCache = false
        maintenancePreview = nil
        sanitizedMaintenancePreviewOutput = ""
        isLoadingMaintenancePreview = false
        isRunningMaintenance = false
        maintenanceErrorMessage = nil
        isEnvSettingsPresented = false
        isServicesSheetPresented = false
        isTapTrustSheetPresented = false
        isBundleSheetPresented = false
        rateLimitRetryAfterSeconds = nil
        rateLimitResetDate = nil
        selectedInspectorTab = .info
        selectedSourceState = .idle
        selectedLinkageState = .idle
        envSettingsStatusMessage = nil
        envSettingsValidationError = nil
        isInspectorPresented = appState.isBrewInspectorPresented
        subscribeToEventBus(appState: appState)
    }

    func stop() {
        planGeneration &+= 1
        maintenancePreviewGeneration &+= 1
        isPlanningMutation = false
        isLoadingMaintenancePreview = false
        searchGate.cancel()
        eventTask?.cancel()
        eventTask = nil
        detailLoadTask?.cancel()
        detailLoadTask = nil
        requiredByLoadTask?.cancel()
        requiredByLoadTask = nil
        sourceLoadTask?.cancel()
        sourceLoadTask = nil
        linkageLoadTask?.cancel()
        linkageLoadTask = nil
        maintenancePreviewTask?.cancel()
        maintenancePreviewTask = nil
    }

    func refreshAll() async {
        guard let appState else { return }
        recoverableErrorMessage = nil
        refreshMetadataCounts()
        loadBrewEnvSettings()
        if !appState.isUITestMode && !appState.isPreviewMode && !appState.hasActiveWriteTask {
            do {
                _ = try await appState.brewService.refreshInstalledInventory()
                refreshMetadataCounts()
            } catch {
                appState.errorCenter.present(
                    error,
                    context: "Refresh Homebrew Inventory",
                    retryAction: { [weak self] in
                        await self?.retryInventoryRefreshOnly()
                    }
                )
            }
        }
        executeSearchImmediately()
        if let current = selectedResult {
            loadDetail(for: current)
        }
    }

    func applyQuickSearch(_ query: String) {
        searchGate.cancel()
        searchQuery = query
        executeSearchImmediately()
    }

    // MARK: - 150 ms Debounced Local FTS5 Search

    internal func scheduleDebouncedSearch() {
        isSearching = true
        searchGate.schedule(debounce: Self.searchDebounceInterval) { [weak self] generation, gate in
            guard let self, gate.isCurrent(generation) else { return }
            self.executeSearchImmediately()
        }
    }

    func executeSearchImmediately() {
        searchGate.cancel()
        guard let appState else {
            isSearching = false
            return
        }

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let clock = ContinuousClock()
        let startedAt = clock.now
        recoverableErrorMessage = nil

        do {
            let fetched: [BrewSearchResult]
            if trimmed.isEmpty {
                fetched = try loadInstalledBrowseResults(from: appState, filter: selectedFilter)
                queryGuardrail = nil
            } else {
                let rawResults = try appState.brewService.search(
                    query: trimmed,
                    kind: selectedFilter.packageKindFilter,
                    statusFilter: selectedFilter.catalogStatusFilter,
                    limit: Self.defaultSearchLimit
                )
                fetched = rawResults
                if selectedFilter == .all || selectedFilter == .formula {
                    queryGuardrail = evaluateQueryGuardrail(query: trimmed, results: rawResults, appState: appState)
                } else {
                    queryGuardrail = nil
                }
            }

            let elapsed = startedAt.duration(to: clock.now)
            let (seconds, attoseconds) = elapsed.components
            let durationMS = max(0, Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000))
            lastSearchDurationMS = durationMS
            results = fetched
            isSearching = false
            if trimmed.isEmpty {
                appState.updateSettledSubtitle(
                    String(
                        localized: "brew.meta.counts",
                        defaultValue: "\(installedCount) installed · \(totalCatalogCount) indexed",
                        table: "CoreViews"
                    ),
                    for: .brew
                )
            } else {
                appState.updateSettledSubtitle(
                    String(
                        localized: "brew.meta.search_latency",
                        defaultValue: "\(fetched.count) results · \(durationMS) ms",
                        table: "CoreViews"
                    ),
                    for: .brew
                )
            }

            if let token = pendingSelectedToken, !token.isEmpty {
                pendingSelectedToken = nil
                if let exact = results.first(where: {
                    $0.record.token.caseInsensitiveCompare(token) == .orderedSame
                }) {
                    selectedResultID = exact.id
                } else {
                    selectedResultID = results.first?.id
                }
            } else if let existingID = selectedResultID, results.contains(where: { $0.id == existingID }) {
                updateSelectedGuardrail(for: selectedResult)
            } else {
                selectedResultID = results.first?.id
            }
        } catch {
            isSearching = false
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
        }
    }

    internal func loadInstalledBrowseResults(
        from appState: AppShellState,
        filter: BrewFilterCategory
    ) throws(RackError) -> [BrewSearchResult] {
        try appState.catalogStore.listInstalledWithCatalogMetadata(
            kind: filter.packageKindFilter,
            outdatedOnly: filter == .outdated
        )
    }

    internal func evaluateQueryGuardrail(
        query: String,
        results: [BrewSearchResult],
        appState: AppShellState
    ) -> OwnershipClassification? {
        if let direct = try? appState.runtimeGuardrail.classify(formulaToken: query, isDirectUserRequest: true),
            direct.shouldRedirectToVfox
        {
            return direct
        }
        if let topFormula = results.first(where: { $0.record.kind == .formula && $0.rankTier == 0 }),
            let classified = try? appState.runtimeGuardrail.classify(
                formulaToken: topFormula.record.token,
                isDirectUserRequest: true
            ),
            classified.shouldRedirectToVfox
        {
            return classified
        }
        return nil
    }

}
