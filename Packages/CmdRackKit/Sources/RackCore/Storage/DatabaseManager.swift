import Darwin
public import Foundation
import GRDB
import Synchronization
import System

/// Manages CmdRack's isolated dual SQLite WAL databases (`state.db` and `catalog.db`).
///
/// - `state.db` stores durable user state under `Application Support/CmdRack/` using a strict
///   forward-only `DatabaseMigrator` (never erasing user data on mismatch).
/// - `catalog.db` stores rebuildable cache and FTS5 index data under `Caches/CmdRack/`, tracked
///   via `PRAGMA user_version`. Schema upgrades rebuild tables in-place inside a transaction so
///   the file inode remains stable for long-lived read-only CLI/MCP clients; unlinking only occurs
///   on genuine `SQLITE_CORRUPT` / `SQLITE_NOTADB` recovery.
public final class DatabaseManager: Sendable {
    public static let currentCatalogSchemaVersion: Int32 = 2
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

    public init(paths: AppPaths, readonly: Bool = false) throws(RackError) {
        self.paths = paths
        self.isReadOnly = readonly

        if readonly {
            let statePool = try Self.openExistingReadOnlyPool(
                at: paths.stateDBURL,
                label: "CmdRack.StateDB.RO"
            )
            let catalogPool: DatabasePool?
            do {
                let openedCatalog = try Self.openExistingReadOnlyPool(
                    at: paths.catalogDBURL,
                    label: "CmdRack.CatalogDB.RO"
                )
                if let openedCatalog {
                    let userVersion = try openedCatalog.read { db in
                        try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                    }
                    if userVersion == Self.currentCatalogSchemaVersion {
                        catalogPool = openedCatalog
                    } else {
                        try? openedCatalog.close()
                        catalogPool = nil
                    }
                } else {
                    catalogPool = nil
                }
            } catch let rackError as RackError {
                try? statePool?.close()
                throw rackError
            } catch {
                try? statePool?.close()
                throw .databaseError(
                    detail: "Failed to verify read-only catalog.db schema: \(error.localizedDescription)"
                )
            }
            self.pools = Mutex(PoolBox(statePool: statePool, catalogPool: catalogPool))
            return
        }

        try Self.ensureSecureDirectory(at: paths.appSupportDirURL, permissions: 0o700)
        try Self.ensureSecureDirectory(at: paths.cachesDirURL, permissions: 0o700)

        let openedStatePool = try Self.openAndMigrateStatePool(at: paths.stateDBURL)
        let openedCatalogPool: DatabasePool
        do {
            openedCatalogPool = try Self.openAndPrepareCatalogPool(at: paths.catalogDBURL)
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
                    try Self.rebuildCatalogSchema(in: db)
                }
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .databaseError(detail: "Failed to rebuild catalog schema: \(error.localizedDescription)")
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
            if isReadOnly {
                return nil
            }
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
            if isReadOnly {
                return nil
            }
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

    // MARK: - Pool Construction & Migrations

    private enum SynchronousMode: String, Sendable {
        case full = "FULL"
        case normal = "NORMAL"
    }

    private static func makeConfiguration(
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

    private static func openExistingReadOnlyPool(
        at url: URL,
        label: String
    ) throws(RackError) -> DatabasePool? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let config = makeConfiguration(readonly: true, label: label)
        do {
            return try DatabasePool(path: url.path, configuration: config)
        } catch {
            throw .databaseError(detail: "Failed to open read-only database at \(url.lastPathComponent): \(error)")
        }
    }

    private static func openAndMigrateStatePool(at url: URL) throws(RackError) -> DatabasePool {
        let config = makeConfiguration(readonly: false, label: "CmdRack.StateDB", synchronousMode: .full)
        let pool: DatabasePool
        do {
            pool = try DatabasePool(path: url.path, configuration: config)
        } catch {
            throw .databaseError(detail: "Failed to open state.db: \(error.localizedDescription)")
        }
        // GRDB's DatabasePool.init runs setUpWALMode() (PRAGMA synchronous = NORMAL) after
        // prepareDatabase; explicitly re-apply FULL on the writer connection for durable state.db.
        do {
            try pool.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA synchronous = FULL")
            }
        } catch {
            try? pool.close()
            throw .databaseError(detail: "Failed to configure state.db synchronous mode: \(error.localizedDescription)")
        }

        var migrator = DatabaseMigrator()
        migrator.eraseDatabaseOnSchemaChange = false
        migrator.registerMigration("v1_initial_state") { db in
            try db.execute(
                sql: """
                    CREATE TABLE app_preferences (
                        key TEXT PRIMARY KEY,
                        value_json TEXT NOT NULL,
                        updated_at REAL NOT NULL
                    );

                    CREATE TABLE launch_aliases (
                        id TEXT PRIMARY KEY,
                        alias TEXT NOT NULL UNIQUE,
                        target_path TEXT NOT NULL,
                        bundle_id TEXT,
                        cask_token TEXT,
                        origin TEXT NOT NULL CHECK (origin IN ('autoCask', 'manual')),
                        enabled INTEGER NOT NULL DEFAULT 1,
                        sync_terminal_func INTEGER NOT NULL DEFAULT 1,
                        created_at REAL NOT NULL,
                        updated_at REAL NOT NULL
                    );
                    CREATE INDEX idx_launch_aliases_cask_token ON launch_aliases(cask_token);

                    CREATE TABLE shell_entries (
                        id TEXT PRIMARY KEY,
                        kind TEXT NOT NULL CHECK (kind IN ('env', 'alias', 'presetInit')),
                        name TEXT NOT NULL,
                        value TEXT NOT NULL,
                        preset_id TEXT,
                        enabled INTEGER NOT NULL DEFAULT 1,
                        sort_order INTEGER NOT NULL DEFAULT 0,
                        UNIQUE(kind, name)
                    );

                    CREATE TABLE recent_projects (
                        path TEXT PRIMARY KEY,
                        last_opened_at REAL NOT NULL
                    );
                    """
            )
        }

        let migrateLockURL =
            url
            .deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".migrate.lock", isDirectory: false)
        do {
            try withExclusiveFileLock(at: migrateLockURL) { () throws(RackError) in
                do {
                    try migrator.migrate(pool)
                } catch {
                    throw .databaseError(detail: "Failed to migrate state.db: \(error.localizedDescription)")
                }
            }
        } catch {
            try? pool.close()
            throw error
        }

        return pool
    }

    private static func openAndPrepareCatalogPool(at url: URL) throws(RackError) -> DatabasePool {
        do {
            return try openCatalogPoolOnce(at: url)
        } catch let error as DatabaseError where isCorruptionError(error) {
            removeDatabaseFilesForCorruptionRecovery(at: url)
            do {
                return try openCatalogPoolOnce(at: url)
            } catch {
                throw .databaseError(
                    detail: "Failed to recover corrupted catalog.db: \(error.localizedDescription)"
                )
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .databaseError(detail: "Failed to open catalog.db: \(error.localizedDescription)")
        }
    }

    private static func openCatalogPoolOnce(at url: URL) throws -> DatabasePool {
        let config = makeConfiguration(readonly: false, label: "CmdRack.CatalogDB", synchronousMode: .normal)
        let pool = try DatabasePool(path: url.path, configuration: config)
        do {
            try pool.write { db in
                let userVersion = try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                if userVersion != currentCatalogSchemaVersion {
                    try rebuildCatalogSchema(in: db)
                } else {
                    let integrity = try String.fetchOne(db, sql: "PRAGMA quick_check(1)")
                    if integrity?.lowercased() != "ok" {
                        throw DatabaseError(
                            resultCode: .SQLITE_CORRUPT,
                            message: "catalog.db quick_check failed: \(integrity ?? "unknown")"
                        )
                    }
                }
            }
        } catch {
            try? pool.close()
            throw error
        }
        return pool
    }

    private static func rebuildCatalogSchema(in db: Database) throws {
        try db.execute(
            sql: """
                DROP TABLE IF EXISTS brew_catalog_fts;
                DROP TABLE IF EXISTS brew_catalog;
                DROP TABLE IF EXISTS installed_inventory;
                DROP TABLE IF EXISTS vfox_plugins_catalog;
                DROP TABLE IF EXISTS vfox_versions_cache;
                DROP TABLE IF EXISTS diagnostics_cache;
                DROP TABLE IF EXISTS sync_state;

                CREATE TABLE brew_catalog (
                    rowid_id INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    kind TEXT NOT NULL CHECK (kind IN ('formula', 'cask')),
                    token TEXT NOT NULL,
                    full_name TEXT NOT NULL,
                    display_name TEXT NOT NULL,
                    aliases_text TEXT NOT NULL DEFAULT '',
                    oldnames_text TEXT NOT NULL DEFAULT '',
                    desc TEXT NOT NULL DEFAULT '',
                    version TEXT NOT NULL DEFAULT '',
                    tap TEXT NOT NULL DEFAULT 'homebrew/core',
                    runtime_owner TEXT,
                    has_pkg_artifact INTEGER NOT NULL DEFAULT 0,
                    deprecated INTEGER NOT NULL DEFAULT 0,
                    disabled INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_brew_catalog_kind_token ON brew_catalog(kind, token);
                CREATE INDEX idx_brew_catalog_token_nocase ON brew_catalog(token COLLATE NOCASE);
                CREATE INDEX idx_brew_catalog_full_name_nocase ON brew_catalog(full_name COLLATE NOCASE);

                CREATE VIRTUAL TABLE brew_catalog_fts USING fts5(
                    token, display_name, aliases_text, oldnames_text, desc,
                    content='brew_catalog', content_rowid='rowid_id',
                    tokenize='unicode61', prefix='2 3'
                );
                INSERT INTO brew_catalog_fts(brew_catalog_fts, rank)
                    VALUES('rank', 'bm25(10.0, 5.0, 8.0, 6.0, 1.0)');

                CREATE TABLE installed_inventory (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL CHECK (kind IN ('formula', 'cask')),
                    token TEXT NOT NULL,
                    tap TEXT NOT NULL,
                    installed_version TEXT NOT NULL,
                    outdated INTEGER NOT NULL DEFAULT 0,
                    pinned INTEGER NOT NULL DEFAULT 0,
                    pinned_version TEXT,
                    installed_on_request INTEGER,
                    has_service INTEGER NOT NULL DEFAULT 0,
                    keg_only INTEGER NOT NULL DEFAULT 0,
                    auto_updates INTEGER NOT NULL DEFAULT 0,
                    app_paths_json TEXT NOT NULL DEFAULT '[]',
                    updated_at REAL NOT NULL
                );

                CREATE TABLE vfox_plugins_catalog (
                    name TEXT PRIMARY KEY,
                    description TEXT NOT NULL DEFAULT '',
                    homepage TEXT NOT NULL DEFAULT '',
                    manifest_url TEXT NOT NULL DEFAULT '',
                    registry_url TEXT NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE vfox_versions_cache (
                    cache_key TEXT PRIMARY KEY,
                    plugin_name TEXT NOT NULL,
                    versions_json TEXT NOT NULL,
                    fetched_at REAL NOT NULL,
                    ttl_seconds INTEGER NOT NULL DEFAULT 43200
                );

                CREATE TABLE diagnostics_cache (
                    source TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    ok INTEGER NOT NULL,
                    updated_at REAL NOT NULL
                );

                CREATE TABLE sync_state (
                    source TEXT PRIMARY KEY,
                    endpoint_url TEXT NOT NULL DEFAULT '',
                    etag TEXT,
                    last_ok_at REAL,
                    last_error TEXT,
                    duration_ms INTEGER,
                    record_count INTEGER NOT NULL DEFAULT 0,
                    schema_fallback_used INTEGER NOT NULL DEFAULT 0
                );

                PRAGMA user_version = \(currentCatalogSchemaVersion);
                """
        )
    }

    private static func isCorruptionError(_ error: DatabaseError) -> Bool {
        let code = error.extendedResultCode
        return ResultCode.SQLITE_CORRUPT ~= code || ResultCode.SQLITE_NOTADB ~= code
    }

    private static func removeDatabaseFilesForCorruptionRecovery(at url: URL) {
        let fileManager = FileManager.default
        let pathsToRemove = [
            url.path,
            url.path + "-wal",
            url.path + "-shm",
        ]
        for path in pathsToRemove where fileManager.fileExists(atPath: path) {
            try? fileManager.removeItem(atPath: path)
        }
    }

    private static func ensureSecureDirectory(at url: URL, permissions: UInt16) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: target)
        }
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true
            )
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(permissions, atPath: url.path)
    }

    internal static func withExclusiveFileLock<T>(
        at lockURL: URL,
        _ body: () throws(RackError) -> T
    ) throws(RackError) -> T {
        let status = UnsafeDarwinBridge.inspectPath(lockURL.path)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: lockURL.path)) ?? ""
            throw .configSymlinkDetected(path: lockURL.path, target: target)
        }

        let lockFD: FileDescriptor
        do {
            lockFD = try FileDescriptor.open(
                FilePath(lockURL.path),
                .readWrite,
                options: [
                    .create,
                    .noFollow,
                    .closeOnExec,
                    FileDescriptor.OpenOptions(rawValue: Darwin.O_EXLOCK),
                ],
                permissions: [.ownerReadWrite],
                retryOnInterrupt: true
            )
        } catch let errno as Errno where errno == .tooManySymbolicLinkLevels {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: lockURL.path)) ?? ""
            throw .configSymlinkDetected(path: lockURL.path, target: target)
        } catch {
            throw .ioError(path: lockURL.path, detail: error.localizedDescription)
        }
        defer { try? lockFD.close() }

        return try body()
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
                try self.withActiveCallbackTracking {
                    try operation(db)
                }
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
                try self.withActiveCallbackTracking {
                    try operation(db)
                }
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .databaseError(detail: error.localizedDescription)
        }
    }
}
