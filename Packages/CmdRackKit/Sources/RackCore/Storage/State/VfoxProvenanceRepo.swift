import Foundation
import GRDB

/// `state.db` v2 repository managing `vfox_plugin_provenance` and `vfox_pending_global`
/// with case-insensitive (`COLLATE NOCASE`) plugin name keys.
public struct VfoxProvenanceRepo: VfoxProvenanceStoring, Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func record(for pluginName: String) throws(RackError) -> VfoxPluginProvenanceRecord? {
        let key = Self.normalized(pluginName)
        guard !key.isEmpty else { return nil }
        return try databaseManager.readState { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT plugin_name, source_kind, source_url, trusted_tree_sha256, verified_at
                        FROM vfox_plugin_provenance
                        WHERE plugin_name = ?
                        """,
                    arguments: [key]
                )
            else { return nil }
            return try Self.decodeProvenance(from: row)
        } ?? nil
    }

    public func upsert(_ record: VfoxPluginProvenanceRecord) throws(RackError) {
        let key = Self.normalized(record.pluginName)
        guard !key.isEmpty else { return }
        try databaseManager.writeState { db in
            try db.execute(
                sql: """
                    INSERT INTO vfox_plugin_provenance (
                        plugin_name, source_kind, source_url, trusted_tree_sha256, verified_at
                    )
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(plugin_name) DO UPDATE SET
                        source_kind = excluded.source_kind,
                        source_url = excluded.source_url,
                        trusted_tree_sha256 = excluded.trusted_tree_sha256,
                        verified_at = excluded.verified_at
                    """,
                arguments: [
                    key,
                    record.sourceKind.rawValue,
                    record.sourceURL,
                    record.trustedTreeSHA256,
                    record.verifiedAt.timeIntervalSince1970,
                ]
            )
        }
    }

    public func delete(pluginName: String) throws(RackError) {
        let key = Self.normalized(pluginName)
        guard !key.isEmpty else { return }
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM vfox_plugin_provenance WHERE plugin_name = ?", arguments: [key])
        }
    }

    public func allRecords() throws(RackError) -> [VfoxPluginProvenanceRecord] {
        try databaseManager.readState { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT plugin_name, source_kind, source_url, trusted_tree_sha256, verified_at
                    FROM vfox_plugin_provenance
                    ORDER BY plugin_name COLLATE NOCASE ASC
                    """
            )
            return try rows.map(Self.decodeProvenance)
        } ?? []
    }

    // MARK: - Pending Global SDK Selections

    public func pendingGlobal(for pluginName: String) throws(RackError) -> VfoxPendingGlobalRecord? {
        let key = Self.normalized(pluginName)
        guard !key.isEmpty else { return nil }
        return try databaseManager.readState { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT plugin_name, version, updated_at
                        FROM vfox_pending_global
                        WHERE plugin_name = ?
                        """,
                    arguments: [key]
                )
            else { return nil }
            return VfoxPendingGlobalRecord(
                pluginName: row["plugin_name"],
                version: row["version"],
                updatedAt: Date(timeIntervalSince1970: row["updated_at"])
            )
        } ?? nil
    }

    public func setPendingGlobal(_ record: VfoxPendingGlobalRecord) throws(RackError) {
        let key = Self.normalized(record.pluginName)
        guard !key.isEmpty else { return }
        try databaseManager.writeState { db in
            try db.execute(
                sql: """
                    INSERT INTO vfox_pending_global (plugin_name, version, updated_at)
                    VALUES (?, ?, ?)
                    ON CONFLICT(plugin_name) DO UPDATE SET
                        version = excluded.version,
                        updated_at = excluded.updated_at
                    """,
                arguments: [key, record.version, record.updatedAt.timeIntervalSince1970]
            )
        }
    }

    public func clearPendingGlobal(for pluginName: String) throws(RackError) {
        let key = Self.normalized(pluginName)
        guard !key.isEmpty else { return }
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM vfox_pending_global WHERE plugin_name = ?", arguments: [key])
        }
    }

    public func allPendingGlobals() throws(RackError) -> [VfoxPendingGlobalRecord] {
        try databaseManager.readState { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT plugin_name, version, updated_at
                    FROM vfox_pending_global
                    ORDER BY plugin_name COLLATE NOCASE ASC
                    """
            )
            return rows.map { row in
                VfoxPendingGlobalRecord(
                    pluginName: row["plugin_name"],
                    version: row["version"],
                    updatedAt: Date(timeIntervalSince1970: row["updated_at"])
                )
            }
        } ?? []
    }

    private static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func decodeProvenance(from row: Row) throws -> VfoxPluginProvenanceRecord {
        let kindRaw: String = row["source_kind"]
        guard let sourceKind = VfoxPluginSourceKind(rawValue: kindRaw) else {
            throw RackError.databaseError(detail: "Unknown vfox_plugin_provenance source_kind '\(kindRaw)'.")
        }
        return VfoxPluginProvenanceRecord(
            pluginName: row["plugin_name"],
            sourceKind: sourceKind,
            sourceURL: row["source_url"],
            trustedTreeSHA256: row["trusted_tree_sha256"],
            verifiedAt: Date(timeIntervalSince1970: row["verified_at"])
        )
    }
}
