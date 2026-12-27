import Foundation
import GRDB
import Synchronization

/// Forward-only schema migrator for `state.db` (v1 -> v2) with transactional import
/// and post-commit cleanup of legacy `vfox` JSON metadata files.
enum StateDatabaseMigrator {
    static let v1MigrationID = "v1_initial_state"
    static let v2MigrationID = "v2_provenance_and_pending"
    static let legacyCustomPluginsFilename = "vfox_custom_plugins.json"
    static let legacyPendingGlobalFilename = "vfox_pending_global.json"

    static func openAndMigrateStatePool(paths: AppPaths) throws(RackError) -> DatabasePool {
        let url = paths.stateDBURL
        let migrateLockURL =
            url
            .deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".migrate.lock", isDirectory: false)

        // Hold the migration lock across pool initialization so concurrent fresh opens never race
        // on SQLite's initial `PRAGMA journal_mode = WAL` exclusive lock.
        return try AdvisoryFileLock.withExclusiveLock(at: migrateLockURL) { () throws(RackError) -> DatabasePool in
            let config = DatabaseManager.makeConfiguration(
                readonly: false, label: "CmdRack.StateDB", synchronousMode: .full)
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
                throw .databaseError(
                    detail: "Failed to configure state.db synchronous mode: \(error.localizedDescription)")
            }

            var pendingClose: DatabasePool? = pool
            defer {
                if let pendingClose { closeQuietly(pendingClose) }
            }
            try migrateLocked(pool: pool, paths: paths)
            pendingClose = nil
            return pool
        }
    }

    static func migrate(
        pool: DatabasePool,
        paths: AppPaths,
        migrateLockURL: URL,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws(RackError) {
        try AdvisoryFileLock.withExclusiveLock(at: migrateLockURL) { () throws(RackError) in
            try migrateLocked(pool: pool, paths: paths, now: now)
        }
    }

    private static func migrateLocked(
        pool: DatabasePool,
        paths: AppPaths,
        now: @escaping @Sendable () -> Date = Date.init
    ) throws(RackError) {
        let filesToRemoveAfterCommit = Mutex<[URL]>([])
        var migrator = DatabaseMigrator()
        migrator.eraseDatabaseOnSchemaChange = false

        migrator.registerMigration(v1MigrationID) { db in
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

        migrator.registerMigration(v2MigrationID) { db in
            try db.execute(
                sql: """
                    CREATE TABLE vfox_plugin_provenance (
                        plugin_name TEXT PRIMARY KEY COLLATE NOCASE,
                        source_kind TEXT NOT NULL CHECK (source_kind IN ('official', 'custom')),
                        source_url TEXT,
                        trusted_tree_sha256 TEXT,
                        verified_at REAL NOT NULL
                    );

                    CREATE TABLE vfox_pending_global (
                        plugin_name TEXT PRIMARY KEY COLLATE NOCASE,
                        version TEXT NOT NULL,
                        updated_at REAL NOT NULL
                    );
                    """
            )

            let timestamp = now().timeIntervalSince1970
            let imported = try importLegacyVfoxMetadata(in: db, paths: paths, timestamp: timestamp)
            filesToRemoveAfterCommit.withLock { $0.append(contentsOf: imported) }
        }

        do {
            try migrator.migrate(pool)
        } catch {
            throw .databaseError(detail: "Failed to migrate state.db: \(error.localizedDescription)")
        }

        // Remove imported legacy JSON files strictly after the migration transaction commits.
        let committedFiles = filesToRemoveAfterCommit.withLock { $0 }
        for fileURL in committedFiles {
            removeLegacyFileIfRegular(at: fileURL)
        }
    }

    private static func importLegacyVfoxMetadata(
        in db: Database,
        paths: AppPaths,
        timestamp: Double
    ) throws -> [URL] {
        // Live VfoxService stores legacy files in cachesDirURL; also check appSupportDirURL in case
        // older layouts placed them alongside state.db. Process cachesDirURL last so live state wins.
        let searchDirs = [paths.appSupportDirURL, paths.cachesDirURL]
        var importedURLs: [URL] = []

        for dirURL in searchDirs {
            let customURL = dirURL.appendingPathComponent(legacyCustomPluginsFilename, isDirectory: false)
            if let plugins = readLegacyJSON([String].self, from: customURL) {
                for rawPlugin in plugins {
                    let normalized = rawPlugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !normalized.isEmpty else { continue }
                    try db.execute(
                        sql: """
                            INSERT OR IGNORE INTO vfox_plugin_provenance (
                                plugin_name, source_kind, source_url, trusted_tree_sha256, verified_at
                            )
                            VALUES (?, 'custom', NULL, NULL, ?)
                            """,
                        arguments: [normalized, timestamp]
                    )
                }
                importedURLs.append(customURL)
            }

            let pendingURL = dirURL.appendingPathComponent(legacyPendingGlobalFilename, isDirectory: false)
            if let pendingMap = readLegacyJSON([String: String].self, from: pendingURL) {
                for (rawPlugin, rawVersion) in pendingMap {
                    let plugin = rawPlugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !plugin.isEmpty, !version.isEmpty else { continue }
                    try db.execute(
                        sql: """
                            INSERT INTO vfox_pending_global (plugin_name, version, updated_at)
                            VALUES (?, ?, ?)
                            ON CONFLICT(plugin_name) DO UPDATE SET
                                version = excluded.version,
                                updated_at = excluded.updated_at
                            """,
                        arguments: [plugin, version, timestamp]
                    )
                }
                importedURLs.append(pendingURL)
            }
        }

        return importedURLs
    }

    private static func readLegacyJSON<T: Decodable>(_ type: T.Type, from fileURL: URL) -> T? {
        let status = UnsafeDarwinBridge.inspectPath(fileURL.path)
        guard status.exists, !status.isSymlink, let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func closeQuietly(_ pool: DatabasePool) {
        try? pool.close()
    }

    private static func removeLegacyFileIfRegular(at fileURL: URL) {
        let status = UnsafeDarwinBridge.inspectPath(fileURL.path)
        guard status.exists, !status.isSymlink else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }
}
