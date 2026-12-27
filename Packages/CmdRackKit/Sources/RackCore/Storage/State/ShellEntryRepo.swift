import Foundation
import GRDB

public struct ShellEntryRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func list(kind: ShellEntryKind? = nil, enabledOnly: Bool = false) throws(RackError) -> [ShellEntry] {
        try databaseManager.readState { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let kind {
                clauses.append("kind = ?")
                arguments.append(kind.rawValue)
            }
            if enabledOnly {
                clauses.append("enabled = 1")
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, kind, name, value, preset_id, enabled, sort_order
                    FROM shell_entries
                    \(whereSQL)
                    ORDER BY sort_order ASC, name COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(arguments)
            )
            return try rows.map(Self.decode)
        } ?? []
    }

    public func upsert(_ entry: ShellEntry) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(
                sql: """
                    INSERT INTO shell_entries (id, kind, name, value, preset_id, enabled, sort_order)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        kind = excluded.kind,
                        name = excluded.name,
                        value = excluded.value,
                        preset_id = excluded.preset_id,
                        enabled = excluded.enabled,
                        sort_order = excluded.sort_order
                    """,
                arguments: [
                    entry.id,
                    entry.kind.rawValue,
                    entry.name,
                    entry.value,
                    entry.presetID,
                    entry.enabled ? 1 : 0,
                    entry.sortOrder,
                ]
            )
        }
    }

    public func delete(id: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM shell_entries WHERE id = ?", arguments: [id])
        }
    }

    public func updateOrder(_ orderedIDs: [String]) throws(RackError) {
        try databaseManager.writeState { db in
            let statement = try db.makeStatement(sql: "UPDATE shell_entries SET sort_order = ? WHERE id = ?")
            for (index, id) in orderedIDs.enumerated() {
                try statement.execute(arguments: [index, id])
            }
        }
    }

    private static func decode(from row: Row) throws -> ShellEntry {
        let kindRaw: String = row["kind"]
        guard let kind = ShellEntryKind(rawValue: kindRaw) else {
            throw RackError.databaseError(detail: "Unknown shell_entries kind '\(kindRaw)'.")
        }
        return ShellEntry(
            id: row["id"],
            kind: kind,
            name: row["name"],
            value: row["value"],
            presetID: row["preset_id"],
            enabled: (row["enabled"] as Int) != 0,
            sortOrder: row["sort_order"]
        )
    }
}
