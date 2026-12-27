public import Foundation
import GRDB
import Synchronization

/// Joint `lstat(2)` fingerprint spanning both the SQLite main DB file and its `-wal` sibling.
/// Detects in-place WAL updates before checkpoint as well as unlink/recreate swaps (`< 5 µs`).
public struct JointWALFingerprint: Sendable, Equatable {
    public let mainDeviceID: UInt64
    public let mainInode: UInt64
    public let mainMtimeNS: Int64
    public let walInode: UInt64?
    public let walMtimeNS: Int64?
    public let walSize: UInt64?

    public init(
        mainDeviceID: UInt64,
        mainInode: UInt64,
        mainMtimeNS: Int64,
        walInode: UInt64? = nil,
        walMtimeNS: Int64? = nil,
        walSize: UInt64? = nil
    ) {
        self.mainDeviceID = mainDeviceID
        self.mainInode = mainInode
        self.mainMtimeNS = mainMtimeNS
        self.walInode = walInode
        self.walMtimeNS = walMtimeNS
        self.walSize = walSize
    }
}

/// Read-only dual-WAL SQLite pool manager for `cmdrack` CLI and MCP server.
/// Enforces `maximumReaderCount = 2`, holds zero long-lived `DatabaseSnapshot`s, and checks
/// joint main+`-wal` `lstat` fingerprints on every read so schema rebuilds and database resets
/// hot-reconnect automatically without ever dropping into stale views.
public final class ReadOnlyPoolManager: Sendable {
    public static let maximumReaderCount = 2

    public let paths: AppPaths

    private struct PoolEntry: Sendable {
        let fingerprint: JointWALFingerprint
        let pool: DatabasePool
    }

    private struct Box: Sendable {
        var state: PoolEntry?
        var catalog: PoolEntry?
        var reopenCount = 0
    }

    private let box = Mutex(Box())

    public init(paths: AppPaths) {
        self.paths = paths
    }

    public static func jointFingerprint(for databaseURL: URL) -> JointWALFingerprint? {
        guard let main = UnsafeDarwinBridge.fileFingerprint(databaseURL.path) else {
            return nil
        }
        let wal = UnsafeDarwinBridge.fileFingerprint(databaseURL.path + "-wal")
        return JointWALFingerprint(
            mainDeviceID: main.deviceID,
            mainInode: main.inode,
            mainMtimeNS: main.mtimeNS,
            walInode: wal?.inode,
            walMtimeNS: wal?.mtimeNS,
            walSize: wal?.size
        )
    }

    public var reopenCount: Int {
        box.withLock { $0.reopenCount }
    }

    public var isCatalogReady: Bool {
        (try? resolveCatalogPool()) != nil
    }

    public var isStateReady: Bool {
        (try? resolveStatePool()) != nil
    }

    public func currentCatalogFingerprint() -> JointWALFingerprint? {
        box.withLock { $0.catalog?.fingerprint }
    }

    public func currentStateFingerprint() -> JointWALFingerprint? {
        box.withLock { $0.state?.fingerprint }
    }

    /// Refreshes both read-only pools if either main DB or `-wal` changed, then executes `body`
    /// with scoped `CatalogStore`, `StateStore`, `catalogReady`, and `stateReady` handles.
    public func withStores<T>(
        _ body: (_ catalogStore: CatalogStore, _ stateStore: StateStore, _ catalogReady: Bool, _ stateReady: Bool)
            throws(RackError) -> T
    ) throws(RackError) -> T {
        let statePool = try resolveStatePool()
        let catalogPool = try resolveCatalogPool()
        let dbManager = DatabaseManager(
            paths: paths,
            readonlyStatePool: statePool,
            readonlyCatalogPool: catalogPool
        )
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let stateStore = StateStore(databaseManager: dbManager)
        return try body(catalogStore, stateStore, catalogPool != nil, statePool != nil)
    }

    /// Explicitly refreshes and closes any cached read-only pools.
    public func closeAll() {
        let drained = box.withLock { state -> (DatabasePool?, DatabasePool?) in
            let pair = (state.state?.pool, state.catalog?.pool)
            state.state = nil
            state.catalog = nil
            return pair
        }
        try? drained.0?.close()
        try? drained.1?.close()
    }

    // MARK: - Private Hot-Reconnect Resolution

    private func resolveStatePool() throws(RackError) -> DatabasePool? {
        let targetURL = paths.stateDBURL
        guard let fingerprint = Self.jointFingerprint(for: targetURL) else {
            box.withLock { $0.state = nil }
            return nil
        }
        if let existing = box.withLock({ $0.state }), existing.fingerprint == fingerprint {
            return existing.pool
        }
        let opened = try Self.openReadOnlyPool(at: targetURL, label: "CmdRack.StateDB.RO.PoolMgr")
        box.withLock { state in
            state.state = PoolEntry(fingerprint: fingerprint, pool: opened)
            state.reopenCount += 1
        }
        return opened
    }

    private func resolveCatalogPool() throws(RackError) -> DatabasePool? {
        let targetURL = paths.catalogDBURL
        guard let fingerprint = Self.jointFingerprint(for: targetURL) else {
            box.withLock { $0.catalog = nil }
            return nil
        }
        if let existing = box.withLock({ $0.catalog }), existing.fingerprint == fingerprint {
            return existing.pool
        }
        let opened = try Self.openReadOnlyPool(at: targetURL, label: "CmdRack.CatalogDB.RO.PoolMgr")
        let userVersion: Int32
        do {
            userVersion = try opened.read { db in
                try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
        } catch {
            try? opened.close()
            throw .databaseError(
                detail: "Failed to verify read-only catalog.db schema: \(error.localizedDescription)"
            )
        }
        guard userVersion == DatabaseManager.currentCatalogSchemaVersion else {
            try? opened.close()
            box.withLock { $0.catalog = nil }
            return nil
        }
        box.withLock { state in
            state.catalog = PoolEntry(fingerprint: fingerprint, pool: opened)
            state.reopenCount += 1
        }
        return opened
    }

    private static func openReadOnlyPool(at url: URL, label: String) throws(RackError) -> DatabasePool {
        var config = Configuration()
        config.readonly = true
        config.label = label
        config.maximumReaderCount = maximumReaderCount
        config.busyMode = .timeout(DatabaseManager.busyTimeoutSeconds)
        do {
            return try DatabasePool(path: url.path, configuration: config)
        } catch {
            throw .databaseError(
                detail: "Failed to open read-only database at \(url.lastPathComponent): \(error)"
            )
        }
    }
}
