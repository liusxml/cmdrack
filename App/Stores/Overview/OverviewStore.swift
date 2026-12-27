import Foundation
import Observation
import RackCore

struct OverviewVulnFindingItem: Identifiable, Equatable, Sendable {
    let id: String
    let formula: String
    let version: String
    let advisorySummary: String
}

struct OverviewOSVFindingItem: Identifiable, Equatable, Sendable {
    let id: String
    let formula: String
    let version: String
    let source: BrewSecurityFindingSource
    let status: BrewSecurityFindingStatus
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

    var hasLoadedOnce = false
    var isLoading = false
    var isProbing = false
    var isRunningVulns = false
    var isRunningDoctor = false
    var isAdoptingVfoxReceipts = false
    var isSyncingCatalogs = false
    var lastUpdatedAt: Date?
    var recoverableErrorMessage: String?

    // MARK: - Aggregated Read-Only State

    var probeReport: EnvironmentProbeReport? {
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
    var sanitizedHomebrewProbeError: String?
    var proxyConfig: ProxyConfig?
    var installedFormulaCount = 0
    var installedCaskCount = 0
    var outdatedCount = 0
    var outdatedSummary: BrewOutdatedSummary?
    var catalogFormulaCount = 0
    var catalogCaskCount = 0
    var vfoxPluginCount = 0

    var vulnsReport: BrewVulnsReport? {
        didSet {
            recomputeVulnFindingItems()
        }
    }
    var vulnsUpdatedAt: Date?
    var fixableHighVulnItems: [OverviewVulnFindingItem] = []
    var osvScanReport: BrewSecurityScanReport? {
        didSet {
            recomputeOSVFindingItems()
        }
    }
    var osvFindingItems: [OverviewOSVFindingItem] = []
    var osvDegradedMessage: String?

    var brewDoctorReport: BrewDoctorReport? {
        didSet {
            recomputeBrewDoctorFindingItems()
        }
    }
    var brewDoctorUpdatedAt: Date?
    var brewDoctorFindingItems: [OverviewBrewDoctorFindingItem] = []

    var vfoxDoctorReport: VfoxDoctorReport? {
        didSet {
            recomputeVfoxDoctorFindingItems()
        }
    }
    var vfoxDoctorUpdatedAt: Date?
    var vfoxDoctorFindingItems: [OverviewVfoxDoctorFindingItem] = []

    var shellScan: ZshStartupChainScanResult? {
        didSet {
            recomputeShellConflictItems()
        }
    }
    var shellConflictItems: [OverviewShellConflictItem] = []

    var syncStates: [SyncStateRecord] = [] {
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
    var syncStatesBySource: [SyncSource: SyncStateRecord] = [:]
    var sanitizedSyncErrorsBySource: [SyncSource: String] = [:]

    // MARK: - Internal Wiring

    @ObservationIgnored internal weak var appState: AppShellState?
    @ObservationIgnored internal var eventTask: Task<Void, Never>?
    @ObservationIgnored internal var hasStarted = false
    @ObservationIgnored internal var needsRefresh = false
    @ObservationIgnored internal var loadGeneration: UInt64 = 0
    @ObservationIgnored internal var cleanupGeneration: UInt64 = 0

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
        if osvFindingItems.contains(where: { $0.status == .affected }) {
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

    func activate(with appState: AppShellState) async {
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
        osvScanReport = nil
        osvFindingItems = []
        osvDegradedMessage = nil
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

    internal func loadDashboard(forceLiveProbe: Bool) async {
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

    internal func publishSidebarBadges(to appState: AppShellState) {
        appState.updateSidebarBadges(
            outdatedBrewCount: outdatedCount,
            hasOverviewWarning: hasAnyDiagnosticWarning
        )
    }

    internal func loadCachedSnapshots(from appState: AppShellState) {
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

    internal func scanShellChain(from appState: AppShellState) {
        do {
            shellScan = try appState.shellConfigStore.scanStartupChain()
        } catch {
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
        }
    }

    internal func loadProxySummary(from appState: AppShellState) {
        proxyConfig = try? appState.proxySyncService.currentEffectiveProxyConfig()
    }

    internal func runLiveProbesAndOutdatedCheck(
        from appState: AppShellState,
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

}
