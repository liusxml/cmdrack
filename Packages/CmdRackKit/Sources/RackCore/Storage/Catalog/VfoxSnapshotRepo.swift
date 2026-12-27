public import Foundation
import GRDB

public struct VfoxSnapshotRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    // MARK: - Plugins Catalog

    public func replacePlugins(_ records: [VfoxPluginRecord]) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM vfox_plugins_catalog")
            let stmt = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO vfox_plugins_catalog (
                        name, description, homepage, manifest_url, registry_url, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?)
                    """
            )
            for rec in records {
                try stmt.execute(arguments: [
                    rec.name, rec.description, rec.homepage, rec.manifestURL,
                    rec.registryURL, rec.updatedAt.timeIntervalSince1970,
                ])
            }
        }
    }

    public func listPlugins(query: String? = nil) throws(RackError) -> [VfoxPluginRecord] {
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return try databaseManager.readCatalog { db in
            let rows: [Row]
            if trimmed.isEmpty {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT name, description, homepage, manifest_url, registry_url, updated_at
                        FROM vfox_plugins_catalog ORDER BY name COLLATE NOCASE ASC
                        """
                )
            } else {
                let pattern = "%" + BrewCatalogSearchSupport.escapeLikePattern(trimmed) + "%"
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT name, description, homepage, manifest_url, registry_url, updated_at
                        FROM vfox_plugins_catalog
                        WHERE name LIKE ? ESCAPE '\\' OR description LIKE ? ESCAPE '\\'
                        ORDER BY CASE WHEN name = ? COLLATE NOCASE THEN 0 ELSE 1 END, name COLLATE NOCASE ASC
                        """,
                    arguments: [pattern, pattern, trimmed]
                )
            }
            return rows.map(Self.decodePlugin)
        } ?? []
    }

    public func plugin(named name: String) throws(RackError) -> VfoxPluginRecord? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT name, description, homepage, manifest_url, registry_url, updated_at
                        FROM vfox_plugins_catalog WHERE LOWER(name) = LOWER(?)
                        ORDER BY CASE WHEN name = ? THEN 0 ELSE 1 END, name ASC LIMIT 1
                        """,
                    arguments: [name, name]
                )
            else { return nil }
            return Self.decodePlugin(from: row)
        } ?? nil
    }

    public func pluginLookupSnapshot(named name: String) throws(RackError) -> CatalogStore.VfoxPluginLookupSnapshot {
        try databaseManager.readCatalog { db in
            if let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT name, description, homepage, manifest_url, registry_url, updated_at
                    FROM vfox_plugins_catalog WHERE LOWER(name) = LOWER(?)
                    ORDER BY CASE WHEN name = ? THEN 0 ELSE 1 END, name ASC LIMIT 1
                    """,
                arguments: [name, name]
            ) {
                return CatalogStore.VfoxPluginLookupSnapshot(
                    plugin: Self.decodePlugin(from: row), isCatalogEmpty: false)
            }
            let hasAny =
                (try Int.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM vfox_plugins_catalog LIMIT 1)") ?? 0) != 0
            return CatalogStore.VfoxPluginLookupSnapshot(plugin: nil, isCatalogEmpty: !hasAny)
        } ?? CatalogStore.VfoxPluginLookupSnapshot(plugin: nil, isCatalogEmpty: true)
    }

    // MARK: - Versions Cache (12 h TTL)

    public func upsertVersionsCache(_ record: VfoxVersionsCacheRecord) throws(RackError) {
        let versionsJSON: String
        do {
            versionsJSON = String(decoding: try JSONEncoder().encode(record.versions), as: UTF8.self)
        } catch {
            throw .jsonDecodeFailed(source: "vfox_versions_cache", detail: error.localizedDescription)
        }
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO vfox_versions_cache (
                        cache_key, plugin_name, versions_json, fetched_at, ttl_seconds
                    ) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(cache_key) DO UPDATE SET
                        plugin_name = excluded.plugin_name, versions_json = excluded.versions_json,
                        fetched_at = excluded.fetched_at, ttl_seconds = excluded.ttl_seconds
                    """,
                arguments: [
                    record.cacheKey, record.pluginName, versionsJSON,
                    record.fetchedAt.timeIntervalSince1970, record.ttlSeconds,
                ]
            )
        }
    }

    public func versionsCache(
        forKey cacheKey: String,
        requireFresh: Bool = false,
        at referenceDate: Date = Date()
    ) throws(RackError) -> VfoxVersionsCacheRecord? {
        let fetched: VfoxVersionsCacheRecord? =
            try databaseManager.readCatalog { db in
                guard
                    let row = try Row.fetchOne(
                        db,
                        sql:
                            "SELECT cache_key, plugin_name, versions_json, fetched_at, ttl_seconds FROM vfox_versions_cache WHERE cache_key = ?",
                        arguments: [cacheKey]
                    )
                else { return nil }
                let versionsJSON: String = row["versions_json"]
                let versions: [VfoxAvailableVersionDTO]
                do {
                    versions = try JSONDecoder().decode([VfoxAvailableVersionDTO].self, from: Data(versionsJSON.utf8))
                } catch {
                    throw RackError.jsonDecodeFailed(
                        source: "vfox_versions_cache[\(cacheKey)]", detail: error.localizedDescription
                    )
                }
                return VfoxVersionsCacheRecord(
                    cacheKey: row["cache_key"],
                    pluginName: row["plugin_name"],
                    versions: versions,
                    fetchedAt: Date(timeIntervalSince1970: row["fetched_at"]),
                    ttlSeconds: row["ttl_seconds"]
                )
            } ?? nil
        guard let fetched else { return nil }
        return (requireFresh && !fetched.isFresh(at: referenceDate)) ? nil : fetched
    }

    public func deleteVersionsCache(forPlugin pluginName: String) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM vfox_versions_cache WHERE plugin_name = ?", arguments: [pluginName])
        }
    }

    // MARK: - Installed SDKs Snapshot (v3)

    public func replaceInstalledSDKs(_ records: [VfoxInstalledSDKRecord]) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM vfox_installed_sdks")
            let stmt = try db.makeStatement(
                sql:
                    "INSERT OR REPLACE INTO vfox_installed_sdks (sdk, version, alias, scope, path) VALUES (?, ?, ?, ?, ?)"
            )
            for rec in records { try stmt.execute(arguments: [rec.sdk, rec.version, rec.alias, rec.scope, rec.path]) }
        }
    }

    public func listInstalledSDKs(sdk: String? = nil) throws(RackError) -> [VfoxInstalledSDKRecord] {
        try databaseManager.readCatalog { db in
            let rows: [Row]
            if let sdk {
                rows = try Row.fetchAll(
                    db,
                    sql:
                        "SELECT sdk, version, alias, scope, path FROM vfox_installed_sdks WHERE sdk = ? ORDER BY version ASC",
                    arguments: [sdk]
                )
            } else {
                rows = try Row.fetchAll(
                    db,
                    sql:
                        "SELECT sdk, version, alias, scope, path FROM vfox_installed_sdks ORDER BY sdk ASC, version ASC"
                )
            }
            return rows.map {
                VfoxInstalledSDKRecord(
                    sdk: $0["sdk"], version: $0["version"], alias: $0["alias"],
                    scope: $0["scope"], path: $0["path"]
                )
            }
        } ?? []
    }

    private static func decodePlugin(from row: Row) -> VfoxPluginRecord {
        VfoxPluginRecord(
            name: row["name"], description: row["description"], homepage: row["homepage"],
            manifestURL: row["manifest_url"], registryURL: row["registry_url"],
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }
}
