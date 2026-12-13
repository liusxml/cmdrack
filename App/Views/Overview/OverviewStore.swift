import Foundation
import Observation
import RackCore

struct OverviewVulnFindingItem: Identifiable, Equatable, Sendable {
    let id: String
    let formula: String
    let version: String
    let advisorySummary: String
}

struct OverviewBrewDoctorFindingItem: Identifiable, Equatable, Sendable {
    let id: String
    let sanitizedText: String
    let redactedCommand: String?
}

struct OverviewVfoxDoctorFindingItem: Identifiable, Equatable, Sendable {
    let id: String
    let severityLabel: String
    let sanitizedMessage: String
}

struct OverviewShellConflictItem: Identifiable, Equatable, Sendable {
    let id: String
    let manager: String
    let filename: String
    let lineNumber: Int
}

/// Per-module read-only dashboard store for the `Overview` section.
///
/// Aggregates environment probes, installed/outdated package counts, `brew vulns --json`,
/// `brew doctor` / `vfox doctor`, Zsh startup-chain order diagnostics, and `sync_state`
/// freshness without embedding write forms.
@Observable
@MainActor
final class OverviewStore {
    // MARK: - Loading & Activity State

    private(set) var hasLoadedOnce = false
    private(set) var isLoading = false
    private(set) var isProbing = false
    private(set) var isRunningVulns = false
    private(set) var isRunningDoctor = false
    private(set) var isAdoptingVfoxReceipts = false
    private(set) var isSyncingCatalogs = false
    private(set) var lastUpdatedAt: Date?
    private(set) var recoverableErrorMessage: String?

    // MARK: - Aggregated Read-Only State

    private(set) var probeReport: EnvironmentProbeReport? {
        didSet {
            if let error = probeReport?.homebrew.error {
                sanitizedHomebrewProbeError = CredentialRedactor.sanitizeUntrustedText(
                    error.localizedDescription(),
                    maxLength: 140
                )
            } else {
                sanitizedHomebrewProbeError = nil
            }
        }
    }
    private(set) var sanitizedHomebrewProbeError: String?
    private(set) var proxyConfig: ProxyConfig?
    private(set) var installedFormulaCount = 0
    private(set) var installedCaskCount = 0
    private(set) var outdatedCount = 0
    private(set) var outdatedSummary: BrewOutdatedSummary?
    private(set) var catalogFormulaCount = 0
    private(set) var catalogCaskCount = 0
    private(set) var vfoxPluginCount = 0

    private(set) var vulnsReport: BrewVulnsReport? {
        didSet {
            recomputeVulnFindingItems()
        }
    }
    private(set) var vulnsUpdatedAt: Date?
    private(set) var fixableHighVulnItems: [OverviewVulnFindingItem] = []

    private(set) var brewDoctorReport: BrewDoctorReport? {
        didSet {
            recomputeBrewDoctorFindingItems()
        }
    }
    private(set) var brewDoctorUpdatedAt: Date?
    private(set) var brewDoctorFindingItems: [OverviewBrewDoctorFindingItem] = []

    private(set) var vfoxDoctorReport: VfoxDoctorReport? {
        didSet {
            recomputeVfoxDoctorFindingItems()
        }
    }
    private(set) var vfoxDoctorUpdatedAt: Date?
    private(set) var vfoxDoctorFindingItems: [OverviewVfoxDoctorFindingItem] = []

    private(set) var shellScan: ZshStartupChainScanResult? {
        didSet {
            recomputeShellConflictItems()
        }
    }
    private(set) var shellConflictItems: [OverviewShellConflictItem] = []

    private(set) var syncStates: [SyncStateRecord] = [] {
        didSet {
            syncStatesBySource = Dictionary(uniqueKeysWithValues: syncStates.map { ($0.source, $0) })
            var errors: [SyncSource: String] = [:]
            for record in syncStates {
                if let errorText = record.lastError, !errorText.isEmpty {
                    errors[record.source] = CredentialRedactor.sanitizeUntrustedText(errorText, maxLength: 100)
                }
            }
            sanitizedSyncErrorsBySource = errors
        }
    }
    private(set) var syncStatesBySource: [SyncSource: SyncStateRecord] = [:]
    private(set) var sanitizedSyncErrorsBySource: [SyncSource: String] = [:]

    // MARK: - Internal Wiring

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var needsRefresh = false
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var cleanupGeneration: UInt64 = 0

    // MARK: - Computed Readiness Summaries

    var isEnvironmentReady: Bool {
        probeReport?.isReadyForCoreWorkflows ?? false
    }

    var highSeverityFixableVulnsCount: Int {
        vulnsReport?.highSeverityFixableCount ?? 0
    }

    var hasAdoptableVfoxReceipts: Bool {
        vfoxDoctorReport?.hasAdoptableReceipts ?? false
    }

    var hasAnyDiagnosticWarning: Bool {
        if let probe = probeReport, !probe.isReadyForCoreWorkflows {
            return true
        }
        if let vulns = vulnsReport, !vulns.complete {
            return true
        }
        if highSeverityFixableVulnsCount > 0 {
            return true
        }
        if let brewDoc = brewDoctorReport, !brewDoc.ok {
            return true
        }
        if let vfoxDoc = vfoxDoctorReport, !vfoxDoc.ok {
            return true
        }
        if let scan = shellScan, scan.initOrderStatus != .optimal || !scan.conflicts.isEmpty {
            return true
        }
        return false
    }

    // MARK: - Lifecycle

    func activate(with appState: AppState) async {
        let needsBind = self.appState !== appState || eventTask == nil
        self.appState = appState
        if needsBind {
            subscribeToEventBus(appState: appState)
        }
        if !hasStarted {
            needsRefresh = false
            await loadDashboard(forceLiveProbe: true)
            if !Task.isCancelled {
                hasStarted = true
            } else {
                needsRefresh = true
            }
        } else if needsRefresh {
            needsRefresh = false
            await loadDashboard(forceLiveProbe: false)
            if Task.isCancelled {
                needsRefresh = true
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
        hasLoadedOnce = false
        isLoading = false
        isProbing = false
        isRunningVulns = false
        isRunningDoctor = false
        isAdoptingVfoxReceipts = false
        isSyncingCatalogs = false
        lastUpdatedAt = nil
        recoverableErrorMessage = nil
        probeReport = nil
        proxyConfig = nil
        installedFormulaCount = 0
        installedCaskCount = 0
        outdatedCount = 0
        outdatedSummary = nil
        catalogFormulaCount = 0
        catalogCaskCount = 0
        vfoxPluginCount = 0
        vulnsReport = nil
        vulnsUpdatedAt = nil
        brewDoctorReport = nil
        brewDoctorUpdatedAt = nil
        vfoxDoctorReport = nil
        vfoxDoctorUpdatedAt = nil
        shellScan = nil
        syncStates = []
        subscribeToEventBus(appState: appState)
    }

    func stop() {
        loadGeneration &+= 1
        cleanupGeneration &+= 1
        eventTask?.cancel()
        eventTask = nil
    }

    func refreshAll() async {
        await loadDashboard(forceLiveProbe: true)
    }

    func handleForegroundChange() async {
        await loadDashboard(forceLiveProbe: false)
    }

    // MARK: - Dashboard Loading

    private func loadDashboard(forceLiveProbe: Bool) async {
        guard let appState else { return }
        loadGeneration &+= 1
        let generation = loadGeneration

        if !hasLoadedOnce {
            isLoading = true
        }
        recoverableErrorMessage = nil

        loadCachedSnapshots(from: appState)
        scanShellChain(from: appState)
        loadProxySummary(from: appState)

        if appState.isUITestMode || appState.isPreviewMode {
            seedOfflineFixtureState(from: appState)
            hasLoadedOnce = true
            isLoading = false
            lastUpdatedAt = Date()
            publishSidebarBadges(to: appState)
            return
        }

        hasLoadedOnce = true
        isLoading = false

        if forceLiveProbe {
            await runLiveProbesAndOutdatedCheck(from: appState, expectedGeneration: generation)
        }
        guard !Task.isCancelled, generation == loadGeneration else { return }
        lastUpdatedAt = Date()
        publishSidebarBadges(to: appState)
    }

    private func publishSidebarBadges(to appState: AppState) {
        appState.updateSidebarBadges(
            outdatedBrewCount: outdatedCount,
            hasOverviewWarning: hasAnyDiagnosticWarning
        )
    }

    private func loadCachedSnapshots(from appState: AppState) {
        do {
            let installed = try appState.catalogStore.listInstalledInventory()
            installedFormulaCount = installed.filter { $0.kind == .formula }.count
            installedCaskCount = installed.filter { $0.kind == .cask }.count
            let cachedOutdated = installed.filter(\.outdated).count
            if outdatedSummary == nil {
                outdatedCount = cachedOutdated
            }

            catalogFormulaCount = try appState.catalogStore.catalogCount(kind: .formula)
            catalogCaskCount = try appState.catalogStore.catalogCount(kind: .cask)
            vfoxPluginCount = try appState.catalogStore.listVfoxPlugins().count
            syncStates = try appState.catalogStore.listSyncStates()

            let decoder = ActionPlan.makeJSONDecoder()

            if let vulnsSnap = try appState.catalogStore.diagnosticSnapshot(for: .brewVulns) {
                vulnsUpdatedAt = vulnsSnap.updatedAt
                vulnsReport = try? decoder.decode(BrewVulnsReport.self, from: Data(vulnsSnap.payloadJSON.utf8))
            }
            if let brewDoctorSnap = try appState.catalogStore.diagnosticSnapshot(for: .brewDoctor) {
                brewDoctorUpdatedAt = brewDoctorSnap.updatedAt
                brewDoctorReport = try? decoder.decode(
                    BrewDoctorReport.self, from: Data(brewDoctorSnap.payloadJSON.utf8))
            }
            if let vfoxDoctorSnap = try appState.catalogStore.diagnosticSnapshot(for: .vfoxDoctor) {
                vfoxDoctorUpdatedAt = vfoxDoctorSnap.updatedAt
                vfoxDoctorReport = try? decoder.decode(
                    VfoxDoctorReport.self, from: Data(vfoxDoctorSnap.payloadJSON.utf8))
            }
        } catch {
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
        }
    }

    private func scanShellChain(from appState: AppState) {
        do {
            shellScan = try appState.shellConfigStore.scanStartupChain()
        } catch {
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
        }
    }

    private func loadProxySummary(from appState: AppState) {
        proxyConfig = try? appState.proxySyncService.currentEffectiveProxyConfig()
    }

    private func runLiveProbesAndOutdatedCheck(
        from appState: AppState,
        expectedGeneration: UInt64
    ) async {
        isProbing = true
        defer {
            if expectedGeneration == loadGeneration {
                isProbing = false
            }
        }

        let report = await appState.environmentProbeService.probeAll()
        guard !Task.isCancelled, expectedGeneration == loadGeneration else { return }
        probeReport = report

        if report.homebrew.isReady {
            if let summary = try? await appState.brewService.outdatedSummary() {
                guard !Task.isCancelled, expectedGeneration == loadGeneration else { return }
                outdatedSummary = summary
                outdatedCount = summary.totalCount
            }
            if installedFormulaCount == 0 && installedCaskCount == 0, !appState.hasActiveWriteTask {
                guard !Task.isCancelled, expectedGeneration == loadGeneration else { return }
                _ = try? await appState.brewService.refreshInstalledInventory()
                guard !Task.isCancelled, expectedGeneration == loadGeneration else { return }
                loadCachedSnapshots(from: appState)
            }
        }
    }

    // MARK: - Explicit Diagnostic & Sync Actions

    func runVulnerabilityScan() async {
        guard let appState, !isRunningVulns else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            vulnsUpdatedAt = Date()
            return
        }

        let generation = cleanupGeneration
        isRunningVulns = true
        recoverableErrorMessage = nil
        defer {
            if generation == cleanupGeneration {
                isRunningVulns = false
            }
        }

        do {
            let report = try await appState.brewService.vulnsSummary()
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            vulnsReport = report
            vulnsUpdatedAt = report.updatedAt
            publishSidebarBadges(to: appState)
        } catch {
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Homebrew Vulnerability Scan",
                retryAction: { [weak self] in
                    await self?.runVulnerabilityScan()
                }
            )
        }
    }

    func runDoctorDiagnostics() async {
        guard let appState, !isRunningDoctor else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            let now = Date()
            brewDoctorUpdatedAt = now
            vfoxDoctorUpdatedAt = now
            scanShellChain(from: appState)
            return
        }

        let generation = cleanupGeneration
        isRunningDoctor = true
        recoverableErrorMessage = nil
        defer {
            if generation == cleanupGeneration {
                isRunningDoctor = false
            }
        }

        scanShellChain(from: appState)

        let brewReady = probeReport?.homebrew.isInstalled ?? true
        let vfoxReady = probeReport?.vfox.isInstalled ?? true

        if brewReady {
            do {
                let report = try await appState.brewService.doctorReport()
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                brewDoctorReport = report
                brewDoctorUpdatedAt = report.updatedAt
            } catch {
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
                appState.errorCenter.present(error, context: "brew doctor")
            }
        }

        if vfoxReady {
            do {
                let report = try await appState.vfoxService.doctorReport()
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                vfoxDoctorReport = report
                vfoxDoctorUpdatedAt = report.updatedAt
            } catch {
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
                appState.errorCenter.present(error, context: "vfox doctor")
            }
        }
        guard !Task.isCancelled, generation == cleanupGeneration else { return }
        publishSidebarBadges(to: appState)
    }

    func adoptVfoxDoctorReceipts() async {
        guard let appState, !isAdoptingVfoxReceipts else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Adopt Existing vfox Receipts"
            )
            return
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let now = Date()
            vfoxDoctorReport = VfoxDoctorReport(ok: true, findings: [], updatedAt: now)
            vfoxDoctorUpdatedAt = now
            publishSidebarBadges(to: appState)
            return
        }

        let generation = cleanupGeneration
        isAdoptingVfoxReceipts = true
        recoverableErrorMessage = nil
        defer {
            if generation == cleanupGeneration {
                isAdoptingVfoxReceipts = false
            }
        }

        do {
            let updatedReport = try await appState.vfoxService.adoptDoctorReceipts()
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            vfoxDoctorReport = updatedReport
            vfoxDoctorUpdatedAt = updatedReport.updatedAt
            publishSidebarBadges(to: appState)
        } catch {
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            loadCachedSnapshots(from: appState)
            publishSidebarBadges(to: appState)
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(error, context: "Adopt Existing vfox Receipts")
        }
    }

    func syncAllCatalogs() async {
        guard let appState, !isSyncingCatalogs else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            lastUpdatedAt = Date()
            return
        }

        let generation = cleanupGeneration
        isSyncingCatalogs = true
        recoverableErrorMessage = nil
        defer {
            if generation == cleanupGeneration {
                isSyncingCatalogs = false
            }
        }

        do {
            _ = try await appState.brewService.syncCatalog(force: true)
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            if probeReport?.homebrew.isReady == true {
                _ = try? await appState.brewService.refreshInstalledInventory()
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                outdatedSummary = nil
            }
            _ = try? await appState.vfoxService.syncPluginCatalog()
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            loadCachedSnapshots(from: appState)
            lastUpdatedAt = Date()
            publishSidebarBadges(to: appState)
        } catch {
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Sync Local Catalogs",
                retryAction: { [weak self] in
                    await self?.syncAllCatalogs()
                }
            )
        }
    }

    func syncState(for source: SyncSource) -> SyncStateRecord? {
        syncStatesBySource[source]
    }

    func sanitizedSyncError(for source: SyncSource) -> String? {
        sanitizedSyncErrorsBySource[source]
    }

    // MARK: - Derived Diagnostic Row Caching

    private func recomputeVulnFindingItems() {
        guard let report = vulnsReport else {
            fixableHighVulnItems = []
            return
        }
        var items: [OverviewVulnFindingItem] = []
        for (index, finding) in report.findings.enumerated() {
            let highEntries = finding.vulnerabilities.filter { $0.isHighOrCritical && $0.hasFixAvailable }
            guard let first = highEntries.first else { continue }
            let label = first.aliases.first ?? first.id
            let fix = first.fixedVersions.first ?? ""
            let summary = fix.isEmpty ? "\(label) (\(first.severity))" : "\(label) → \(fix)"
            items.append(
                OverviewVulnFindingItem(
                    id: "\(finding.formula):\(finding.version):\(first.id)#\(index)",
                    formula: finding.formula,
                    version: finding.version,
                    advisorySummary: summary
                )
            )
            if items.count == 5 {
                break
            }
        }
        fixableHighVulnItems = items
    }

    private func recomputeBrewDoctorFindingItems() {
        guard let report = brewDoctorReport else {
            brewDoctorFindingItems = []
            return
        }
        brewDoctorFindingItems = report.findings.prefix(4).enumerated().map { index, finding in
            let command = finding.remediation?.commands.first.flatMap { cmd -> String? in
                guard !cmd.isEmpty else { return nil }
                return CredentialRedactor.redact(cmd)
            }
            return OverviewBrewDoctorFindingItem(
                id: "brew-doctor-\(index)",
                sanitizedText: CredentialRedactor.sanitizeUntrustedText(finding.text, maxLength: 220),
                redactedCommand: command
            )
        }
    }

    private func recomputeVfoxDoctorFindingItems() {
        guard let report = vfoxDoctorReport else {
            vfoxDoctorFindingItems = []
            return
        }
        vfoxDoctorFindingItems = report.findings.prefix(4).enumerated().map { index, finding in
            OverviewVfoxDoctorFindingItem(
                id: "\(finding.id)#\(index)",
                severityLabel: finding.severity.uppercased(),
                sanitizedMessage: CredentialRedactor.sanitizeUntrustedText(finding.message, maxLength: 200)
            )
        }
    }

    private func recomputeShellConflictItems() {
        guard let scan = shellScan else {
            shellConflictItems = []
            return
        }
        shellConflictItems = scan.conflicts.prefix(4).enumerated().map { index, conflict in
            OverviewShellConflictItem(
                id: "\(conflict.fileRole.rawValue):\(conflict.lineNumber):\(conflict.manager)#\(index)",
                manager: conflict.manager,
                filename: conflict.fileRole.filename,
                lineNumber: conflict.lineNumber
            )
        }
    }

    // MARK: - Event Bus Subscription

    private func subscribeToEventBus(appState: AppState) {
        eventTask?.cancel()
        let bus = appState.eventBus
        eventTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self, let currentAppState = self.appState else { break }
                let isActive = currentAppState.selectedSection == .overview
                switch event {
                case .brewInventoryChanged, .caskInventoryChanged:
                    self.outdatedSummary = nil
                    if isActive {
                        self.loadCachedSnapshots(from: currentAppState)
                        self.lastUpdatedAt = Date()
                        self.publishSidebarBadges(to: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case .vfoxInventoryChanged, .catalogUpdated, .diagnosticsUpdated:
                    if isActive {
                        self.loadCachedSnapshots(from: currentAppState)
                        self.lastUpdatedAt = Date()
                        self.publishSidebarBadges(to: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case .shellConfigChanged:
                    if isActive {
                        self.scanShellChain(from: currentAppState)
                        self.lastUpdatedAt = Date()
                        self.publishSidebarBadges(to: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case .proxyConfigChanged:
                    if isActive {
                        self.loadProxySummary(from: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case let .networkStatusChanged(isOnline, timestamp):
                    if let existing = self.probeReport {
                        self.probeReport = EnvironmentProbeReport(
                            network: NetworkProbeResult(
                                probeURL: existing.network.probeURL,
                                isOnline: isOnline,
                                statusCode: isOnline ? existing.network.statusCode : nil,
                                latencyMS: existing.network.latencyMS,
                                errorDetail: isOnline ? nil : existing.network.errorDetail,
                                probedAt: timestamp
                            ),
                            xcodeCLT: existing.xcodeCLT,
                            homebrew: existing.homebrew,
                            vfox: existing.vfox,
                            probedAt: existing.probedAt
                        )
                        self.publishSidebarBadges(to: currentAppState)
                    }
                case .preferencesChanged, .activeTaskChanged:
                    break
                }
            }
        }
    }

    // MARK: - Offline UI Test & Preview Fixtures

    private func seedOfflineFixtureState(from appState: AppState) {
        let now = Date()
        probeReport = EnvironmentProbeReport(
            network: NetworkProbeResult(
                probeURL: EnvironmentProbeService.defaultNetworkProbeURL,
                isOnline: appState.isOnline,
                statusCode: appState.isOnline ? 200 : nil,
                latencyMS: 42,
                errorDetail: nil,
                probedAt: now
            ),
            xcodeCLT: XcodeCLTProbeResult(
                isInstalled: true,
                developerDirectory: "/Library/Developer/CommandLineTools",
                clangVersion: "Apple clang version 17.0.0",
                gitVersion: "git version 2.48.1"
            ),
            homebrew: HomebrewProbeResult(
                status: .ready,
                executablePath: appState.paths.homebrewExecutableURL.path,
                prefixPath: appState.paths.homebrewPrefixURL.path,
                version: "7.0.21",
                isPrefixWritable: true
            ),
            vfox: VfoxProbeResult(
                isInstalled: true,
                executablePath: appState.paths.vfoxExecutableURL.path,
                version: "1.1.1"
            ),
            probedAt: now
        )

        if vulnsReport == nil {
            vulnsReport = BrewVulnsReport(
                findings: [],
                checked: installedFormulaCount,
                complete: true,
                updatedAt: now
            )
            vulnsUpdatedAt = now
        }
        if brewDoctorReport == nil {
            brewDoctorReport = BrewDoctorReport(ok: true, tier: 1, findings: [], updatedAt: now)
            brewDoctorUpdatedAt = now
        }
        if vfoxDoctorReport == nil {
            vfoxDoctorReport = VfoxDoctorReport(ok: true, findings: [], updatedAt: now)
            vfoxDoctorUpdatedAt = now
        }
        if syncStates.isEmpty {
            syncStates = [
                SyncStateRecord(
                    source: .brewFormula,
                    endpointURL: "\(BrewService.defaultAPIDomain)/formula.json",
                    lastOKAt: now,
                    durationMS: 320,
                    recordCount: catalogFormulaCount
                ),
                SyncStateRecord(
                    source: .brewCask,
                    endpointURL: "\(BrewService.defaultAPIDomain)/cask.json",
                    lastOKAt: now,
                    durationMS: 280,
                    recordCount: catalogCaskCount
                ),
                SyncStateRecord(
                    source: .brewInstalled,
                    endpointURL: appState.paths.homebrewExecutableURL.path,
                    lastOKAt: now,
                    durationMS: 806,
                    recordCount: installedFormulaCount + installedCaskCount
                ),
                SyncStateRecord(
                    source: .vfoxRegistry,
                    endpointURL: "\(VfoxService.defaultRegistryAddress)/index.json",
                    lastOKAt: now,
                    durationMS: 145,
                    recordCount: vfoxPluginCount
                ),
            ]
        }
    }
}
