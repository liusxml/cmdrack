import Foundation
import GRDB

public struct BrewAdvisoryRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func replaceAll(_ records: [BrewAdvisoryRecord]) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM brew_advisories")
            let stmt = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO brew_advisories (formula_name, vuln_id, payload_json)
                    VALUES (?, ?, ?)
                    """
            )
            for record in records {
                try stmt.execute(arguments: [record.formulaName, record.vulnID, record.payloadJSON])
            }
        }
    }

    public func upsert(_ record: BrewAdvisoryRecord) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO brew_advisories (formula_name, vuln_id, payload_json)
                    VALUES (?, ?, ?)
                    """,
                arguments: [record.formulaName, record.vulnID, record.payloadJSON]
            )
        }
    }

    public func advisories(forFormula formulaName: String) throws(RackError) -> [BrewAdvisoryRecord] {
        try databaseManager.readCatalog { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT formula_name, vuln_id, payload_json
                    FROM brew_advisories
                    WHERE formula_name = ?
                    ORDER BY vuln_id ASC
                    """,
                arguments: [formulaName]
            )
            return rows.map {
                BrewAdvisoryRecord(
                    formulaName: $0["formula_name"],
                    vulnID: $0["vuln_id"],
                    payloadJSON: $0["payload_json"]
                )
            }
        } ?? []
    }

    public func count() throws(RackError) -> Int {
        try databaseManager.readCatalog { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM brew_advisories") ?? 0
        } ?? 0
    }
}
