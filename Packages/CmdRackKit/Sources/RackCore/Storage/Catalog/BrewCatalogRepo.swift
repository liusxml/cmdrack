import Foundation
import GRDB

public struct BrewCatalogRepo: Sendable {
    public static let defaultBatchSize = 200

    internal let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    /// Atomically replaces all `brew_catalog` entries for `kind`. External-content FTS5 triggers
    /// (`brew_catalog_ai` / `brew_catalog_ad`) maintain `brew_catalog_fts` automatically.
    @discardableResult
    public func replace(
        kind: PackageKind,
        records: [BrewCatalogRecord],
        batchSize: Int = BrewCatalogRepo.defaultBatchSize
    ) throws(RackError) -> Int {
        let size = max(1, batchSize)
        return try replaceInBatches(kind: kind, batchSize: size) { consume in
            var start = 0
            while start < records.count {
                let end = min(start + size, records.count)
                try consume(Array(records[start..<end]))
                start = end
            }
        }
    }

    @discardableResult
    public func replaceInBatches(
        kind: PackageKind,
        batchSize: Int = BrewCatalogRepo.defaultBatchSize,
        produce: (_ consumeChunk: ([BrewCatalogRecord]) throws -> Void) throws -> Void
    ) throws(RackError) -> Int {
        let size = max(1, batchSize)
        return try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    CREATE TEMP TABLE IF NOT EXISTS brew_catalog_staging (
                        id TEXT NOT NULL PRIMARY KEY,
                        kind TEXT NOT NULL,
                        token TEXT NOT NULL,
                        full_name TEXT NOT NULL,
                        display_name TEXT NOT NULL,
                        aliases_text TEXT NOT NULL,
                        oldnames_text TEXT NOT NULL,
                        desc TEXT NOT NULL,
                        version TEXT NOT NULL,
                        version_scheme INTEGER NOT NULL,
                        revision INTEGER NOT NULL,
                        tap TEXT NOT NULL,
                        runtime_owner TEXT,
                        has_pkg_artifact INTEGER NOT NULL,
                        has_service INTEGER NOT NULL,
                        keg_only INTEGER NOT NULL,
                        auto_updates INTEGER NOT NULL,
                        deprecated INTEGER NOT NULL,
                        disabled INTEGER NOT NULL
                    );
                    DELETE FROM temp.brew_catalog_staging;
                    """
            )
            let stage = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO temp.brew_catalog_staging (
                        \(BrewCatalogSearchSupport.catalogColumnsSQL)
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """
            )
            try produce { chunk in
                var i = 0
                while i < chunk.count {
                    let end = min(i + size, chunk.count)
                    for record in chunk[i..<end] {
                        guard record.kind == kind else {
                            throw RackError.databaseError(
                                detail:
                                    "Catalog record '\(record.id)' has kind '\(record.kind.rawValue)', expected '\(kind.rawValue)'."
                            )
                        }
                        try stage.execute(arguments: [
                            record.id, record.kind.rawValue, record.token, record.fullName, record.displayName,
                            record.aliasesText, record.oldnamesText, record.desc, record.version,
                            record.versionScheme, record.revision, record.tap, record.runtimeOwner,
                            record.hasPkgArtifact ? 1 : 0, record.hasService ? 1 : 0, record.kegOnly ? 1 : 0,
                            record.autoUpdates ? 1 : 0, record.deprecated ? 1 : 0, record.disabled ? 1 : 0,
                        ])
                    }
                    i = end
                }
            }
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM temp.brew_catalog_staging") ?? 0
            try db.execute(sql: "DELETE FROM brew_catalog WHERE kind = ?", arguments: [kind.rawValue])
            try db.execute(
                sql: """
                    INSERT INTO brew_catalog (\(BrewCatalogSearchSupport.catalogColumnsSQL))
                    SELECT \(BrewCatalogSearchSupport.catalogColumnsSQL) FROM temp.brew_catalog_staging
                    """
            )
            try db.execute(sql: "DELETE FROM temp.brew_catalog_staging")
            return count
        }
    }

    public func upsert(_ record: BrewCatalogRecord) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO brew_catalog (\(BrewCatalogSearchSupport.catalogColumnsSQL))
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        kind = excluded.kind, token = excluded.token, full_name = excluded.full_name,
                        display_name = excluded.display_name, aliases_text = excluded.aliases_text,
                        oldnames_text = excluded.oldnames_text, desc = excluded.desc, version = excluded.version,
                        version_scheme = excluded.version_scheme, revision = excluded.revision, tap = excluded.tap,
                        runtime_owner = excluded.runtime_owner, has_pkg_artifact = excluded.has_pkg_artifact,
                        has_service = excluded.has_service, keg_only = excluded.keg_only,
                        auto_updates = excluded.auto_updates, deprecated = excluded.deprecated,
                        disabled = excluded.disabled
                    """,
                arguments: [
                    record.id, record.kind.rawValue, record.token, record.fullName, record.displayName,
                    record.aliasesText, record.oldnamesText, record.desc, record.version,
                    record.versionScheme, record.revision, record.tap, record.runtimeOwner,
                    record.hasPkgArtifact ? 1 : 0, record.hasService ? 1 : 0, record.kegOnly ? 1 : 0,
                    record.autoUpdates ? 1 : 0, record.deprecated ? 1 : 0, record.disabled ? 1 : 0,
                ]
            )
        }
    }

    public func delete(id: String) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM brew_catalog WHERE id = ?", arguments: [id])
        }
    }

    public func record(kind: PackageKind, token: String, tap: String? = nil) throws(RackError) -> BrewCatalogRecord? {
        try databaseManager.readCatalog { db in
            let row: Row?
            if tap != nil || token.contains("/") {
                let canonicalID = BrewPackageID.canonical(kind: kind, token: token, tap: tap)
                row = try Row.fetchOne(
                    db,
                    sql: "SELECT \(BrewCatalogSearchSupport.catalogColumnsSQL) FROM brew_catalog WHERE id = ?",
                    arguments: [canonicalID]
                )
            } else {
                let defaultID = BrewPackageID.canonical(kind: kind, token: token)
                row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT \(BrewCatalogSearchSupport.catalogColumnsSQL) FROM brew_catalog
                        WHERE kind = ? AND token = ? COLLATE NOCASE
                        ORDER BY CASE WHEN id = ? THEN 0 ELSE 1 END, id ASC LIMIT 1
                        """,
                    arguments: [kind.rawValue, token, defaultID]
                )
            }
            return row.map(BrewCatalogSearchSupport.decodeCatalogRecord)
        } ?? nil
    }

    public func count(kind: PackageKind? = nil) throws(RackError) -> Int {
        try databaseManager.readCatalog { db in
            if let kind {
                return try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM brew_catalog WHERE kind = ?", arguments: [kind.rawValue]) ?? 0
            }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM brew_catalog") ?? 0
        } ?? 0
    }

    public func search(
        query: String,
        kind: PackageKind? = nil,
        statusFilter: CatalogStatusFilter = .all,
        limit: Int = 20
    ) throws(RackError) -> [BrewSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        let folded = trimmed.lowercased()
        let prefixUpper = folded + "\u{10FFFF}"
        let fetchCap = max(limit * 2, 40)
        let ftsExpr = BrewCatalogSearchSupport.makeFTS5MatchExpression(for: trimmed)
        let (joinSQL, statusWhereSQL) = BrewCatalogSearchSupport.statusJoinAndWhereSQL(for: statusFilter)

        return try databaseManager.readCatalog { db in
            var bestByID: [String: BrewSearchResult] = [:]
            bestByID.reserveCapacity(fetchCap)

            var directArgs: [any DatabaseValueConvertible] = [folded, prefixUpper, folded]
            let kindSQL = kind.map { _ in "AND c.kind = ?" } ?? ""
            if let kind { directArgs.append(kind.rawValue) }
            directArgs.append(folded)
            directArgs.append(folded)
            directArgs.append(fetchCap)

            let directCursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(BrewCatalogSearchSupport.prefixedCatalogColumnsSQL),
                        i.installed_version, i.outdated, i.pinned, i.pinned_version,
                        i.installed_on_request, i.has_service, i.keg_only, i.auto_updates
                    FROM brew_catalog c \(joinSQL)
                    WHERE ((c.token >= ? COLLATE NOCASE AND c.token <= ? COLLATE NOCASE) OR c.full_name = ? COLLATE NOCASE)
                    \(kindSQL) \(statusWhereSQL)
                    ORDER BY CASE WHEN c.token = ? COLLATE NOCASE OR c.full_name = ? COLLATE NOCASE THEN 0 ELSE 1 END,
                             length(c.token) ASC
                    LIMIT ?
                    """,
                arguments: StatementArguments(directArgs)
            )
            while let row = try directCursor.next() {
                BrewCatalogSearchSupport.mergeCandidate(
                    BrewCatalogSearchSupport.classifySearchRow(row, foldedQuery: folded, hasRankScore: false),
                    into: &bestByID
                )
            }

            if let ftsExpr {
                let sanitized = BrewCatalogSearchSupport.sanitizeControlCharacters(trimmed)
                if !sanitized.isEmpty && !sanitized.contains(where: \.isWhitespace) {
                    let exact = "\"" + sanitized.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                    try BrewCatalogSearchSupport.mergeExactAliasMatches(
                        in: db, matchExpression: "{aliases_text oldnames_text} : \(exact)",
                        kind: kind, statusFilter: statusFilter, limit: fetchCap, foldedQuery: folded, into: &bestByID
                    )
                }
                try BrewCatalogSearchSupport.mergeFTSMatches(
                    in: db, matchExpression: ftsExpr, kind: kind, statusFilter: statusFilter,
                    limit: fetchCap, foldedQuery: folded, into: &bestByID
                )
            }

            try BrewCatalogSearchSupport.mergeInventoryOnlyMatches(
                in: db, foldedQuery: folded, kind: kind, outdatedOnly: statusFilter == .outdatedOnly,
                limit: fetchCap, into: &bestByID
            )
            return Array(bestByID.values.sorted(by: BrewCatalogSearchSupport.isHigherRanked).prefix(limit))
        } ?? []
    }

    // MARK: - Detail & Executables

    public func upsertDetails(_ details: [BrewCatalogDetailRecord]) throws(RackError) {
        try databaseManager.writeCatalog { db in
            let stmt = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO brew_catalog_detail (
                        id, homepage, license, caveats, keg_only_reason_json,
                        dependencies_json, build_dependencies_json, conflicts_json,
                        urls_json, patches_resolves_json, tap_git_head,
                        ruby_source_path, ruby_source_sha256, service_meta_json, cask_artifacts_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """
            )
            for d in details {
                try stmt.execute(arguments: [
                    d.id, d.homepage, d.license, d.caveats, d.kegOnlyReasonJSON,
                    d.dependenciesJSON, d.buildDependenciesJSON, d.conflictsJSON,
                    d.urlsJSON, d.patchesResolvesJSON, d.tapGitHead,
                    d.rubySourcePath, d.rubySourceSHA256, d.serviceMetaJSON, d.caskArtifactsJSON,
                ])
            }
        }
    }

    public func detail(forID id: String) throws(RackError) -> BrewCatalogDetailRecord? {
        try databaseManager.readCatalog { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM brew_catalog_detail WHERE id = ?", arguments: [id])
            else {
                return nil
            }
            return Self.decodeDetail(from: row)
        } ?? nil
    }

    public func detailsWithServiceMeta() throws(RackError) -> [BrewCatalogDetailRecord] {
        try databaseManager.readCatalog { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM brew_catalog_detail WHERE service_meta_json IS NOT NULL AND service_meta_json != ''"
            )
            return rows.map(Self.decodeDetail(from:))
        } ?? []
    }

    private static func decodeDetail(from row: Row) -> BrewCatalogDetailRecord {
        BrewCatalogDetailRecord(
            id: row["id"], homepage: row["homepage"], license: row["license"], caveats: row["caveats"],
            kegOnlyReasonJSON: row["keg_only_reason_json"], dependenciesJSON: row["dependencies_json"],
            buildDependenciesJSON: row["build_dependencies_json"], conflictsJSON: row["conflicts_json"],
            urlsJSON: row["urls_json"], patchesResolvesJSON: row["patches_resolves_json"],
            tapGitHead: row["tap_git_head"], rubySourcePath: row["ruby_source_path"],
            rubySourceSHA256: row["ruby_source_sha256"], serviceMetaJSON: row["service_meta_json"],
            caskArtifactsJSON: row["cask_artifacts_json"]
        )
    }

    public func replaceExecutables(_ records: [BrewExecutableRecord]) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM brew_executables")
            let stmt = try db.makeStatement(
                sql: "INSERT OR REPLACE INTO brew_executables (executable, formula_token) VALUES (?, ?)"
            )
            for rec in records { try stmt.execute(arguments: [rec.executable, rec.formulaToken]) }
        }
    }

    public func formulaeProviding(executable: String) throws(RackError) -> [String] {
        try databaseManager.readCatalog { db in
            try String.fetchAll(
                db,
                sql: "SELECT formula_token FROM brew_executables WHERE executable = ? ORDER BY formula_token ASC",
                arguments: [executable]
            )
        } ?? []
    }
}
