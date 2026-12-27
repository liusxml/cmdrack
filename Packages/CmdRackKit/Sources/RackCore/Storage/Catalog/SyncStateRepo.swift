import Foundation
import GRDB

public struct SyncStateRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func upsert(_ record: SyncStateRecord) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO sync_state (
                        source, endpoint_url, etag, last_ok_at, last_error,
                        duration_ms, record_count, schema_fallback_used
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(source) DO UPDATE SET
                        endpoint_url = excluded.endpoint_url, etag = excluded.etag,
                        last_ok_at = excluded.last_ok_at, last_error = excluded.last_error,
                        duration_ms = excluded.duration_ms, record_count = excluded.record_count,
                        schema_fallback_used = excluded.schema_fallback_used
                    """,
                arguments: [
                    record.source.rawValue, record.endpointURL, record.etag,
                    record.lastOKAt?.timeIntervalSince1970, record.lastError,
                    record.durationMS, record.recordCount, record.schemaFallbackUsed ? 1 : 0,
                ]
            )
        }
    }

    public func state(for source: SyncSource) throws(RackError) -> SyncStateRecord? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT source, endpoint_url, etag, last_ok_at, last_error,
                               duration_ms, record_count, schema_fallback_used
                        FROM sync_state WHERE source = ?
                        """,
                    arguments: [source.rawValue]
                )
            else { return nil }
            return try Self.decode(from: row)
        } ?? nil
    }

    public func list() throws(RackError) -> [SyncStateRecord] {
        try databaseManager.readCatalog { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT source, endpoint_url, etag, last_ok_at, last_error,
                           duration_ms, record_count, schema_fallback_used
                    FROM sync_state ORDER BY source ASC
                    """
            )
            return try rows.map(Self.decode)
        } ?? []
    }

    private static func decode(from row: Row) throws -> SyncStateRecord {
        let sourceRaw: String = row["source"]
        guard let source = SyncSource(rawValue: sourceRaw) else {
            throw RackError.databaseError(detail: "Unknown sync source '\(sourceRaw)'.")
        }
        return SyncStateRecord(
            source: source,
            endpointURL: row["endpoint_url"],
            etag: row["etag"],
            lastOKAt: (row["last_ok_at"] as Double?).map { Date(timeIntervalSince1970: $0) },
            lastError: row["last_error"],
            durationMS: row["duration_ms"],
            recordCount: row["record_count"],
            schemaFallbackUsed: (row["schema_fallback_used"] as Int) != 0
        )
    }
}
