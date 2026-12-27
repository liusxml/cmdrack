import Foundation
import GRDB

public struct OSVCacheRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func upsert(_ record: OSVCacheRecord) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO osv_advisories_cache (vuln_id, modified, payload_json, fetched_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(vuln_id) DO UPDATE SET
                        modified = excluded.modified,
                        payload_json = excluded.payload_json,
                        fetched_at = excluded.fetched_at
                    """,
                arguments: [record.vulnID, record.modified, record.payloadJSON, record.fetchedAt.timeIntervalSince1970]
            )
        }
    }

    public func record(forVulnID vulnID: String) throws(RackError) -> OSVCacheRecord? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql:
                        "SELECT vuln_id, modified, payload_json, fetched_at FROM osv_advisories_cache WHERE vuln_id = ?",
                    arguments: [vulnID]
                )
            else { return nil }
            return OSVCacheRecord(
                vulnID: row["vuln_id"],
                modified: row["modified"],
                payloadJSON: row["payload_json"],
                fetchedAt: Date(timeIntervalSince1970: row["fetched_at"])
            )
        } ?? nil
    }

    public func delete(vulnID: String) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM osv_advisories_cache WHERE vuln_id = ?", arguments: [vulnID])
        }
    }
}
