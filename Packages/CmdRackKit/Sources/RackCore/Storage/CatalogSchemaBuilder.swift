import Foundation
import GRDB

/// Opens, validates, rebuilds in-place (`v3`), and recovers the derived `catalog.db` SQLite WAL database.
/// In-place transactional rebuild preserves the file inode for concurrent read-only CLI/MCP clients.
enum CatalogSchemaBuilder {
    static let currentSchemaVersion: Int32 = 3

    static func openAndPrepareCatalogPool(at url: URL) throws(RackError) -> DatabasePool {
        let lockURL = url.deletingLastPathComponent()
            .appendingPathComponent("catalog.db.init.lock", isDirectory: false)
        return try AdvisoryFileLock.withExclusiveLock(at: lockURL) { () throws(RackError) in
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
    }

    private static func openCatalogPoolOnce(at url: URL) throws -> DatabasePool {
        let config = DatabaseManager.makeConfiguration(
            readonly: false,
            label: "CmdRack.CatalogDB",
            synchronousMode: .normal
        )
        let pool = try DatabasePool(path: url.path, configuration: config)
        do {
            try pool.write { db in
                let userVersion = try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                if userVersion != currentSchemaVersion {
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

    static func rebuildCatalogSchema(in db: Database) throws {
        try db.execute(
            sql: """
                DROP TRIGGER IF EXISTS brew_catalog_ai;
                DROP TRIGGER IF EXISTS brew_catalog_ad;
                DROP TRIGGER IF EXISTS brew_catalog_au;
                DROP TABLE IF EXISTS brew_catalog_fts;
                DROP TABLE IF EXISTS brew_catalog_detail;
                DROP TABLE IF EXISTS brew_catalog;
                DROP TABLE IF EXISTS installed_deps_edges;
                DROP TABLE IF EXISTS installed_inventory;
                DROP TABLE IF EXISTS brew_advisories;
                DROP TABLE IF EXISTS brew_executables;
                DROP TABLE IF EXISTS osv_advisories_cache;
                DROP TABLE IF EXISTS vfox_installed_sdks;
                DROP TABLE IF EXISTS environment_snapshot;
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
                    version_scheme INTEGER NOT NULL DEFAULT 0,
                    revision INTEGER NOT NULL DEFAULT 0,
                    tap TEXT NOT NULL DEFAULT 'homebrew/core',
                    runtime_owner TEXT,
                    has_pkg_artifact INTEGER NOT NULL DEFAULT 0,
                    has_service INTEGER NOT NULL DEFAULT 0,
                    keg_only INTEGER NOT NULL DEFAULT 0,
                    auto_updates INTEGER NOT NULL DEFAULT 0,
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

                CREATE TRIGGER brew_catalog_ai AFTER INSERT ON brew_catalog BEGIN
                    INSERT INTO brew_catalog_fts(
                        rowid, token, display_name, aliases_text, oldnames_text, desc
                    ) VALUES (
                        new.rowid_id, new.token, new.display_name,
                        new.aliases_text, new.oldnames_text, new.desc
                    );
                END;

                CREATE TRIGGER brew_catalog_ad AFTER DELETE ON brew_catalog BEGIN
                    INSERT INTO brew_catalog_fts(
                        brew_catalog_fts, rowid, token, display_name, aliases_text, oldnames_text, desc
                    ) VALUES (
                        'delete', old.rowid_id, old.token, old.display_name,
                        old.aliases_text, old.oldnames_text, old.desc
                    );
                END;

                CREATE TRIGGER brew_catalog_au AFTER UPDATE ON brew_catalog BEGIN
                    INSERT INTO brew_catalog_fts(
                        brew_catalog_fts, rowid, token, display_name, aliases_text, oldnames_text, desc
                    ) VALUES (
                        'delete', old.rowid_id, old.token, old.display_name,
                        old.aliases_text, old.oldnames_text, old.desc
                    );
                    INSERT INTO brew_catalog_fts(
                        rowid, token, display_name, aliases_text, oldnames_text, desc
                    ) VALUES (
                        new.rowid_id, new.token, new.display_name,
                        new.aliases_text, new.oldnames_text, new.desc
                    );
                END;

                CREATE TABLE brew_catalog_detail (
                    id TEXT PRIMARY KEY,
                    homepage TEXT,
                    license TEXT,
                    caveats TEXT,
                    keg_only_reason_json TEXT,
                    dependencies_json TEXT,
                    build_dependencies_json TEXT,
                    conflicts_json TEXT,
                    urls_json TEXT,
                    patches_resolves_json TEXT,
                    tap_git_head TEXT,
                    ruby_source_path TEXT,
                    ruby_source_sha256 TEXT,
                    service_meta_json TEXT,
                    cask_artifacts_json TEXT
                );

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

                CREATE TABLE installed_deps_edges (
                    parent_id TEXT NOT NULL,
                    dep_token TEXT NOT NULL,
                    dep_kind TEXT NOT NULL,
                    declared_directly INTEGER NOT NULL DEFAULT 1,
                    PRIMARY KEY (parent_id, dep_token, dep_kind)
                );
                CREATE INDEX idx_installed_deps_edges_dep ON installed_deps_edges(dep_kind, dep_token);

                CREATE TABLE brew_advisories (
                    formula_name TEXT NOT NULL,
                    vuln_id TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    PRIMARY KEY (formula_name, vuln_id)
                );

                CREATE TABLE brew_executables (
                    executable TEXT NOT NULL,
                    formula_token TEXT NOT NULL,
                    PRIMARY KEY (executable, formula_token)
                );

                CREATE TABLE osv_advisories_cache (
                    vuln_id TEXT PRIMARY KEY,
                    modified TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    fetched_at REAL NOT NULL
                );

                CREATE TABLE vfox_installed_sdks (
                    sdk TEXT NOT NULL,
                    version TEXT NOT NULL,
                    alias TEXT,
                    scope TEXT,
                    path TEXT NOT NULL,
                    PRIMARY KEY (sdk, version)
                );

                CREATE TABLE environment_snapshot (
                    key TEXT PRIMARY KEY,
                    fingerprint TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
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

                PRAGMA user_version = \(currentSchemaVersion);
                """
        )
    }

    private static func isCorruptionError(_ error: DatabaseError) -> Bool {
        let code = error.extendedResultCode
        return ResultCode.SQLITE_CORRUPT ~= code || ResultCode.SQLITE_NOTADB ~= code
    }

    private static func removeDatabaseFilesForCorruptionRecovery(at url: URL) {
        let fileManager = FileManager.default
        for path in [url.path, url.path + "-wal", url.path + "-shm"] where fileManager.fileExists(atPath: path) {
            try? fileManager.removeItem(atPath: path)
        }
    }
}
