public import Foundation
import GRDB
import Synchronization

/// Manages CmdRack's isolated dual SQLite WAL databases (`state.db` and `catalog.db`).
///
/// - `state.db` stores durable user state under `Application Support/CmdRack/` using a strict
///   forward-only `DatabaseMigrator` (never erasing user data on mismatch).
/// - `catalog.db` stores rebuildable cache and FTS5 index data under `Caches/CmdRack/`, tracked
///   via `PRAGMA user_version`. Schema upgrades rebuild tables in-place inside a transaction so
///   the file inode remains stable for long-lived read-only CLI/MCP clients; unlinking only occurs
///   on genuine `SQLITE_CORRUPT` / `SQLITE_NOTADB` recovery.
public final class DatabaseManager: Sendable {
    public static let currentCatalogSchemaVersion: Int32 = CatalogSchemaBuilder.currentSchemaVersion
    public static let busyTimeoutSeconds: TimeInterval = 5.0

    public let paths: AppPaths
    public let isReadOnly: Bool

    private struct PoolBox: Sendable {
        var statePool: DatabasePool?
        var catalogPool: DatabasePool?
    }

    private let pools: Mutex<PoolBox>
    private let closeLock = NSLock()
    private let callbackDepthKey = "com.chonkybird.cmdrack.DatabaseManager.callbackDepth.\(UUID().uuidString)"

    internal var statePool: DatabasePool? {
        pools.withLock { $0.statePool }
    }

    internal var catalogPool: DatabasePool? {
        pools.withLock { $0.catalogPool }
    }

    public var isStateReady: Bool {
        statePool != nil
    }

    public var isCatalogReady: Bool {
        catalogPool != nil
    }

    internal init(paths: AppPaths, readonlyStatePool: DatabasePool?, readonlyCatalogPool: DatabasePool?) {
        self.paths = paths
        self.isReadOnly = true
        self.pools = Mutex(PoolBox(statePool: readonlyStatePool, catalogPool: readonlyCatalogPool))
    }

    public init(paths: AppPaths, readonly: Bool = false) throws(RackError) {
        self.paths = paths
        self.isReadOnly = readonly

        if readonly {
            let statePool = try Self.openExistingReadOnlyPool(at: paths.stateDBURL, label: "CmdRack.StateDB.RO")
            let catalogPool = Self.openExistingReadOnlyCatalogPoolGracefully(at: paths.catalogDBURL)
            self.pools = Mutex(PoolBox(statePool: statePool, catalogPool: catalogPool))
            return
        }

        try Self.ensureSecureDirectory(at: paths.appSupportDirURL, permissions: 0o700)
        try Self.ensureSecureDirectory(at: paths.cachesDirURL, permissions: 0o700)

        let openedStatePool = try StateDatabaseMigrator.openAndMigrateStatePool(paths: paths)
        let openedCatalogPool: DatabasePool
        do {
            openedCatalogPool = try CatalogSchemaBuilder.openAndPrepareCatalogPool(at: paths.catalogDBURL)
        } catch {
            try? openedStatePool.close()
            throw error
        }

        self.pools = Mutex(PoolBox(statePool: openedStatePool, catalogPool: openedCatalogPool))
    }

    /// Rebuilds all `catalog.db` tables and FTS5 index in-place inside a single transaction,
    /// preserving the file inode for concurrent read-only CLI/MCP clients.
    public func rebuildCatalogSchemaInPlace() throws(RackError) {
        guard !isReadOnly else {
            throw .databaseError(detail: "Cannot rebuild catalog schema on a read-only database manager.")
        }
        guard let pool = catalogPool else {
            throw .databaseError(detail: "Catalog database is closed.")
        }
        do {
            try pool.write { db in
                try self.withActiveCallbackTracking {
                    try CatalogSchemaBuilder.rebuildCatalogSchema(in: db)
                }
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .databaseError(detail: "Failed to rebuild catalog schema: \(error.localizedDescription)")
        }
    }

    /// Runs `PRAGMA wal_checkpoint(TRUNCATE)` outside any transaction on both open read-write pools,
    /// failing when SQLite reports `busy != 0`.
    internal func checkpointWALTruncate() throws(RackError) {
        guard !isReadOnly else {
            throw .databaseError(detail: "Cannot checkpoint WAL on a read-only database manager.")
        }
        let current = pools.withLock { $0 }
        do {
            if let statePool = current.statePool {
                try statePool.writeWithoutTransaction { db in
                    try Self.runWALCheckpointAndVerifyNotBusy(in: db, label: "state.db")
                }
            }
            if let catalogPool = current.catalogPool {
                try catalogPool.writeWithoutTransaction { db in
                    try Self.runWALCheckpointAndVerifyNotBusy(in: db, label: "catalog.db")
                }
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .databaseError(detail: "Failed to truncate WAL checkpoint: \(error.localizedDescription)")
        }
    }

    private static func runWALCheckpointAndVerifyNotBusy(in db: Database, label: String) throws {
        guard let row = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") else {
            return
        }
        let busy: Int = row[0]
        if busy != 0 {
            let logFrames: Int = row[1]
            let checkpointed: Int = row[2]
            throw RackError.databaseError(
                detail:
                    "WAL checkpoint busy for \(label) (busy=\(busy), log=\(logFrames), checkpointed=\(checkpointed))."
            )
        }
    }

    /// Closes all active SQLite connection pools cleanly (idempotent and serialized across callers).
    /// Throws `RackError.databaseError` if called reentrantly from inside an active database callback.
    public func closeAll() throws(RackError) {
        guard !hasActiveCallbackOnCurrentThread else {
            throw .databaseError(
                detail: "Cannot close DatabaseManager reentrantly from inside an active database callback."
            )
        }

        closeLock.lock()
        defer { closeLock.unlock() }

        let taken = pools.withLock { box -> PoolBox in
            let current = box
            box.statePool = nil
            box.catalogPool = nil
            return current
        }

        var errors: [String] = []
        if let statePool = taken.statePool {
            do {
                try statePool.close()
            } catch {
                errors.append("state.db: \(error.localizedDescription)")
            }
        }
        if let catalogPool = taken.catalogPool {
            do {
                try catalogPool.close()
            } catch {
                errors.append("catalog.db: \(error.localizedDescription)")
            }
        }

        if !errors.isEmpty {
            throw .databaseError(detail: "Failed to close database pools: \(errors.joined(separator: "; "))")
        }
    }

    // MARK: - Internal Access Helpers

    internal func readState<T>(_ operation: (Database) throws -> T) throws(RackError) -> T? {
        guard let pool = statePool else {
            if isReadOnly { return nil }
            throw .databaseError(detail: "State database is closed.")
        }
        return try executeRead(on: pool, operation)
    }

    internal func writeState<T>(_ operation: (Database) throws -> T) throws(RackError) -> T {
        guard !isReadOnly else {
            throw .databaseError(detail: "Cannot write to state database in read-only mode.")
        }
        guard let pool = statePool else {
            throw .databaseError(detail: "State database is closed.")
        }
        return try executeWrite(on: pool, operation)
    }

    internal func readCatalog<T>(_ operation: (Database) throws -> T) throws(RackError) -> T? {
        guard let pool = catalogPool else {
            if isReadOnly { return nil }
            throw .databaseError(detail: "Catalog database is closed.")
        }
        return try executeRead(on: pool, operation)
    }

    internal func writeCatalog<T>(_ operation: (Database) throws -> T) throws(RackError) -> T {
        guard !isReadOnly else {
            throw .databaseError(detail: "Cannot write to catalog database in read-only mode.")
        }
        guard let pool = catalogPool else {
            throw .databaseError(detail: "Catalog database is closed.")
        }
        return try executeWrite(on: pool, operation)
    }

    // MARK: - Shared Pool Configuration & File Locking

    internal enum SynchronousMode: String, Sendable {
        case full = "FULL"
        case normal = "NORMAL"
    }

    internal static func makeConfiguration(
        readonly: Bool,
        label: String,
        synchronousMode: SynchronousMode? = nil
    ) -> Configuration {
        var config = Configuration()
        config.readonly = readonly
        config.label = label
        config.busyMode = .timeout(busyTimeoutSeconds)
        if !readonly {
            let syncPRAGMA = synchronousMode?.rawValue ?? SynchronousMode.normal.rawValue
            config.prepareDatabase { db in
                if !db.configuration.readonly {
                    try db.execute(sql: "PRAGMA synchronous = \(syncPRAGMA)")
                    try UnsafeDarwinBridge.enablePersistWAL(on: db)
                }
            }
        }
        return config
    }

    private static func openExistingReadOnlyCatalogPoolGracefully(at url: URL) -> DatabasePool? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let config = makeConfiguration(readonly: true, label: "CmdRack.CatalogDB.RO")
        guard let openedCatalog = try? DatabasePool(path: url.path, configuration: config) else {
            return nil
        }
        do {
            let journalMode = try openedCatalog.read { db in
                try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
            }
            guard journalMode.lowercased() == "wal" else {
                try? openedCatalog.close()
                return nil
            }
            let userVersion = try openedCatalog.read { db in
                try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            guard userVersion == currentCatalogSchemaVersion else {
                try? openedCatalog.close()
                return nil
            }
            return openedCatalog
        } catch {
            try? openedCatalog.close()
            return nil
        }
    }

    private static func openExistingReadOnlyPool(
        at url: URL,
        label: String
    ) throws(RackError) -> DatabasePool? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let config = makeConfiguration(readonly: true, label: label)
        do {
            return try DatabasePool(path: url.path, configuration: config)
        } catch {
            throw .databaseError(detail: "Failed to open read-only database at \(url.lastPathComponent): \(error)")
        }
    }

    private static func ensureSecureDirectory(at url: URL, permissions: UInt16) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: target)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(permissions, atPath: url.path)
    }

    private var hasActiveCallbackOnCurrentThread: Bool {
        ((Thread.current.threadDictionary[callbackDepthKey] as? Int) ?? 0) > 0
    }

    private func withActiveCallbackTracking<T>(_ body: () throws -> T) rethrows -> T {
        let dict = Thread.current.threadDictionary
        let previous = (dict[callbackDepthKey] as? Int) ?? 0
        dict[callbackDepthKey] = previous + 1
        defer {
            if previous == 0 {
                dict.removeObject(forKey: callbackDepthKey)
            } else {
                dict[callbackDepthKey] = previous
            }
        }
        return try body()
    }

    private func executeRead<T>(
        on pool: DatabasePool,
        _ operation: (Database) throws -> T
    ) throws(RackError) -> T {
        do {
            return try pool.read { db in
                try self.withActiveCallbackTracking { try operation(db) }
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .databaseError(detail: error.localizedDescription)
        }
    }

    private func executeWrite<T>(
        on pool: DatabasePool,
        _ operation: (Database) throws -> T
    ) throws(RackError) -> T {
        do {
            return try pool.write { db in
                try self.withActiveCallbackTracking { try operation(db) }
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .databaseError(detail: error.localizedDescription)
        }
    }
}
