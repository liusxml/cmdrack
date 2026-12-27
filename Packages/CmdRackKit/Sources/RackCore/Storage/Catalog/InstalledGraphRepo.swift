import Foundation
import GRDB

/// Repository over `installed_inventory` and `installed_deps_edges`, providing
/// `leaves`, `leaves -r`, `leaves -p` (orphaned deps), and reverse dependent queries.
public struct InstalledGraphRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func replaceInventory(_ records: [InstalledInventoryRecord], kind: PackageKind? = nil) throws(RackError) {
        let encodedAppPaths = try Self.validateAndEncodeInventory(records, kind: kind)
        try databaseManager.writeCatalog { db in
            try Self.writeInventory(records, encodedAppPaths: encodedAppPaths, kind: kind, in: db)
        }
    }

    /// Atomically replaces installed inventory and dependency edges in a single SQLite transaction.
    public func replaceInventoryAndEdges(
        _ records: [InstalledInventoryRecord],
        edges: [InstalledDepEdge],
        kind: PackageKind? = nil
    ) throws(RackError) {
        let encodedAppPaths = try Self.validateAndEncodeInventory(records, kind: kind)
        try databaseManager.writeCatalog { db in
            try Self.writeInventory(records, encodedAppPaths: encodedAppPaths, kind: kind, in: db)
            if let kind {
                try db.execute(
                    sql: "DELETE FROM installed_deps_edges WHERE parent_id LIKE ?",
                    arguments: ["\(kind.rawValue):%"]
                )
            } else {
                try db.execute(sql: "DELETE FROM installed_deps_edges")
            }
            try Self.writeEdges(edges, in: db)
        }
    }

    private static func validateAndEncodeInventory(
        _ records: [InstalledInventoryRecord],
        kind: PackageKind?
    ) throws(RackError) -> [String] {
        if let kind {
            for record in records where record.kind != kind {
                throw .databaseError(
                    detail:
                        "Installed record '\(record.id)' has kind '\(record.kind.rawValue)', expected '\(kind.rawValue)'."
                )
            }
        }
        let encoder = JSONEncoder()
        do {
            return try records.map { String(decoding: try encoder.encode($0.appPaths), as: UTF8.self) }
        } catch {
            throw .jsonDecodeFailed(source: "installed_inventory.app_paths_json", detail: error.localizedDescription)
        }
    }

    private static func writeInventory(
        _ records: [InstalledInventoryRecord],
        encodedAppPaths: [String],
        kind: PackageKind?,
        in db: Database
    ) throws {
        if let kind {
            try db.execute(sql: "DELETE FROM installed_inventory WHERE kind = ?", arguments: [kind.rawValue])
        } else {
            try db.execute(sql: "DELETE FROM installed_inventory")
        }
        let stmt = try db.makeStatement(
            sql: """
                INSERT OR REPLACE INTO installed_inventory (
                    id, kind, token, tap, installed_version, outdated,
                    pinned, pinned_version, installed_on_request,
                    has_service, keg_only, auto_updates, app_paths_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """
        )
        for (record, json) in zip(records, encodedAppPaths) {
            try stmt.execute(arguments: [
                record.id, record.kind.rawValue, record.token, record.tap, record.installedVersion,
                record.outdated ? 1 : 0, record.pinned ? 1 : 0, record.pinnedVersion,
                record.installedOnRequest.map { $0 ? 1 : 0 }, record.hasService ? 1 : 0,
                record.kegOnly ? 1 : 0, record.autoUpdates ? 1 : 0, json, record.updatedAt.timeIntervalSince1970,
            ])
        }
    }

    public func listInventory(
        kind: PackageKind? = nil,
        outdatedOnly: Bool = false
    ) throws(RackError) -> [InstalledInventoryRecord] {
        try databaseManager.readCatalog { db in
            var clauses: [String] = []
            var args: [any DatabaseValueConvertible] = []
            if let kind {
                clauses.append("kind = ?")
                args.append(kind.rawValue)
            }
            if outdatedOnly { clauses.append("outdated = 1") }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, kind, token, tap, installed_version, outdated,
                        pinned, pinned_version, installed_on_request,
                        has_service, keg_only, auto_updates, app_paths_json, updated_at
                    FROM installed_inventory \(whereSQL)
                    ORDER BY token COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(args)
            )
            return try rows.map(Self.decodeInventory)
        } ?? []
    }

    public func listWithCatalogMetadata(
        kind: PackageKind? = nil,
        outdatedOnly: Bool = false
    ) throws(RackError) -> [BrewSearchResult] {
        try databaseManager.readCatalog { db in
            var clauses: [String] = []
            var args: [any DatabaseValueConvertible] = []
            if let kind {
                clauses.append("i.kind = ?")
                args.append(kind.rawValue)
            }
            if outdatedOnly { clauses.append("i.outdated = 1") }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT \(BrewCatalogSearchSupport.prefixedCatalogColumnsSQL),
                        i.kind AS inv_kind, i.token AS inv_token, i.tap AS inv_tap,
                        i.installed_version, i.outdated, i.pinned, i.pinned_version,
                        i.installed_on_request, i.has_service, i.keg_only, i.auto_updates
                    FROM installed_inventory i
                    LEFT JOIN brew_catalog c ON c.id = i.id
                    \(whereSQL)
                    ORDER BY i.token COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(args)
            )
            return rows.map { row in
                let installedVersion: String = row[22]
                let record: BrewCatalogRecord
                if (row[0] as String?) != nil {
                    record = BrewCatalogSearchSupport.decodeCatalogRecord(from: row)
                } else {
                    let itemKind: PackageKind = (row[19] as String) == PackageKind.cask.rawValue ? .cask : .formula
                    let token: String = row[20]
                    record = BrewCatalogRecord(
                        kind: itemKind,
                        token: token,
                        version: installedVersion,
                        tap: row[21],
                        runtimeOwner: itemKind == .formula
                            ? RuntimeOwnershipClassifier.runtimeOwnerTag(forFormulaToken: token) : nil
                    )
                }
                return BrewSearchResult(
                    record: record,
                    installedVersion: installedVersion,
                    outdated: (row[23] as Int) != 0,
                    pinned: (row[24] as Int) != 0,
                    pinnedVersion: row[25],
                    installedOnRequest: (row[26] as Int?).map { $0 != 0 },
                    hasService: (row[27] as Int) != 0,
                    kegOnly: (row[28] as Int) != 0,
                    autoUpdates: (row[29] as Int) != 0,
                    rankTier: 0,
                    score: 0
                )
            }
        } ?? []
    }

    public func installedRecord(
        kind: PackageKind,
        token: String,
        tap: String? = nil
    ) throws(RackError) -> InstalledInventoryRecord? {
        try databaseManager.readCatalog { db in
            let row: Row?
            if tap != nil || token.contains("/") {
                let id = BrewPackageID.canonical(kind: kind, token: token, tap: tap)
                row = try Row.fetchOne(
                    db, sql: "SELECT * FROM installed_inventory WHERE id = ?", arguments: [id]
                )
            } else {
                let defaultID = BrewPackageID.canonical(kind: kind, token: token)
                row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT * FROM installed_inventory
                        WHERE kind = ? AND token = ? COLLATE NOCASE
                        ORDER BY CASE WHEN id = ? THEN 0 ELSE 1 END, id ASC LIMIT 1
                        """,
                    arguments: [kind.rawValue, token, defaultID]
                )
            }
            return try row.map(Self.decodeInventory)
        } ?? nil
    }

    // MARK: - Dependency Edges & Graph Queries

    public func replaceEdges(_ edges: [InstalledDepEdge], forParentID parentID: String? = nil) throws(RackError) {
        try databaseManager.writeCatalog { db in
            if let parentID {
                try db.execute(sql: "DELETE FROM installed_deps_edges WHERE parent_id = ?", arguments: [parentID])
            } else {
                try db.execute(sql: "DELETE FROM installed_deps_edges")
            }
            try Self.writeEdges(edges, in: db)
        }
    }

    private static func writeEdges(_ edges: [InstalledDepEdge], in db: Database) throws {
        let stmt = try db.makeStatement(
            sql: """
                INSERT OR REPLACE INTO installed_deps_edges (
                    parent_id, dep_token, dep_kind, declared_directly
                ) VALUES (?, ?, ?, ?)
                """
        )
        for edge in edges {
            try stmt.execute(arguments: [
                edge.parentID, edge.depToken, edge.depKind.rawValue, edge.declaredDirectly ? 1 : 0,
            ])
        }
    }

    public func listEdges(forParentID parentID: String? = nil) throws(RackError) -> [InstalledDepEdge] {
        try databaseManager.readCatalog { db in
            let rows: [Row]
            if let parentID {
                rows = try Row.fetchAll(
                    db,
                    sql:
                        "SELECT parent_id, dep_token, dep_kind, declared_directly FROM installed_deps_edges WHERE parent_id = ? ORDER BY dep_token ASC",
                    arguments: [parentID]
                )
            } else {
                rows = try Row.fetchAll(
                    db,
                    sql:
                        "SELECT parent_id, dep_token, dep_kind, declared_directly FROM installed_deps_edges ORDER BY parent_id ASC, dep_token ASC"
                )
            }
            return rows.map {
                InstalledDepEdge(
                    parentID: $0["parent_id"],
                    depToken: $0["dep_token"],
                    depKind: ($0["dep_kind"] as String) == PackageKind.cask.rawValue ? .cask : .formula,
                    declaredDirectly: ($0["declared_directly"] as Int) != 0
                )
            }
        } ?? []
    }

    public func reverseDependents(
        of depToken: String,
        depKind: PackageKind = .formula,
        tap: String? = nil
    ) throws(RackError) -> [String] {
        let trimmed = depToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.lowercased()
        let resolvedTap: String?
        let shortToken: String
        if let slashIndex = normalized.lastIndex(of: "/"), slashIndex > normalized.startIndex {
            resolvedTap = String(normalized[..<slashIndex])
            shortToken = String(normalized[normalized.index(after: slashIndex)...])
        } else {
            resolvedTap = tap.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            shortToken = normalized
        }

        return try databaseManager.readCatalog { db in
            if let resolvedTap, !resolvedTap.isEmpty {
                let qualified = "\(resolvedTap)/\(shortToken)"
                if resolvedTap == "homebrew/core" || resolvedTap == "homebrew/cask" {
                    return try String.fetchAll(
                        db,
                        sql: """
                            SELECT e.parent_id FROM installed_deps_edges e
                            WHERE e.dep_kind = ?
                            AND (lower(e.dep_token) = ? OR lower(e.dep_token) = ?)
                            AND EXISTS (SELECT 1 FROM installed_inventory i WHERE i.id = e.parent_id)
                            ORDER BY e.parent_id ASC
                            """,
                        arguments: [depKind.rawValue, qualified, shortToken]
                    )
                }
                return try String.fetchAll(
                    db,
                    sql: """
                        SELECT e.parent_id FROM installed_deps_edges e
                        WHERE e.dep_kind = ?
                        AND lower(e.dep_token) = ?
                        AND EXISTS (SELECT 1 FROM installed_inventory i WHERE i.id = e.parent_id)
                        ORDER BY e.parent_id ASC
                        """,
                    arguments: [depKind.rawValue, qualified]
                )
            }
            return try String.fetchAll(
                db,
                sql: """
                    SELECT e.parent_id FROM installed_deps_edges e
                    WHERE e.dep_kind = ? AND lower(e.dep_token) = ?
                    AND EXISTS (SELECT 1 FROM installed_inventory i WHERE i.id = e.parent_id)
                    ORDER BY e.parent_id ASC
                    """,
                arguments: [depKind.rawValue, normalized]
            )
        } ?? []
    }

    /// Installed formulae with zero installed reverse dependents (`brew leaves`).
    public func leaves() throws(RackError) -> [InstalledInventoryRecord] {
        try fetchLeaves(onRequestFilter: nil)
    }

    /// Leaves explicitly installed on request (`brew leaves -r`).
    public func leavesInstalledOnRequest() throws(RackError) -> [InstalledInventoryRecord] {
        try fetchLeaves(onRequestFilter: true)
    }

    /// Orphaned dependencies with zero installed reverse dependents (`brew leaves -p`).
    public func orphanedDependencies() throws(RackError) -> [InstalledInventoryRecord] {
        try fetchLeaves(onRequestFilter: false)
    }

    private func fetchLeaves(onRequestFilter: Bool?) throws(RackError) -> [InstalledInventoryRecord] {
        try databaseManager.readCatalog { db in
            let requestClause: String
            switch onRequestFilter {
            case nil: requestClause = ""
            case true: requestClause = "AND i.installed_on_request = 1"
            case false: requestClause = "AND i.installed_on_request = 0"
            }
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT i.* FROM installed_inventory i
                    WHERE i.kind = 'formula' \(requestClause)
                    AND NOT EXISTS (
                        SELECT 1 FROM installed_deps_edges e
                        WHERE e.dep_kind = i.kind
                        AND (lower(e.dep_token) = lower(i.token) OR lower(e.dep_token) = lower(i.tap || '/' || i.token))
                    )
                    ORDER BY i.token COLLATE NOCASE ASC
                    """
            )
            return try rows.map(Self.decodeInventory)
        } ?? []
    }

    private static func decodeInventory(from row: Row) throws -> InstalledInventoryRecord {
        let kind: PackageKind = (row["kind"] as String) == PackageKind.cask.rawValue ? .cask : .formula
        let appPathsJSON: String = row["app_paths_json"]
        let appPaths: [String]
        do {
            appPaths = try JSONDecoder().decode([String].self, from: Data(appPathsJSON.utf8))
        } catch {
            throw RackError.jsonDecodeFailed(
                source: "installed_inventory.app_paths_json", detail: error.localizedDescription
            )
        }
        return InstalledInventoryRecord(
            kind: kind,
            token: row["token"],
            tap: row["tap"],
            installedVersion: row["installed_version"],
            outdated: (row["outdated"] as Int) != 0,
            pinned: (row["pinned"] as Int) != 0,
            pinnedVersion: row["pinned_version"],
            installedOnRequest: (row["installed_on_request"] as Int?).map { $0 != 0 },
            hasService: (row["has_service"] as Int) != 0,
            kegOnly: (row["keg_only"] as Int) != 0,
            autoUpdates: (row["auto_updates"] as Int) != 0,
            appPaths: appPaths,
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }
}
