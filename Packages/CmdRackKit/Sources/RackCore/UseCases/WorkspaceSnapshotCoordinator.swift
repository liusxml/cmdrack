public import Foundation

public struct WorkspaceOverviewSnapshot: Sendable, Equatable {
    public let installedFormulaCount: Int
    public let installedCaskCount: Int
    public let outdatedCount: Int
    public let catalogFormulaCount: Int
    public let catalogCaskCount: Int
    public let advisoryCount: Int
    public let vfoxPluginCount: Int
    public let vfoxInstalledSDKCount: Int
    public let syncStates: [SyncStateRecord]
    public let viewMode: UIViewMode
    public let onboardingCompleted: Bool
    public let capturedAt: Date

    public init(
        installedFormulaCount: Int, installedCaskCount: Int, outdatedCount: Int,
        catalogFormulaCount: Int, catalogCaskCount: Int, advisoryCount: Int,
        vfoxPluginCount: Int, vfoxInstalledSDKCount: Int, syncStates: [SyncStateRecord],
        viewMode: UIViewMode, onboardingCompleted: Bool, capturedAt: Date
    ) {
        self.installedFormulaCount = installedFormulaCount
        self.installedCaskCount = installedCaskCount
        self.outdatedCount = outdatedCount
        self.catalogFormulaCount = catalogFormulaCount
        self.catalogCaskCount = catalogCaskCount
        self.advisoryCount = advisoryCount
        self.vfoxPluginCount = vfoxPluginCount
        self.vfoxInstalledSDKCount = vfoxInstalledSDKCount
        self.syncStates = syncStates
        self.viewMode = viewMode
        self.onboardingCompleted = onboardingCompleted
        self.capturedAt = capturedAt
    }
}

/// Non-blocking snapshot aggregator over `catalog.db` v3 and `state.db` (`< 5 ms`, zero subprocesses).
public struct WorkspaceSnapshotCoordinator: Sendable {
    private let catalogStore: CatalogStore
    private let stateStore: StateStore
    private let nowProvider: @Sendable () -> Date

    public init(
        catalogStore: CatalogStore,
        stateStore: StateStore,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.catalogStore = catalogStore
        self.stateStore = stateStore
        self.nowProvider = nowProvider
    }

    public func captureSnapshot() throws(RackError) -> WorkspaceOverviewSnapshot {
        let formulae = try catalogStore.installedGraph.listInventory(kind: .formula)
        let casks = try catalogStore.installedGraph.listInventory(kind: .cask)
        let outdatedCount = formulae.count(where: \.outdated) + casks.count(where: \.outdated)
        return WorkspaceOverviewSnapshot(
            installedFormulaCount: formulae.count,
            installedCaskCount: casks.count,
            outdatedCount: outdatedCount,
            catalogFormulaCount: try catalogStore.brewCatalog.count(kind: .formula),
            catalogCaskCount: try catalogStore.brewCatalog.count(kind: .cask),
            advisoryCount: try catalogStore.brewAdvisories.count(),
            vfoxPluginCount: try catalogStore.vfoxSnapshots.listPlugins().count,
            vfoxInstalledSDKCount: try catalogStore.vfoxSnapshots.listInstalledSDKs().count,
            syncStates: try catalogStore.syncStates.list(),
            viewMode: try stateStore.uiViewMode(),
            onboardingCompleted: try stateStore.isOnboardingCompleted(),
            capturedAt: nowProvider()
        )
    }
}
