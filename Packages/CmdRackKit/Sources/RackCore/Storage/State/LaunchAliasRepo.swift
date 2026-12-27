import Foundation
import GRDB

public struct LaunchAliasRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func list(origin: LaunchAliasOrigin? = nil, enabledOnly: Bool = false) throws(RackError) -> [LaunchAlias] {
        try databaseManager.readState { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let origin {
                clauses.append("origin = ?")
                arguments.append(origin.rawValue)
            }
            if enabledOnly {
                clauses.append("enabled = 1")
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, alias, target_path, bundle_id, cask_token, origin,
                           enabled, sync_terminal_func, created_at, updated_at
                    FROM launch_aliases
                    \(whereSQL)
                    ORDER BY alias COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(arguments)
            )
            return try rows.map(Self.decode)
        } ?? []
    }

    public func find(named alias: String) throws(RackError) -> LaunchAlias? {
        try databaseManager.readState { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, alias, target_path, bundle_id, cask_token, origin,
                               enabled, sync_terminal_func, created_at, updated_at
                        FROM launch_aliases
                        WHERE alias = ?
                        """,
                    arguments: [alias]
                )
            else { return nil }
            return try Self.decode(from: row)
        } ?? nil
    }

    public func find(forCaskToken caskToken: String) throws(RackError) -> [LaunchAlias] {
        try databaseManager.readState { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, alias, target_path, bundle_id, cask_token, origin,
                           enabled, sync_terminal_func, created_at, updated_at
                    FROM launch_aliases
                    WHERE cask_token = ?
                    ORDER BY alias COLLATE NOCASE ASC
                    """,
                arguments: [caskToken]
            )
            return try rows.map(Self.decode)
        } ?? []
    }

    public func upsert(_ record: LaunchAlias) throws(RackError) {
        try databaseManager.writeState { db in
            try Self.executeUpsert(record, in: db)
        }
    }

    public func delete(id: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM launch_aliases WHERE id = ?", arguments: [id])
        }
    }

    public func deleteAutoCask(forCaskToken caskToken: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(
                sql: "DELETE FROM launch_aliases WHERE cask_token = ? AND origin = ?",
                arguments: [caskToken, LaunchAliasOrigin.autoCask.rawValue]
            )
        }
    }

    /// Replaces all `autoCask` launch aliases atomically while preserving every `manual` entry.
    public func replaceAutoCask(_ aliases: [LaunchAlias]) throws(RackError) {
        for alias in aliases where alias.origin != .autoCask {
            throw .databaseError(
                detail: "replaceAutoCaskAliases requires origin 'autoCask' (got '\(alias.origin.rawValue)')."
            )
        }
        try databaseManager.writeState { db in
            let protectedIDs = Set(
                try String.fetchAll(
                    db,
                    sql: "SELECT id FROM launch_aliases WHERE origin != ?",
                    arguments: [LaunchAliasOrigin.autoCask.rawValue]
                )
            )
            for record in aliases where protectedIDs.contains(record.id) {
                throw RackError.databaseError(
                    detail: "Cannot overwrite non-autoCask launch alias with colliding id '\(record.id)'."
                )
            }
            try db.execute(
                sql: "DELETE FROM launch_aliases WHERE origin = ?",
                arguments: [LaunchAliasOrigin.autoCask.rawValue]
            )
            for record in aliases {
                try Self.executeUpsert(record, in: db)
            }
        }
    }

    private static func executeUpsert(_ record: LaunchAlias, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO launch_aliases (
                    id, alias, target_path, bundle_id, cask_token, origin,
                    enabled, sync_terminal_func, created_at, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    alias = excluded.alias,
                    target_path = excluded.target_path,
                    bundle_id = excluded.bundle_id,
                    cask_token = excluded.cask_token,
                    origin = excluded.origin,
                    enabled = excluded.enabled,
                    sync_terminal_func = excluded.sync_terminal_func,
                    created_at = excluded.created_at,
                    updated_at = excluded.updated_at
                """,
            arguments: [
                record.id,
                record.alias,
                record.targetPath,
                record.bundleID,
                record.caskToken,
                record.origin.rawValue,
                record.enabled ? 1 : 0,
                record.syncTerminalFunc ? 1 : 0,
                record.createdAt.timeIntervalSince1970,
                record.updatedAt.timeIntervalSince1970,
            ]
        )
    }

    private static func decode(from row: Row) throws -> LaunchAlias {
        let originRaw: String = row["origin"]
        guard let origin = LaunchAliasOrigin(rawValue: originRaw) else {
            throw RackError.databaseError(detail: "Unknown launch_aliases origin '\(originRaw)'.")
        }
        return LaunchAlias(
            id: row["id"],
            alias: row["alias"],
            targetPath: row["target_path"],
            bundleID: row["bundle_id"],
            caskToken: row["cask_token"],
            origin: origin,
            enabled: (row["enabled"] as Int) != 0,
            syncTerminalFunc: (row["sync_terminal_func"] as Int) != 0,
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }
}
