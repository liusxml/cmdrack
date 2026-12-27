public import Foundation

/// Status filter applied in SQL before `LIMIT` during `CatalogStore.search(...)`.
public enum CatalogStatusFilter: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case all
    case installedOnly
    case outdatedOnly
}

/// Thin Strangler facade over `catalog.db` v3 repositories preserving legacy `CatalogStore` APIs.
public struct CatalogStore: Sendable {
    public static let defaultBatchSize = BrewCatalogRepo.defaultBatchSize

    public struct VfoxPluginLookupSnapshot: Sendable, Equatable {
        public let plugin: VfoxPluginRecord?
        public let isCatalogEmpty: Bool

        public init(plugin: VfoxPluginRecord?, isCatalogEmpty: Bool) {
            self.plugin = plugin
            self.isCatalogEmpty = isCatalogEmpty
        }
    }

    public let brewCatalog: BrewCatalogRepo
    public let brewAdvisories: BrewAdvisoryRepo
    public let installedGraph: InstalledGraphRepo
    public let osvCache: OSVCacheRepo
    public let vfoxSnapshots: VfoxSnapshotRepo
    public let envSnapshots: EnvSnapshotRepo
    public let syncStates: SyncStateRepo

    public init(databaseManager: DatabaseManager) {
        self.brewCatalog = BrewCatalogRepo(databaseManager: databaseManager)
        self.brewAdvisories = BrewAdvisoryRepo(databaseManager: databaseManager)
        self.installedGraph = InstalledGraphRepo(databaseManager: databaseManager)
        self.osvCache = OSVCacheRepo(databaseManager: databaseManager)
        self.vfoxSnapshots = VfoxSnapshotRepo(databaseManager: databaseManager)
        self.envSnapshots = EnvSnapshotRepo(databaseManager: databaseManager)
        self.syncStates = SyncStateRepo(databaseManager: databaseManager)
    }

    // MARK: - Brew Catalog

    @discardableResult
    public func replaceBrewCatalog(
        kind: PackageKind,
        records: [BrewCatalogRecord],
        batchSize: Int = CatalogStore.defaultBatchSize
    ) throws(RackError) -> Int {
        try brewCatalog.replace(kind: kind, records: records, batchSize: batchSize)
    }

    @discardableResult
    public func replaceBrewCatalogInBatches(
        kind: PackageKind,
        batchSize: Int = CatalogStore.defaultBatchSize,
        produce: (_ consumeChunk: ([BrewCatalogRecord]) throws -> Void) throws -> Void
    ) throws(RackError) -> Int {
        try brewCatalog.replaceInBatches(kind: kind, batchSize: batchSize, produce: produce)
    }

    public func catalogRecord(kind: PackageKind, token: String, tap: String? = nil) throws(RackError)
        -> BrewCatalogRecord?
    {
        try brewCatalog.record(kind: kind, token: token, tap: tap)
    }

    public func catalogCount(kind: PackageKind? = nil) throws(RackError) -> Int {
        try brewCatalog.count(kind: kind)
    }

    public static func makeFTS5MatchExpression(for rawQuery: String) -> String? {
        BrewCatalogSearchSupport.makeFTS5MatchExpression(for: rawQuery)
    }

    public func search(
        query: String,
        kind: PackageKind? = nil,
        statusFilter: CatalogStatusFilter = .all,
        limit: Int = 20
    ) throws(RackError) -> [BrewSearchResult] {
        try brewCatalog.search(query: query, kind: kind, statusFilter: statusFilter, limit: limit)
    }

    // MARK: - Installed Inventory

    public func replaceInstalledInventory(_ records: [InstalledInventoryRecord], kind: PackageKind? = nil)
        throws(RackError)
    {
        try installedGraph.replaceInventory(records, kind: kind)
    }

    public func listInstalledInventory(
        kind: PackageKind? = nil,
        outdatedOnly: Bool = false
    ) throws(RackError) -> [InstalledInventoryRecord] {
        try installedGraph.listInventory(kind: kind, outdatedOnly: outdatedOnly)
    }

    public func listInstalledWithCatalogMetadata(
        kind: PackageKind? = nil,
        outdatedOnly: Bool = false
    ) throws(RackError) -> [BrewSearchResult] {
        try installedGraph.listWithCatalogMetadata(kind: kind, outdatedOnly: outdatedOnly)
    }

    public func installedRecord(
        kind: PackageKind,
        token: String,
        tap: String? = nil
    ) throws(RackError) -> InstalledInventoryRecord? {
        try installedGraph.installedRecord(kind: kind, token: token, tap: tap)
    }

    // MARK: - vfox Plugins & Versions Cache

    public func replaceVfoxPlugins(_ records: [VfoxPluginRecord]) throws(RackError) {
        try vfoxSnapshots.replacePlugins(records)
    }

    public func listVfoxPlugins(query: String? = nil) throws(RackError) -> [VfoxPluginRecord] {
        try vfoxSnapshots.listPlugins(query: query)
    }

    public func vfoxPlugin(named name: String) throws(RackError) -> VfoxPluginRecord? {
        try vfoxSnapshots.plugin(named: name)
    }

    public func vfoxPluginLookupSnapshot(named name: String) throws(RackError) -> VfoxPluginLookupSnapshot {
        try vfoxSnapshots.pluginLookupSnapshot(named: name)
    }

    public func upsertVfoxVersionsCache(_ record: VfoxVersionsCacheRecord) throws(RackError) {
        try vfoxSnapshots.upsertVersionsCache(record)
    }

    public func vfoxVersionsCache(
        forKey cacheKey: String,
        requireFresh: Bool = false,
        at referenceDate: Date = Date()
    ) throws(RackError) -> VfoxVersionsCacheRecord? {
        try vfoxSnapshots.versionsCache(forKey: cacheKey, requireFresh: requireFresh, at: referenceDate)
    }

    public func deleteVfoxVersionsCache(forPlugin pluginName: String) throws(RackError) {
        try vfoxSnapshots.deleteVersionsCache(forPlugin: pluginName)
    }

    // MARK: - Diagnostics & Sync State

    public func upsertDiagnosticSnapshot(_ snapshot: DiagnosticSnapshot) throws(RackError) {
        try envSnapshots.upsertDiagnostic(snapshot)
    }

    public func diagnosticSnapshot(for source: DiagnosticSource) throws(RackError) -> DiagnosticSnapshot? {
        try envSnapshots.diagnostic(for: source)
    }

    public func listDiagnosticSnapshots() throws(RackError) -> [DiagnosticSnapshot] {
        try envSnapshots.listDiagnostics()
    }

    public func upsertSyncState(_ record: SyncStateRecord) throws(RackError) {
        try syncStates.upsert(record)
    }

    public func syncState(for source: SyncSource) throws(RackError) -> SyncStateRecord? {
        try syncStates.state(for: source)
    }

    public func listSyncStates() throws(RackError) -> [SyncStateRecord] {
        try syncStates.list()
    }

    internal static func containsExactToken(_ foldedQuery: String, in fieldText: String) -> Bool {
        BrewCatalogSearchSupport.containsExactToken(foldedQuery, in: fieldText)
    }
}
