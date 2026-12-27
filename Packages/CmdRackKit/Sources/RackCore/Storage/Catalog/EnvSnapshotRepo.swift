import Foundation
import GRDB

public struct EnvSnapshotRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    // MARK: - Environment Snapshots (v3)

    public func upsertSnapshot(_ record: EnvironmentSnapshotRecord) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO environment_snapshot (key, fingerprint, payload_json, updated_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET
                        fingerprint = excluded.fingerprint,
                        payload_json = excluded.payload_json,
                        updated_at = excluded.updated_at
                    """,
                arguments: [record.key, record.fingerprint, record.payloadJSON, record.updatedAt.timeIntervalSince1970]
            )
        }
    }

    public func snapshot(forKey key: String) throws(RackError) -> EnvironmentSnapshotRecord? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: "SELECT key, fingerprint, payload_json, updated_at FROM environment_snapshot WHERE key = ?",
                    arguments: [key]
                )
            else { return nil }
            return EnvironmentSnapshotRecord(
                key: row["key"],
                fingerprint: row["fingerprint"],
                payloadJSON: row["payload_json"],
                updatedAt: Date(timeIntervalSince1970: row["updated_at"])
            )
        } ?? nil
    }

    public func deleteSnapshot(forKey key: String) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM environment_snapshot WHERE key = ?", arguments: [key])
        }
    }

    // MARK: - Diagnostics Cache

    public func upsertDiagnostic(_ snapshot: DiagnosticSnapshot) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO diagnostics_cache (source, payload_json, ok, updated_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(source) DO UPDATE SET
                        payload_json = excluded.payload_json,
                        ok = excluded.ok,
                        updated_at = excluded.updated_at
                    """,
                arguments: [
                    snapshot.source.rawValue, snapshot.payloadJSON,
                    snapshot.ok ? 1 : 0, snapshot.updatedAt.timeIntervalSince1970,
                ]
            )
        }
    }

    public func diagnostic(for source: DiagnosticSource) throws(RackError) -> DiagnosticSnapshot? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: "SELECT source, payload_json, ok, updated_at FROM diagnostics_cache WHERE source = ?",
                    arguments: [source.rawValue]
                )
            else { return nil }
            return try Self.decodeDiagnostic(from: row)
        } ?? nil
    }

    public func listDiagnostics() throws(RackError) -> [DiagnosticSnapshot] {
        try databaseManager.readCatalog { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT source, payload_json, ok, updated_at FROM diagnostics_cache ORDER BY source ASC"
            )
            return try rows.map(Self.decodeDiagnostic)
        } ?? []
    }

    private static func decodeDiagnostic(from row: Row) throws -> DiagnosticSnapshot {
        let sourceRaw: String = row["source"]
        guard let source = DiagnosticSource(rawValue: sourceRaw) else {
            throw RackError.databaseError(detail: "Unknown diagnostic source '\(sourceRaw)'.")
        }
        return DiagnosticSnapshot(
            source: source,
            payloadJSON: row["payload_json"],
            ok: (row["ok"] as Int) != 0,
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }
}
