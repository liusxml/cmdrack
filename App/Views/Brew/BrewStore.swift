import Foundation
import Observation
import RackCore

enum BrewFilterCategory: String, CaseIterable, Identifiable, Sendable {
    case all
    case formula
    case cask
    case installed
    case outdated

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            String(localized: "brew.filter.all", defaultValue: "All", table: "CoreViews")
        case .formula:
            String(localized: "brew.filter.formula", defaultValue: "Formula", table: "CoreViews")
        case .cask:
            String(localized: "brew.filter.cask", defaultValue: "Cask", table: "CoreViews")
        case .installed:
            String(localized: "brew.filter.installed", defaultValue: "Installed", table: "CoreViews")
        case .outdated:
            String(localized: "brew.filter.outdated", defaultValue: "Outdated", table: "CoreViews")
        }
    }

    var packageKindFilter: PackageKind? {
        switch self {
        case .formula:
            .formula
        case .cask:
            .cask
        case .all, .installed, .outdated:
            nil
        }
    }

    var catalogStatusFilter: CatalogStatusFilter {
        switch self {
        case .installed:
            .installedOnly
        case .outdated:
            .outdatedOnly
        case .all, .formula, .cask:
            .all
        }
    }

    var accessibilityID: String {
        "cmdrack.brew.filter.\(rawValue)"
    }
}

struct PresentedBrewMutationPlan: Identifiable, Sendable, Equatable {
    let id = UUID()
    let plan: BrewMutationPlan
}

/// Per-module `@Observable @MainActor` store for `Apps · brew`.
///
/// Manages 150 ms debounced local FTS5 catalog search, category/status filtering,
/// `RuntimeGuardrail` classification, live `brew info --json=v2` detail inspection,
/// two-stage `--dry-run` planning/execution via `SwiftTermProcessRunner`, and non-proxy
/// `brew.env` recommended/advanced configuration.
@Observable
@MainActor
final class BrewStore {
    static let searchDebounceInterval: Duration = .milliseconds(150)
    static let defaultSearchLimit = 60

    static let quickSearchSuggestions: [String] = [
        "jq",
        "ripgrep",
        "coteditor",
        "ghostty",
        "docker",
        "node",
        "python@3.13",
    ]

    // MARK: - Search & Filter State

    var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue, !isApplyingNavigationIntent else { return }
            scheduleDebouncedSearch()
        }
    }

    var selectedFilter: BrewFilterCategory = .all {
        didSet {
            guard selectedFilter != oldValue, !isApplyingNavigationIntent else { return }
            executeSearchImmediately()
        }
    }

    private(set) var results: [BrewSearchResult] = [] {
        didSet {
            recomputeDerivedResultState()
        }
    }
    private(set) var isSearching = false
    private(set) var catalogFormulaCount = 0
    private(set) var catalogCaskCount = 0
    private(set) var totalCatalogCount = 0
    private(set) var installedCount = 0
    private(set) var outdatedCount = 0
    private(set) var lastCatalogSyncAt: Date?
    private(set) var lastSearchDurationMS: Int?
    private(set) var recoverableErrorMessage: String?

    // MARK: - Selection, Guardrail & Inspector Detail

    var isInspectorPresented = true {
        didSet {
            guard isInspectorPresented != oldValue else { return }
            if let appState, appState.isBrewInspectorPresented != isInspectorPresented {
                appState.isBrewInspectorPresented = isInspectorPresented
            }
        }
    }

    var selectedResultID: String? {
        didSet {
            guard selectedResultID != oldValue else { return }
            recomputeSelectedResult()
            handleSelectionChanged()
        }
    }

    private(set) var selectedResult: BrewSearchResult?
    private(set) var sanitizedDescriptionsByID: [String: String] = [:]
    private(set) var selectedDetail: BrewPackageDetail? {
        didSet {
            recomputeSanitizedSelectedDetail()
        }
    }
    private(set) var sanitizedSelectedDetailDescription: String?
    private(set) var sanitizedSelectedDetailCaveats: String?
    private(set) var sanitizedSelectedDetailHomepage: String?
    private(set) var isLoadingDetail = false
    private(set) var detailErrorMessage: String?
    private(set) var selectedRequiredBy: [String] = []
    private(set) var isLoadingRequiredBy = false
    private(set) var queryGuardrail: OwnershipClassification?
    private(set) var selectedGuardrail: OwnershipClassification?

    // MARK: - Catalog Sync, Pinning, Maintenance & Mutation Sheet State

    private(set) var isSyncingCatalog = false
    private(set) var syncStatusMessage: String?
    private(set) var isPlanningMutation = false
    private(set) var isExecutingMutation = false
    private(set) var isPinningPackage = false
    var presentedPlan: PresentedBrewMutationPlan? {
        didSet {
            if let dryRunOutput = presentedPlan?.plan.dryRunOutput, !dryRunOutput.isEmpty {
                sanitizedPresentedPlanDryRunOutput = Self.sanitizeMultilineUntrustedText(
                    dryRunOutput,
                    maxLength: 4_000
                )
            } else {
                sanitizedPresentedPlanDryRunOutput = ""
            }
        }
    }
    private(set) var sanitizedPresentedPlanDryRunOutput = ""

    // MARK: - Maintenance Sheet State (`brew cleanup` / `brew autoremove`)

    var isMaintenanceSheetPresented = false
    var maintenanceRunAutoremove = true
    var maintenanceRunCleanup = true
    var maintenanceScrubCache = false
    private(set) var maintenancePreview: BrewMaintenancePreview?
    private(set) var sanitizedMaintenancePreviewOutput = ""
    private(set) var isLoadingMaintenancePreview = false
    private(set) var isRunningMaintenance = false
    private(set) var maintenanceErrorMessage: String?

    // MARK: - Non-Proxy brew.env Settings Sheet State

    var isEnvSettingsPresented = false
    var envSettings = BrewEnvironmentSettings()
    var cleanupDaysText = "14"
    var autoUpdateSecsText = "86400"
    var downloadConcurrencyText = ""
    var apiDomainText = ""
    private(set) var isSavingEnvSettings = false
    private(set) var envSettingsStatusMessage: String?
    private(set) var envSettingsValidationError: String?

    // MARK: - Internal Wiring

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var detailLoadTask: Task<Void, Never>?
    @ObservationIgnored private var requiredByLoadTask: Task<Void, Never>?
    @ObservationIgnored private var maintenancePreviewTask: Task<Void, Never>?
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var needsRefresh = false
    @ObservationIgnored private var isApplyingNavigationIntent = false
    @ObservationIgnored private var pendingSelectedToken: String?
    @ObservationIgnored private var planGeneration: UInt64 = 0
    @ObservationIgnored private var maintenancePreviewGeneration: UInt64 = 0

    // MARK: - Derived Properties

    /// Active runtime guardrail classification to surface prominently at the top of search/selection.
    var activeGuardrailClassification: OwnershipClassification? {
        if let selectedGuardrail, selectedGuardrail.shouldRedirectToVfox {
            return selectedGuardrail
        }
        if let queryGuardrail, queryGuardrail.shouldRedirectToVfox {
            return queryGuardrail
        }
        return nil
    }

    func sanitizedDescription(for result: BrewSearchResult) -> String {
        if let cached = sanitizedDescriptionsByID[result.id] {
            return cached
        }
        return CredentialRedactor.sanitizeUntrustedText(result.record.desc, maxLength: 140)
    }

    private func recomputeDerivedResultState() {
        var sanitized: [String: String] = [:]
        sanitized.reserveCapacity(results.count)
        for item in results where !item.record.desc.isEmpty {
            sanitized[item.id] = CredentialRedactor.sanitizeUntrustedText(item.record.desc, maxLength: 140)
        }
        sanitizedDescriptionsByID = sanitized
        recomputeSelectedResult()
    }

    private func recomputeSelectedResult() {
        guard let selectedResultID else {
            selectedResult = nil
            return
        }
        selectedResult = results.first { $0.id == selectedResultID }
    }

    private func recomputeSanitizedSelectedDetail() {
        guard let detail = selectedDetail else {
            sanitizedSelectedDetailDescription = nil
            sanitizedSelectedDetailCaveats = nil
            sanitizedSelectedDetailHomepage = nil
            return
        }

        if detail.desc.isEmpty {
            sanitizedSelectedDetailDescription = nil
        } else {
            sanitizedSelectedDetailDescription = CredentialRedactor.sanitizeUntrustedText(
                detail.desc,
                maxLength: 320
            )
        }

        if let rawCaveats = detail.caveats,
            !rawCaveats.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            sanitizedSelectedDetailCaveats = Self.sanitizeMultilineUntrustedText(rawCaveats, maxLength: 2_000)
        } else {
            sanitizedSelectedDetailCaveats = nil
        }

        if detail.homepage.isEmpty {
            sanitizedSelectedDetailHomepage = nil
        } else {
            sanitizedSelectedDetailHomepage = CredentialRedactor.sanitizeUntrustedText(
                detail.homepage,
                maxLength: 200
            )
        }
    }

    func dismissSyncStatusMessage() {
        syncStatusMessage = nil
    }

    // MARK: - Lifecycle & Cross-Module Navigation

    func bindAppStateIfNeeded(_ appState: AppState) {
        if self.appState == nil {
            self.appState = appState
        }
    }

    func applyNavigationIntent(
        filter: BrewFilterCategory?,
        query: String?,
        selectToken: String?
    ) {
        searchDebounceTask?.cancel()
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

    func activate(with appState: AppState) async {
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

    func start(with appState: AppState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

    func resetForCleanup(rebindTo appState: AppState) {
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
        eventTask?.cancel()
        eventTask = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        detailLoadTask?.cancel()
        detailLoadTask = nil
        requiredByLoadTask?.cancel()
        requiredByLoadTask = nil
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
        searchDebounceTask?.cancel()
        searchQuery = query
        executeSearchImmediately()
    }

    // MARK: - 150 ms Debounced Local FTS5 Search

    private func scheduleDebouncedSearch() {
        searchDebounceTask?.cancel()
        isSearching = true
        searchDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.searchDebounceInterval)
            guard !Task.isCancelled else { return }
            self?.executeSearchImmediately()
        }
    }

    func executeSearchImmediately() {
        searchDebounceTask?.cancel()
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
            lastSearchDurationMS = max(0, Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000))
            results = fetched
            isSearching = false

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

    private func loadInstalledBrowseResults(
        from appState: AppState,
        filter: BrewFilterCategory
    ) throws(RackError) -> [BrewSearchResult] {
        try appState.catalogStore.listInstalledWithCatalogMetadata(
            kind: filter.packageKindFilter,
            outdatedOnly: filter == .outdated
        )
    }

    private func evaluateQueryGuardrail(
        query: String,
        results: [BrewSearchResult],
        appState: AppState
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

    // MARK: - Selection & Package Detail Inspector

    private func handleSelectionChanged() {
        detailLoadTask?.cancel()
        requiredByLoadTask?.cancel()
        detailErrorMessage = nil
        selectedRequiredBy = []
        isLoadingRequiredBy = false

        guard let result = selectedResult else {
            selectedDetail = nil
            selectedGuardrail = nil
            isLoadingDetail = false
            return
        }

        updateSelectedGuardrail(for: result)
        loadDetail(for: result)
    }

    private func updateSelectedGuardrail(for result: BrewSearchResult?) {
        guard let appState, let result, result.record.kind == .formula else {
            selectedGuardrail = nil
            return
        }
        let classification = try? appState.runtimeGuardrail.classify(
            formulaToken: result.record.token,
            isDirectUserRequest: true
        )
        selectedGuardrail = classification?.shouldRedirectToVfox == true ? classification : nil
    }

    func loadDetail(for result: BrewSearchResult) {
        detailLoadTask?.cancel()
        requiredByLoadTask?.cancel()
        selectedRequiredBy = []
        isLoadingRequiredBy = false
        guard let appState else { return }

        let targetID = result.id
        if appState.isUITestMode || appState.isPreviewMode {
            isLoadingDetail = false
            detailErrorMessage = nil
            selectedDetail = makeOfflineDetail(for: result, appState: appState)
            if result.record.kind == .formula && result.isInstalled && result.record.token == "jq" {
                selectedRequiredBy = []
            }
            return
        }

        isLoadingDetail = true
        detailErrorMessage = nil
        selectedDetail = makeOfflineDetail(for: result, appState: appState)

        detailLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let liveDetail = try await appState.brewService.detail(
                    token: result.record.token,
                    kind: result.record.kind
                )
                guard !Task.isCancelled, self.selectedResultID == targetID else { return }
                self.selectedDetail = liveDetail
                self.isLoadingDetail = false
            } catch {
                guard !Task.isCancelled, self.selectedResultID == targetID else { return }
                self.isLoadingDetail = false
                self.detailErrorMessage = CredentialRedactor.redact(error.localizedDescription)
            }
        }

        if result.record.kind == .formula && result.isInstalled {
            loadRequiredBy(for: result, targetID: targetID, appState: appState)
        }
    }

    private func loadRequiredBy(for result: BrewSearchResult, targetID: String, appState: AppState) {
        requiredByLoadTask?.cancel()
        isLoadingRequiredBy = true
        let token = result.record.token
        requiredByLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let dependents = (try? await appState.brewService.usesInstalled(formula: token)) ?? []
            guard !Task.isCancelled, self.selectedResultID == targetID else { return }
            self.selectedRequiredBy = dependents
            self.isLoadingRequiredBy = false
        }
    }

    private func makeOfflineDetail(for result: BrewSearchResult, appState: AppState) -> BrewPackageDetail {
        let installed = try? appState.catalogStore.installedRecord(kind: result.record.kind, token: result.record.token)
        let installedVersions = [result.installedVersion ?? installed?.installedVersion].compactMap { $0 }
        let sampleCaveats: String? =
            if result.record.hasPkgArtifact {
                String(
                    localized: "brew.caveat.fallback_pkg_elevation",
                    defaultValue:
                        "This Cask installs a .pkg system installer and requires administrator authentication in the terminal drawer.",
                    table: "CoreViews"
                )
            } else if result.record.runtimeOwner == "vfox" {
                String(
                    localized: "brew.caveat.fallback_runtime_vfox",
                    defaultValue:
                        "Managed language runtime: CmdRack recommends installing this runtime via SDKs · vfox to avoid PATH shadowing.",
                    table: "CoreViews"
                )
            } else {
                nil
            }

        return BrewPackageDetail(
            kind: result.record.kind,
            token: result.record.token,
            fullName: result.record.fullName,
            displayName: result.record.displayName,
            desc: result.record.desc,
            homepage: "",
            version: result.record.version,
            tap: result.record.tap,
            installedVersions: installedVersions,
            outdated: result.outdated,
            pinned: result.pinned || installed?.pinned == true,
            pinnedVersion: result.pinnedVersion ?? installed?.pinnedVersion,
            installedOnRequest: result.installedOnRequest ?? installed?.installedOnRequest,
            hasService: result.hasService || installed?.hasService == true,
            kegOnly: result.kegOnly || installed?.kegOnly == true,
            autoUpdates: result.autoUpdates || installed?.autoUpdates == true,
            dependencies: [],
            caveats: sampleCaveats,
            appPaths: installed?.appPaths ?? [],
            hasPkgArtifact: result.record.hasPkgArtifact,
            requiresElevation: result.record.hasPkgArtifact,
            deprecated: result.record.deprecated,
            disabled: result.record.disabled
        )
    }

    // MARK: - Catalog Sync

    func syncCatalog(force: Bool = true) async {
        guard let appState, !isSyncingCatalog else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            lastCatalogSyncAt = Date()
            syncStatusMessage = String(
                localized: "brew.sync.offline_ready",
                defaultValue: "Local fixture catalog ready.",
                table: "CoreViews"
            )
            return
        }

        isSyncingCatalog = true
        syncStatusMessage = nil
        recoverableErrorMessage = nil
        defer { isSyncingCatalog = false }

        do {
            let report = try await appState.brewService.syncCatalog(force: force)
            refreshMetadataCounts()
            executeSearchImmediately()
            let total = report.formula.recordCount + report.cask.recordCount
            syncStatusMessage = String(
                localized: "brew.sync.completed",
                defaultValue: "Synced \(total) Homebrew packages in \(report.durationMS) ms.",
                table: "CoreViews"
            )

            if !appState.hasActiveWriteTask {
                do {
                    _ = try await appState.brewService.refreshInstalledInventory()
                    refreshMetadataCounts()
                    executeSearchImmediately()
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
        } catch {
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Sync Homebrew Catalog",
                retryAction: { [weak self] in
                    await self?.syncCatalog(force: force)
                }
            )
        }
    }

    // MARK: - Two-Stage Mutation Plan (--dry-run) & Execution

    func preparePlan(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        bypassRuntimeGuardrail: Bool = false,
        expectedPresentationID: UUID? = nil
    ) async {
        guard let appState, !isPlanningMutation else { return }

        planGeneration &+= 1
        let generation = planGeneration
        isPlanningMutation = true
        recoverableErrorMessage = nil
        defer {
            if generation == planGeneration {
                isPlanningMutation = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let offlinePlan = buildOfflineDryRunPlan(
                action: action,
                kind: kind,
                target: target,
                bypassRuntimeGuardrail: bypassRuntimeGuardrail,
                appState: appState
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            if let expectedPresentationID, presentedPlan?.id != expectedPresentationID {
                return
            }
            presentedPlan = PresentedBrewMutationPlan(plan: offlinePlan)
            return
        }

        do {
            let plan = try await appState.brewService.plan(
                action: action,
                kind: kind,
                target: target,
                bypassRuntimeGuardrail: bypassRuntimeGuardrail
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            if let expectedPresentationID, presentedPlan?.id != expectedPresentationID {
                return
            }
            presentedPlan = PresentedBrewMutationPlan(plan: plan)
        } catch {
            guard generation == planGeneration, !Task.isCancelled else { return }
            if let expectedPresentationID, presentedPlan?.id != expectedPresentationID {
                return
            }
            if BrewService.isSelfUpgradeBlockedError(error) {
                appState.presentSelfUpgradeGuard(command: BrewService.selfUpgradeTerminalCommand)
                return
            }
            appState.errorCenter.present(
                error,
                context: "Homebrew --dry-run Preview",
                retryAction: { [weak self] in
                    await self?.preparePlan(
                        action: action,
                        kind: kind,
                        target: target,
                        bypassRuntimeGuardrail: bypassRuntimeGuardrail,
                        expectedPresentationID: expectedPresentationID
                    )
                }
            )
        }
    }

    func prepareUpgradeAllPlan() async {
        guard let appState, !isPlanningMutation else { return }

        planGeneration &+= 1
        let generation = planGeneration
        isPlanningMutation = true
        recoverableErrorMessage = nil
        defer {
            if generation == planGeneration {
                isPlanningMutation = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let offlinePlan = buildOfflineDryRunPlan(
                action: .upgradeAll,
                kind: .formula,
                target: "all",
                bypassRuntimeGuardrail: false,
                appState: appState
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: offlinePlan)
            return
        }

        do {
            let plan = try await appState.brewService.planUpgradeAll()
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: plan)
        } catch {
            guard generation == planGeneration, !Task.isCancelled else { return }
            appState.errorCenter.present(
                error,
                context: "Homebrew Upgrade All Preview",
                retryAction: { [weak self] in
                    await self?.prepareUpgradeAllPlan()
                }
            )
        }
    }

    func prepareUpgradeVulnerablePlan(minSeverity: String? = "high") async {
        guard let appState, !isPlanningMutation else { return }

        planGeneration &+= 1
        let generation = planGeneration
        isPlanningMutation = true
        recoverableErrorMessage = nil
        defer {
            if generation == planGeneration {
                isPlanningMutation = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let offlinePlan = buildOfflineDryRunPlan(
                action: .upgradeVulnerable,
                kind: .formula,
                target: "vulnerable",
                bypassRuntimeGuardrail: false,
                appState: appState
            )
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: offlinePlan)
            return
        }

        do {
            let plan = try await appState.brewService.planUpgradeVulnerable(minSeverity: minSeverity)
            guard generation == planGeneration, !Task.isCancelled else { return }
            presentedPlan = PresentedBrewMutationPlan(plan: plan)
        } catch {
            guard generation == planGeneration, !Task.isCancelled else { return }
            appState.errorCenter.present(
                error,
                context: "Homebrew Security Upgrade Preview",
                retryAction: { [weak self] in
                    await self?.prepareUpgradeVulnerablePlan(minSeverity: minSeverity)
                }
            )
        }
    }

    var hasValidMaintenancePreview: Bool {
        guard let preview = maintenancePreview,
            maintenanceErrorMessage == nil,
            !isLoadingMaintenancePreview
        else {
            return false
        }
        return !maintenanceRunCleanup || preview.scrubEnabled == maintenanceScrubCache
    }

    func togglePin(kind: PackageKind, target: String, currentlyPinned: Bool) async {
        guard let appState, !isPinningPackage, !isExecutingMutation else { return }

        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: currentlyPinned ? "Unpin Homebrew Package" : "Pin Homebrew Package"
            )
            return
        }

        isPinningPackage = true
        syncStatusMessage = nil
        defer { isPinningPackage = false }

        if appState.isUITestMode || appState.isPreviewMode {
            syncStatusMessage =
                currentlyPinned
                ? String(
                    localized: "brew.pin.unpinned_status",
                    defaultValue: "Unpinned '\(target)'.",
                    table: "CoreViews"
                )
                : String(
                    localized: "brew.pin.pinned_status",
                    defaultValue: "Pinned '\(target)'. It will be skipped by brew upgrade.",
                    table: "CoreViews"
                )
            return
        }

        do {
            let pinResult: BrewPinResult
            if currentlyPinned {
                pinResult = try await appState.brewService.unpin(target: target, kind: kind)
                syncStatusMessage = String(
                    localized: "brew.pin.unpinned_status",
                    defaultValue: "Unpinned '\(target)'.",
                    table: "CoreViews"
                )
            } else {
                pinResult = try await appState.brewService.pin(target: target, kind: kind)
                syncStatusMessage = String(
                    localized: "brew.pin.pinned_status",
                    defaultValue: "Pinned '\(target)'. It will be skipped by brew upgrade.",
                    table: "CoreViews"
                )
            }
            if !pinResult.inventoryRefreshSucceeded {
                presentInventoryRefreshWarning(
                    targetName: target,
                    error: pinResult.inventoryRefreshError,
                    using: appState
                )
            }
            refreshMetadataCounts()
            executeSearchImmediately()
            if let current = selectedResult {
                loadDetail(for: current)
            }
        } catch {
            appState.errorCenter.present(
                error,
                context: currentlyPinned ? "Unpin Homebrew Package" : "Pin Homebrew Package"
            )
        }
    }

    // MARK: - Homebrew Maintenance Sheet (`brew autoremove` / `brew cleanup`)

    func openMaintenanceSheet() {
        maintenanceRunAutoremove = true
        maintenanceRunCleanup = true
        maintenanceScrubCache = false
        maintenancePreview = nil
        sanitizedMaintenancePreviewOutput = ""
        maintenanceErrorMessage = nil
        isMaintenanceSheetPresented = true
        scheduleMaintenancePreviewReload()
    }

    func scheduleMaintenancePreviewReload() {
        maintenancePreviewTask?.cancel()
        maintenancePreview = nil
        sanitizedMaintenancePreviewOutput = ""
        maintenanceErrorMessage = nil
        maintenancePreviewTask = Task { @MainActor [weak self] in
            await self?.loadMaintenancePreview()
        }
    }

    func loadMaintenancePreview() async {
        guard let appState else { return }

        maintenancePreviewGeneration &+= 1
        let generation = maintenancePreviewGeneration
        maintenancePreview = nil
        sanitizedMaintenancePreviewOutput = ""
        isLoadingMaintenancePreview = true
        maintenanceErrorMessage = nil
        let scrub = maintenanceScrubCache

        defer {
            if generation == maintenancePreviewGeneration {
                isLoadingMaintenancePreview = false
            }
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let samplePreview = BrewMaintenancePreview(
                cleanupOutput: scrub
                    ? "Would remove: ~/Library/Caches/Homebrew/downloads/old-tool--1.0.tar.gz (1.8MB)\nWould remove: /opt/homebrew/Cellar/jq/1.7.0 (1.2MB)"
                    : "Would remove: /opt/homebrew/Cellar/jq/1.7.0 (1.2MB)",
                cleanupEntries: scrub
                    ? [
                        "~/Library/Caches/Homebrew/downloads/old-tool--1.0.tar.gz (1.8MB)",
                        "/opt/homebrew/Cellar/jq/1.7.0 (1.2MB)",
                    ]
                    : ["/opt/homebrew/Cellar/jq/1.7.0 (1.2MB)"],
                autoremoveOutput: "Would autoremove 1 unneeded formula:\noniguruma",
                autoremovePackages: ["oniguruma"],
                scrubEnabled: scrub
            )
            guard generation == maintenancePreviewGeneration, !Task.isCancelled else { return }
            maintenancePreview = samplePreview
            sanitizedMaintenancePreviewOutput = Self.formatMaintenancePreviewOutput(samplePreview)
            return
        }

        do {
            let preview = try await appState.brewService.previewMaintenance(scrub: scrub)
            guard generation == maintenancePreviewGeneration, !Task.isCancelled else { return }
            maintenancePreview = preview
            sanitizedMaintenancePreviewOutput = Self.formatMaintenancePreviewOutput(preview)
        } catch {
            guard generation == maintenancePreviewGeneration, !Task.isCancelled else { return }
            maintenancePreview = nil
            sanitizedMaintenancePreviewOutput = ""
            maintenanceErrorMessage = CredentialRedactor.redact(error.localizedDescription())
        }
    }

    func runSelectedMaintenance() {
        guard let appState,
            !isRunningMaintenance,
            maintenanceRunAutoremove || maintenanceRunCleanup,
            hasValidMaintenancePreview
        else { return }

        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Run Homebrew Maintenance"
            )
            return
        }

        let shouldAutoremove = maintenanceRunAutoremove
        let shouldCleanup = maintenanceRunCleanup
        let shouldScrub = maintenanceScrubCache

        isMaintenanceSheetPresented = false

        if appState.isUITestMode || appState.isPreviewMode {
            syncStatusMessage = String(
                localized: "brew.maintenance.completed",
                defaultValue: "Homebrew maintenance completed.",
                table: "CoreViews"
            )
            return
        }

        appState.expandAndFocusTerminalDrawer()
        isRunningMaintenance = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isRunningMaintenance = false }

            do throws(RackError) {
                let result = try await appState.brewService.runMaintenance(
                    cleanup: shouldCleanup,
                    autoremove: shouldAutoremove,
                    scrub: shouldScrub,
                    interactiveRunner: appState.terminalRunner
                )
                if !result.inventoryRefreshSucceeded {
                    self.presentInventoryRefreshWarning(
                        targetName: "Homebrew Maintenance",
                        error: result.inventoryRefreshError,
                        using: appState
                    )
                }
                self.refreshAfterMutation()
                guard !result.wasCancelled else { return }
                self.syncStatusMessage = String(
                    localized: "brew.maintenance.completed",
                    defaultValue: "Homebrew maintenance completed.",
                    table: "CoreViews"
                )
            } catch {
                self.refreshAfterMutation()
                appState.errorCenter.present(error, context: "Run Homebrew Maintenance")
            }
        }
    }

    private static func formatMaintenancePreviewOutput(_ preview: BrewMaintenancePreview) -> String {
        var sections: [String] = []
        let autoremoveTrimmed = preview.autoremoveOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !autoremoveTrimmed.isEmpty {
            sections.append("# brew autoremove -n\n\(autoremoveTrimmed)")
        }
        let cleanupTrimmed = preview.cleanupOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanupTrimmed.isEmpty {
            let header = preview.scrubEnabled ? "# brew cleanup -n -s" : "# brew cleanup -n"
            sections.append("\(header)\n\(cleanupTrimmed)")
        }
        return sanitizeMultilineUntrustedText(sections.joined(separator: "\n\n"), maxLength: 4_000)
    }

    func executePresentedPlan() {
        guard let appState, let presented = presentedPlan, !isExecutingMutation else { return }
        let plan = presented.plan

        if plan.shouldRedirectToVfox {
            return
        }

        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Execute Homebrew Mutation"
            )
            return
        }

        // Dismiss modal confirmation sheet immediately BEFORE starting interactive PTY execution
        // so elevated sudo / Touch ID prompts in TerminalDrawerView are never blocked by a modal sheet.
        presentedPlan = nil

        if plan.requiresElevation {
            appState.expandAndFocusTerminalDrawer()
        }

        if appState.isUITestMode || appState.isPreviewMode {
            return
        }

        isExecutingMutation = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isExecutingMutation = false }

            do throws(RackError) {
                let result = try await appState.brewService.execute(
                    plan: plan,
                    interactiveRunner: appState.terminalRunner
                )
                if !result.wasCancelled && !result.inventoryRefreshSucceeded {
                    self.presentInventoryRefreshWarning(
                        targetName: plan.target,
                        error: result.inventoryRefreshError,
                        using: appState
                    )
                }
                self.refreshAfterMutation()
            } catch {
                self.refreshAfterMutation()
                appState.errorCenter.present(error, context: "Execute Homebrew Mutation")
            }
        }
    }

    private func refreshAfterMutation() {
        refreshMetadataCounts()
        executeSearchImmediately()
        if let current = selectedResult {
            loadDetail(for: current)
        }
    }

    private func presentInventoryRefreshWarning(
        targetName: String,
        error: RackError?,
        using appState: AppState
    ) {
        let detail =
            error?.localizedDescription()
            ?? String(
                localized: "brew.mutation.inventory_refresh_fallback_detail",
                defaultValue: "Unable to read updated Homebrew inventory.",
                table: "CoreViews"
            )
        let warningMessage = String(
            localized: "brew.mutation.inventory_refresh_warning",
            defaultValue:
                "Homebrew action succeeded for \(targetName), but refreshing local inventory failed (\(detail)). Retry to refresh inventory only.",
            table: "CoreViews"
        )
        appState.errorCenter.present(
            .databaseError(detail: warningMessage),
            context: "Refresh Homebrew Inventory",
            retryAction: { [weak self] in
                await self?.retryInventoryRefreshOnly()
            }
        )
    }

    private func retryInventoryRefreshOnly() async {
        guard let appState else { return }
        if appState.hasActiveWriteTask {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Refresh Homebrew Inventory",
                retryAction: { [weak self] in
                    await self?.retryInventoryRefreshOnly()
                }
            )
            return
        }
        do {
            _ = try await appState.brewService.refreshInstalledInventory()
            refreshMetadataCounts()
            executeSearchImmediately()
            if let current = selectedResult {
                loadDetail(for: current)
            }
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

    /// Builds the primary non-destructive CLI command matching the package's current state:
    /// `brew install` for uninstalled packages, `brew upgrade` for outdated packages, and
    /// `brew info` for installed up-to-date packages (never silently copying `brew uninstall`).
    func primaryCLICommand(for result: BrewSearchResult) -> String {
        if !result.isInstalled {
            return cliCommand(for: result, action: .install)
        }
        if result.outdated {
            return cliCommand(for: result, action: .upgrade)
        }
        var parts = ["brew", "info"]
        if result.record.kind == .cask {
            parts.append("--cask")
        }
        parts.append(result.record.token)
        return parts.joined(separator: " ")
    }

    func cliCommand(for result: BrewSearchResult, action: BrewMutationAction) -> String {
        switch action {
        case .upgradeAll:
            return "brew upgrade"
        case .upgradeVulnerable:
            return "brew upgrade --vulnerable"
        case .reinstall:
            let kindFlag = result.record.kind == .cask ? "--cask" : "--formula"
            return "brew reinstall \(kindFlag) \(result.record.token)"
        case .install, .upgrade, .uninstall:
            var parts = ["brew", action.rawValue]
            if result.record.kind == .cask {
                parts.append("--cask")
            }
            parts.append(result.record.token)
            return parts.joined(separator: " ")
        }
    }

    func copyPrimaryCLICommand(for result: BrewSearchResult) {
        RackPasteboard.copy(primaryCLICommand(for: result))
    }

    func copyCLICommand(for result: BrewSearchResult, action: BrewMutationAction) {
        RackPasteboard.copy(cliCommand(for: result, action: action))
    }

    func copyPackageName(_ result: BrewSearchResult) {
        RackPasteboard.copy(result.record.token)
    }

    // MARK: - Non-Proxy brew.env Settings

    func loadBrewEnvSettings() {
        guard let appState else { return }
        envSettingsStatusMessage = nil
        envSettingsValidationError = nil
        if let loaded = try? appState.brewService.readBrewEnvSettings() {
            envSettings = loaded
        } else {
            envSettings = BrewEnvironmentSettings()
        }
        syncEnvSettingsTextFields()
    }

    func applyRecommendedBrewEnvDefaults() {
        envSettingsValidationError = nil
        envSettings.noEnvHints = BrewEnvironmentSettings.recommendedDefaults.noEnvHints
        envSettings.cleanupMaxAgeDays = BrewEnvironmentSettings.recommendedDefaults.cleanupMaxAgeDays
        envSettings.autoUpdateSeconds = BrewEnvironmentSettings.recommendedDefaults.autoUpdateSeconds
        // Preserve unsaved advanced text fields (`downloadConcurrencyText`, `apiDomainText`).
        cleanupDaysText = envSettings.cleanupMaxAgeDays.map(String.init) ?? ""
        autoUpdateSecsText = envSettings.autoUpdateSeconds.map(String.init) ?? ""
    }

    func saveBrewEnvSettings() {
        guard let appState, !isSavingEnvSettings else { return }
        isSavingEnvSettings = true
        envSettingsStatusMessage = nil
        envSettingsValidationError = nil
        defer { isSavingEnvSettings = false }

        var updated = envSettings

        let trimmedDays = cleanupDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDays.isEmpty {
            updated.cleanupMaxAgeDays = nil
        } else {
            guard let parsedDays = Int(trimmedDays), (0...3_650).contains(parsedDays) else {
                envSettingsValidationError = String(
                    localized: "brew.env.error.invalid_cleanup_days",
                    defaultValue:
                        "HOMEBREW_CLEANUP_MAX_AGE_DAYS must be a whole number between 0 and 3650 (or blank to unset).",
                    table: "CoreViews"
                )
                return
            }
            updated.cleanupMaxAgeDays = parsedDays
        }

        let trimmedAutoSecs = autoUpdateSecsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAutoSecs.isEmpty {
            updated.autoUpdateSeconds = nil
        } else {
            guard let parsedSecs = Int(trimmedAutoSecs), (0...31_536_000).contains(parsedSecs) else {
                envSettingsValidationError = String(
                    localized: "brew.env.error.invalid_auto_update_secs",
                    defaultValue:
                        "HOMEBREW_AUTO_UPDATE_SECS must be a whole number between 0 and 31536000 (or blank to unset).",
                    table: "CoreViews"
                )
                return
            }
            updated.autoUpdateSeconds = parsedSecs
        }

        let trimmedConcurrency = downloadConcurrencyText.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.downloadConcurrency = trimmedConcurrency.isEmpty ? nil : trimmedConcurrency

        let trimmedDomain = apiDomainText.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.apiDomain = trimmedDomain.isEmpty ? nil : trimmedDomain

        do {
            let result = try appState.brewService.applyBrewEnvSettings(updated)
            envSettings = updated
            if !result.didModifyFile {
                envSettingsStatusMessage = String(
                    localized: "brew.env.no_changes",
                    defaultValue: "No changes to brew.env.",
                    table: "CoreViews"
                )
            } else if result.backupURL != nil {
                envSettingsStatusMessage = String(
                    localized: "brew.env.saved",
                    defaultValue: "Saved to brew.env with backup.",
                    table: "CoreViews"
                )
            } else {
                envSettingsStatusMessage = String(
                    localized: "brew.env.saved_no_backup",
                    defaultValue: "Saved to brew.env.",
                    table: "CoreViews"
                )
            }
        } catch {
            appState.errorCenter.present(error, context: "Save brew.env Settings")
        }
    }

    private func syncEnvSettingsTextFields() {
        cleanupDaysText = envSettings.cleanupMaxAgeDays.map(String.init) ?? ""
        autoUpdateSecsText = envSettings.autoUpdateSeconds.map(String.init) ?? ""
        downloadConcurrencyText = envSettings.downloadConcurrency ?? ""
        apiDomainText = envSettings.apiDomain ?? ""
    }

    // MARK: - Text Sanitization Helper

    static func sanitizeMultilineUntrustedText(_ text: String, maxLength: Int = 2000) -> String {
        let redacted = CredentialRedactor.redact(text)
        let lines = redacted.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let sanitizedLines = lines.map { line -> String in
            let raw = String(line)
            if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                return ""
            }
            return CredentialRedactor.sanitizeUntrustedText(raw, maxLength: 400)
        }
        let joined = sanitizedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard joined.count > maxLength else { return joined }
        return String(joined.prefix(maxLength - 1)) + "…"
    }

    // MARK: - Private Helpers

    private func refreshMetadataCounts() {
        guard let appState else { return }
        catalogFormulaCount = (try? appState.catalogStore.catalogCount(kind: .formula)) ?? 0
        catalogCaskCount = (try? appState.catalogStore.catalogCount(kind: .cask)) ?? 0
        totalCatalogCount = catalogFormulaCount + catalogCaskCount
        let installed = (try? appState.catalogStore.listInstalledInventory()) ?? []
        installedCount = installed.count
        outdatedCount = installed.filter(\.outdated).count
        appState.updateSidebarBadges(outdatedBrewCount: outdatedCount)

        let formulaSync = try? appState.catalogStore.syncState(for: .brewFormula)?.lastOKAt
        let caskSync = try? appState.catalogStore.syncState(for: .brewCask)?.lastOKAt
        lastCatalogSyncAt = [formulaSync, caskSync].compactMap { $0 }.max()
    }

    private func buildOfflineDryRunPlan(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        bypassRuntimeGuardrail: Bool,
        appState: AppState
    ) -> BrewMutationPlan {
        switch action {
        case .upgradeAll:
            return BrewMutationPlan(
                action: .upgradeAll,
                kind: .formula,
                target: "all",
                arguments: ["upgrade"],
                dryRunOutput: "Would upgrade all outdated Homebrew Formulae and Casks.",
                affectedPackages: ["jq"],
                requiresElevation: false,
                elevationReasons: []
            )
        case .upgradeVulnerable:
            return BrewMutationPlan(
                action: .upgradeVulnerable,
                kind: .formula,
                target: "vulnerable",
                arguments: ["upgrade", "--vulnerable", "--severity=high"],
                dryRunOutput: "Would upgrade vulnerable Formulae with available security fixes.",
                affectedPackages: ["openssl@3"],
                requiresElevation: false,
                elevationReasons: []
            )
        case .reinstall:
            let record = try? appState.catalogStore.catalogRecord(kind: kind, token: target)
            let hasPkg = record?.hasPkgArtifact ?? false
            let elevationReasons = hasPkg ? ["cask_pkg_artifact"] : []
            let kindFlag = kind == .cask ? "--cask" : "--formula"
            return BrewMutationPlan(
                action: .reinstall,
                kind: kind,
                target: target,
                arguments: ["reinstall", kindFlag, target],
                dryRunOutput:
                    "Note: `brew reinstall` does not provide a `--dry-run` mode.\nCommand: brew reinstall \(kindFlag) \(target)",
                affectedPackages: [target],
                requiresElevation: !elevationReasons.isEmpty,
                elevationReasons: elevationReasons
            )
        case .install, .upgrade, .uninstall:
            break
        }

        var args = [action.rawValue]
        if kind == .cask {
            args.append("--cask")
        }
        args.append(target)

        var classification: OwnershipClassification?
        if kind == .formula && action == .install {
            classification = try? appState.runtimeGuardrail.classify(formulaToken: target, isDirectUserRequest: true)
            if classification?.shouldRedirectToVfox == true && !bypassRuntimeGuardrail {
                return BrewMutationPlan(
                    action: action,
                    kind: kind,
                    target: target,
                    arguments: args,
                    dryRunOutput: "",
                    affectedPackages: [],
                    requiresElevation: false,
                    elevationReasons: [],
                    guardrailClassification: classification,
                    guardrailBypassed: false
                )
            }
        }

        let record = try? appState.catalogStore.catalogRecord(kind: kind, token: target)
        let hasPkg = record?.hasPkgArtifact ?? false
        let elevationReasons = hasPkg ? ["cask_pkg_artifact"] : []
        let dryRunText = "Would \(action.rawValue) \(kind.rawValue) \(target)"

        return BrewMutationPlan(
            action: action,
            kind: kind,
            target: target,
            arguments: args,
            dryRunOutput: dryRunText,
            affectedPackages: [target],
            requiresElevation: !elevationReasons.isEmpty,
            elevationReasons: elevationReasons,
            guardrailClassification: classification,
            guardrailBypassed: classification?.shouldRedirectToVfox == true && bypassRuntimeGuardrail
        )
    }

    private func subscribeToEventBus(appState: AppState) {
        eventTask?.cancel()
        let bus = appState.eventBus
        eventTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self, let currentAppState = self.appState else { break }
                let isActive = currentAppState.selectedSection == .brew
                switch event {
                case .brewInventoryChanged, .caskInventoryChanged:
                    if isActive {
                        self.refreshMetadataCounts()
                        self.executeSearchImmediately()
                        if let current = self.selectedResult {
                            self.loadDetail(for: current)
                        }
                    } else {
                        self.needsRefresh = true
                    }
                case .catalogUpdated:
                    if isActive {
                        self.refreshMetadataCounts()
                        self.executeSearchImmediately()
                    } else {
                        self.needsRefresh = true
                    }
                case .preferencesChanged:
                    if isActive {
                        self.loadBrewEnvSettings()
                    } else {
                        self.needsRefresh = true
                    }
                case .vfoxInventoryChanged, .diagnosticsUpdated, .proxyConfigChanged,
                    .shellConfigChanged, .activeTaskChanged, .networkStatusChanged:
                    break
                }
            }
        }
    }
}
