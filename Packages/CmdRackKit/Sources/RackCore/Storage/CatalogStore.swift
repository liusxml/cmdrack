public import Foundation
import GRDB

/// Status filter applied in SQL before `LIMIT` during `CatalogStore.search(...)`.
public enum CatalogStatusFilter: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case all
    case installedOnly
    case outdatedOnly
}

/// Strongly-typed cache and full-text search store backed by `catalog.db`.
///
/// Supports partial-by-`PackageKind` atomic replacement with chunked staging inserts,
/// FTS5 query sanitization with 3-tier ranking (`exact token/fullName` > `alias/oldname or token prefix` >
/// `FTS5 BM25`), `LEFT JOIN installed_inventory`, and graceful empty/nil degradation when `catalogPool`
/// is `nil` in read-only cold-start mode.
public struct CatalogStore: Sendable {
    public static let defaultBatchSize = 200

    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    // MARK: - Brew Catalog Replacement (Partial by PackageKind)

    /// Atomically replaces all `brew_catalog` entries for `kind` without affecting the opposite `PackageKind`,
    /// staging records in batches of `batchSize` and rebuilding `brew_catalog_fts` in the same transaction.
    @discardableResult
    public func replaceBrewCatalog(
        kind: PackageKind,
        records: [BrewCatalogRecord],
        batchSize: Int = CatalogStore.defaultBatchSize
    ) throws(RackError) -> Int {
        let effectiveBatchSize = max(1, batchSize)
        return try replaceBrewCatalogInBatches(kind: kind, batchSize: effectiveBatchSize) { consumeChunk in
            var start = 0
            while start < records.count {
                let end = min(start + effectiveBatchSize, records.count)
                try consumeChunk(Array(records[start..<end]))
                start = end
            }
        }
    }

    /// Streams chunks of `BrewCatalogRecord` into a transaction-scoped staging table, swaps only `kind` rows
    /// inside `brew_catalog`, and rebuilds `brew_catalog_fts` atomically. Any thrown error rolls back the swap.
    @discardableResult
    public func replaceBrewCatalogInBatches(
        kind: PackageKind,
        batchSize: Int = CatalogStore.defaultBatchSize,
        produce: (_ consumeChunk: ([BrewCatalogRecord]) throws -> Void) throws -> Void
    ) throws(RackError) -> Int {
        let effectiveBatchSize = max(1, batchSize)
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
                        tap TEXT NOT NULL,
                        runtime_owner TEXT,
                        has_pkg_artifact INTEGER NOT NULL,
                        deprecated INTEGER NOT NULL,
                        disabled INTEGER NOT NULL
                    );
                    DELETE FROM temp.brew_catalog_staging;
                    """
            )

            let stageStatement = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO temp.brew_catalog_staging (
                        id, kind, token, full_name, display_name,
                        aliases_text, oldnames_text, desc, version, tap,
                        runtime_owner, has_pkg_artifact, deprecated, disabled
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """
            )

            var stagedCount = 0
            try produce { chunk in
                var index = 0
                while index < chunk.count {
                    let end = min(index + effectiveBatchSize, chunk.count)
                    for record in chunk[index..<end] {
                        guard record.kind == kind else {
                            let expected = kind.rawValue
                            let actual = record.kind.rawValue
                            throw RackError.databaseError(
                                detail: "Catalog record '\(record.id)' has kind '\(actual)', expected '\(expected)'."
                            )
                        }
                        try stageStatement.execute(
                            arguments: [
                                record.id,
                                record.kind.rawValue,
                                record.token,
                                record.fullName,
                                record.displayName,
                                record.aliasesText,
                                record.oldnamesText,
                                record.desc,
                                record.version,
                                record.tap,
                                record.runtimeOwner,
                                record.hasPkgArtifact ? 1 : 0,
                                record.deprecated ? 1 : 0,
                                record.disabled ? 1 : 0,
                            ]
                        )
                        stagedCount += 1
                    }
                    index = end
                }
            }

            try db.execute(
                sql: "DELETE FROM brew_catalog WHERE kind = ?",
                arguments: [kind.rawValue]
            )
            try db.execute(
                sql: """
                    INSERT INTO brew_catalog (
                        id, kind, token, full_name, display_name,
                        aliases_text, oldnames_text, desc, version, tap,
                        runtime_owner, has_pkg_artifact, deprecated, disabled
                    )
                    SELECT
                        id, kind, token, full_name, display_name,
                        aliases_text, oldnames_text, desc, version, tap,
                        runtime_owner, has_pkg_artifact, deprecated, disabled
                    FROM temp.brew_catalog_staging
                    """
            )
            try db.execute(sql: "DELETE FROM temp.brew_catalog_staging")
            try db.execute(sql: "INSERT INTO brew_catalog_fts(brew_catalog_fts) VALUES('rebuild')")
            return stagedCount
        }
    }

    // MARK: - Brew Catalog Lookup & 3-Tier FTS5 Search

    public func catalogRecord(kind: PackageKind, token: String) throws(RackError) -> BrewCatalogRecord? {
        try databaseManager.readCatalog { db in
            let id = "\(kind.rawValue):\(token)"
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, kind, token, full_name, display_name,
                               aliases_text, oldnames_text, desc, version, tap,
                               runtime_owner, has_pkg_artifact, deprecated, disabled
                        FROM brew_catalog
                        WHERE id = ?
                        """,
                    arguments: [id]
                )
            else {
                return nil
            }
            return Self.decodeCatalogRecord(from: row)
        } ?? nil
    }

    public func catalogCount(kind: PackageKind? = nil) throws(RackError) -> Int {
        try databaseManager.readCatalog { db in
            if let kind {
                return try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM brew_catalog WHERE kind = ?",
                    arguments: [kind.rawValue]
                ) ?? 0
            }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM brew_catalog") ?? 0
        } ?? 0
    }

    /// Builds a guaranteed-safe SQLite FTS5 `MATCH` expression from arbitrary user input.
    ///
    /// - Strips control characters and escapes embedded double quotes (`"` -> `""`).
    /// - Wraps every token in double quotes so reserved FTS5 operators (`AND`, `OR`, `NOT`, `NEAR`),
    ///   column selectors (`:`), hyphens (`visual-studio-code`), `@` (`python@3.13`), and symbols (`c++`)
    ///   never trigger FTS5 syntax errors.
    /// - Skips punctuation-only tokens (no Unicode letters/numbers) that tokenize to zero FTS5 terms.
    /// - Appends prefix `*` only when a token has `>= 2` alphanumeric characters to leverage FTS5
    ///   `prefix='2 3'` indexes without triggering unindexed 1-char wildcard scans.
    public static func makeFTS5MatchExpression(for rawQuery: String) -> String? {
        let cleaned = sanitizeControlCharacters(rawQuery)
        let terms = cleaned.split(whereSeparator: \.isWhitespace)

        var clauses: [String] = []
        clauses.reserveCapacity(terms.count)

        for rawTerm in terms {
            let alnumCount = rawTerm.reduce(into: 0) { count, character in
                if character.isLetter || character.isNumber {
                    count += 1
                }
            }
            guard alnumCount > 0 else {
                continue
            }
            let escaped = rawTerm.replacingOccurrences(of: "\"", with: "\"\"")
            if alnumCount >= 2 {
                clauses.append("\"\(escaped)\"*")
            } else {
                clauses.append("\"\(escaped)\"")
            }
        }

        return clauses.isEmpty ? nil : clauses.joined(separator: " ")
    }

    private static func sanitizeControlCharacters(_ input: String) -> String {
        let cleanedScalars = input.unicodeScalars.filter { scalar in
            let value = scalar.value
            return value >= 0x20 && value != 0x7F
        }
        return String(String.UnicodeScalarView(cleanedScalars))
    }

    /// Performs 3-tier ranked search across `brew_catalog` merged with `installed_inventory`:
    /// - Tier 0: Exact `token` or `fullName` match (case-insensitive).
    /// - Tier 1: Exact `aliasesText`/`oldnamesText` token match or `token` prefix match.
    /// - Tier 2: FTS5 `bm25(brew_catalog_fts)` ranked full-text match.
    ///
    /// When `statusFilter` is `.installedOnly` or `.outdatedOnly`, status filtering is pushed down
    /// into SQL before `LIMIT` so uninstalled rows never crowd out installed/outdated matches.
    public func search(
        query: String,
        kind: PackageKind? = nil,
        statusFilter: CatalogStatusFilter = .all,
        limit: Int = 20
    ) throws(RackError) -> [BrewSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else {
            return []
        }

        let folded = trimmed.lowercased()
        let prefixUpperBound = folded + "\u{10FFFF}"
        let fetchCap = max(limit * 2, 40)
        let ftsExpression = Self.makeFTS5MatchExpression(for: trimmed)
        let (joinSQL, statusWhereSQL) = Self.statusJoinAndWhereSQL(for: statusFilter)

        return try databaseManager.readCatalog { db in
            var bestByID: [String: BrewSearchResult] = [:]
            bestByID.reserveCapacity(fetchCap)

            // 1. Indexed exact + token prefix lookup (Tier 0 and Tier 1 token prefix).
            var directArguments: [any DatabaseValueConvertible] = [folded, prefixUpperBound, folded]
            let kindFilterSQL: String
            if let kind {
                kindFilterSQL = "AND c.kind = ?"
                directArguments.append(kind.rawValue)
            } else {
                kindFilterSQL = ""
            }
            directArguments.append(folded)
            directArguments.append(folded)
            directArguments.append(fetchCap)

            let directCursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT
                        c.id, c.kind, c.token, c.full_name, c.display_name,
                        c.aliases_text, c.oldnames_text, c.desc, c.version, c.tap,
                        c.runtime_owner, c.has_pkg_artifact, c.deprecated, c.disabled,
                        i.installed_version, i.outdated,
                        i.pinned, i.pinned_version, i.installed_on_request,
                        i.has_service, i.keg_only, i.auto_updates
                    FROM brew_catalog c
                    \(joinSQL)
                    WHERE (
                        (c.token >= ? COLLATE NOCASE AND c.token <= ? COLLATE NOCASE)
                        OR c.full_name = ? COLLATE NOCASE
                    )
                    \(kindFilterSQL)
                    \(statusWhereSQL)
                    ORDER BY
                        CASE WHEN c.token = ? COLLATE NOCASE OR c.full_name = ? COLLATE NOCASE THEN 0 ELSE 1 END,
                        length(c.token) ASC
                    LIMIT ?
                    """,
                arguments: StatementArguments(directArguments)
            )

            while let row = try directCursor.next() {
                let candidate = Self.classifySearchRow(row, foldedQuery: folded, hasRankScore: false)
                Self.mergeCandidate(candidate, into: &bestByID)
            }

            // 2. Column-scoped FTS5 lookup for exact aliases_text / oldnames_text matches (Tier 1).
            if let ftsExpression {
                let sanitizedTrimmed = Self.sanitizeControlCharacters(trimmed)
                if !sanitizedTrimmed.isEmpty && !sanitizedTrimmed.contains(where: \.isWhitespace) {
                    let exactQuoted = "\"" + sanitizedTrimmed.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                    let aliasFilter = "{aliases_text oldnames_text} : \(exactQuoted)"
                    try Self.mergeExactAliasMatches(
                        in: db,
                        matchExpression: aliasFilter,
                        kind: kind,
                        statusFilter: statusFilter,
                        limit: fetchCap,
                        foldedQuery: folded,
                        into: &bestByID
                    )
                }

                // 3. Full FTS5 BM25 ranked match (Tier 2, also promoting any Tier 0/1 matches).
                try Self.mergeFTSMatches(
                    in: db,
                    matchExpression: ftsExpression,
                    kind: kind,
                    statusFilter: statusFilter,
                    limit: fetchCap,
                    foldedQuery: folded,
                    into: &bestByID
                )
            }

            // 4. Include inventory-only (e.g. custom tap) installed packages when searching installed/outdated scopes.
            if statusFilter != .all {
                try Self.mergeInventoryOnlyMatches(
                    in: db,
                    foldedQuery: folded,
                    kind: kind,
                    outdatedOnly: statusFilter == .outdatedOnly,
                    limit: fetchCap,
                    into: &bestByID
                )
            }

            let sorted = bestByID.values.sorted(by: Self.isHigherRanked)
            return Array(sorted.prefix(limit))
        } ?? []
    }

    private static func statusJoinAndWhereSQL(
        for statusFilter: CatalogStatusFilter
    ) -> (joinSQL: String, whereSQL: String) {
        switch statusFilter {
        case .all:
            ("LEFT JOIN installed_inventory i ON i.id = c.id", "")
        case .installedOnly:
            ("INNER JOIN installed_inventory i ON i.id = c.id", "")
        case .outdatedOnly:
            ("INNER JOIN installed_inventory i ON i.id = c.id", "AND i.outdated = 1")
        }
    }

    private static func mergeExactAliasMatches(
        in db: Database,
        matchExpression: String,
        kind: PackageKind?,
        statusFilter: CatalogStatusFilter,
        limit: Int,
        foldedQuery: String,
        into bestByID: inout [String: BrewSearchResult]
    ) throws {
        var arguments: [any DatabaseValueConvertible] = [matchExpression]
        let kindClause: String
        if let kind {
            kindClause = "AND c.kind = ?"
            arguments.append(kind.rawValue)
        } else {
            kindClause = ""
        }
        let (joinSQL, statusWhereSQL) = statusJoinAndWhereSQL(for: statusFilter)
        let needle = " \(foldedQuery) "
        arguments.append(needle)
        arguments.append(needle)
        arguments.append(limit)

        let normalizeAliases =
            "replace(replace(replace(replace(lower(c.aliases_text), ',', ' '), char(9), ' '), char(10), ' '), char(13), ' ')"
        let normalizeOldnames =
            "replace(replace(replace(replace(lower(c.oldnames_text), ',', ' '), char(9), ' '), char(10), ' '), char(13), ' ')"

        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT
                    c.id, c.kind, c.token, c.full_name, c.display_name,
                    c.aliases_text, c.oldnames_text, c.desc, c.version, c.tap,
                    c.runtime_owner, c.has_pkg_artifact, c.deprecated, c.disabled,
                    i.installed_version, i.outdated,
                    i.pinned, i.pinned_version, i.installed_on_request,
                    i.has_service, i.keg_only, i.auto_updates,
                    brew_catalog_fts.rank AS rank_score
                FROM brew_catalog_fts
                JOIN brew_catalog c ON c.rowid_id = brew_catalog_fts.rowid
                \(joinSQL)
                WHERE brew_catalog_fts MATCH ?
                \(kindClause)
                \(statusWhereSQL)
                AND (
                    instr(' ' || \(normalizeAliases) || ' ', ?) > 0
                    OR instr(' ' || \(normalizeOldnames) || ' ', ?) > 0
                )
                ORDER BY brew_catalog_fts.rank
                LIMIT ?
                """,
            arguments: StatementArguments(arguments)
        )
        while let row = try cursor.next() {
            let candidate = classifySearchRow(row, foldedQuery: foldedQuery, hasRankScore: true)
            mergeCandidate(candidate, into: &bestByID)
        }
    }

    private static func mergeFTSMatches(
        in db: Database,
        matchExpression: String,
        kind: PackageKind?,
        statusFilter: CatalogStatusFilter,
        limit: Int,
        foldedQuery: String,
        into bestByID: inout [String: BrewSearchResult]
    ) throws {
        let cursor: RowCursor
        if kind == nil && statusFilter == .all {
            cursor = try Row.fetchCursor(
                db,
                sql: """
                    WITH matched AS (
                        SELECT rowid, rank AS rank_score
                        FROM brew_catalog_fts
                        WHERE brew_catalog_fts MATCH ?
                        ORDER BY rank
                        LIMIT ?
                    )
                    SELECT
                        c.id, c.kind, c.token, c.full_name, c.display_name,
                        c.aliases_text, c.oldnames_text, c.desc, c.version, c.tap,
                        c.runtime_owner, c.has_pkg_artifact, c.deprecated, c.disabled,
                        i.installed_version, i.outdated,
                        i.pinned, i.pinned_version, i.installed_on_request,
                        i.has_service, i.keg_only, i.auto_updates,
                        matched.rank_score
                    FROM matched
                    JOIN brew_catalog c ON c.rowid_id = matched.rowid
                    LEFT JOIN installed_inventory i ON i.id = c.id
                    """,
                arguments: [matchExpression, limit]
            )
        } else {
            var arguments: [any DatabaseValueConvertible] = [matchExpression]
            let kindClause: String
            if let kind {
                kindClause = "AND c.kind = ?"
                arguments.append(kind.rawValue)
            } else {
                kindClause = ""
            }
            let (joinSQL, statusWhereSQL) = statusJoinAndWhereSQL(for: statusFilter)
            arguments.append(limit)

            cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT
                        c.id, c.kind, c.token, c.full_name, c.display_name,
                        c.aliases_text, c.oldnames_text, c.desc, c.version, c.tap,
                        c.runtime_owner, c.has_pkg_artifact, c.deprecated, c.disabled,
                        i.installed_version, i.outdated,
                        i.pinned, i.pinned_version, i.installed_on_request,
                        i.has_service, i.keg_only, i.auto_updates,
                        brew_catalog_fts.rank AS rank_score
                    FROM brew_catalog_fts
                    JOIN brew_catalog c ON c.rowid_id = brew_catalog_fts.rowid
                    \(joinSQL)
                    WHERE brew_catalog_fts MATCH ?
                    \(kindClause)
                    \(statusWhereSQL)
                    ORDER BY brew_catalog_fts.rank
                    LIMIT ?
                    """,
                arguments: StatementArguments(arguments)
            )
        }
        while let row = try cursor.next() {
            let candidate = classifySearchRow(row, foldedQuery: foldedQuery, hasRankScore: true)
            mergeCandidate(candidate, into: &bestByID)
        }
    }

    private static func mergeInventoryOnlyMatches(
        in db: Database,
        foldedQuery: String,
        kind: PackageKind?,
        outdatedOnly: Bool,
        limit: Int,
        into bestByID: inout [String: BrewSearchResult]
    ) throws {
        var clauses: [String] = ["c.id IS NULL"]
        var arguments: [any DatabaseValueConvertible] = []
        let pattern = "%" + escapeLikePattern(foldedQuery) + "%"
        clauses.append("(lower(i.token) LIKE ? ESCAPE '\\' OR lower(i.tap) LIKE ? ESCAPE '\\')")
        arguments.append(pattern)
        arguments.append(pattern)

        if let kind {
            clauses.append("i.kind = ?")
            arguments.append(kind.rawValue)
        }
        if outdatedOnly {
            clauses.append("i.outdated = 1")
        }
        arguments.append(limit)

        let whereSQL = clauses.joined(separator: " AND ")
        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT
                    i.kind, i.token, i.tap, i.installed_version, i.outdated,
                    i.pinned, i.pinned_version, i.installed_on_request,
                    i.has_service, i.keg_only, i.auto_updates
                FROM installed_inventory i
                LEFT JOIN brew_catalog c ON c.id = i.id
                WHERE \(whereSQL)
                ORDER BY i.token COLLATE NOCASE ASC
                LIMIT ?
                """,
            arguments: StatementArguments(arguments)
        )

        while let row = try cursor.next() {
            let kindRaw: String = row[0]
            let itemKind: PackageKind = (kindRaw == PackageKind.cask.rawValue) ? .cask : .formula
            let token: String = row[1]
            let tap: String = row[2]
            let installedVersion: String = row[3]
            let outdated = (row[4] as Int) != 0
            let pinned = (row[5] as Int) != 0
            let pinnedVersion: String? = row[6]
            let installedOnRequestInt: Int? = row[7]
            let installedOnRequest: Bool? = installedOnRequestInt.map { $0 != 0 }
            let hasService = (row[8] as Int) != 0
            let kegOnly = (row[9] as Int) != 0
            let autoUpdates = (row[10] as Int) != 0
            let record = BrewCatalogRecord(
                kind: itemKind,
                token: token,
                version: installedVersion,
                tap: tap,
                runtimeOwner: itemKind == .formula ? RuntimeGuardrail.runtimeOwnerTag(forFormulaToken: token) : nil
            )
            let tokenLower = token.lowercased()
            let rankTier: Int
            let score: Double
            if tokenLower == foldedQuery {
                rankTier = 0
                score = 0.0
            } else if tokenLower.hasPrefix(foldedQuery) {
                rankTier = 1
                score = 1.0 + Double(tokenLower.count - foldedQuery.count) * 0.001
            } else {
                rankTier = 2
                score = 0.0
            }
            let candidate = BrewSearchResult(
                record: record,
                installedVersion: installedVersion,
                outdated: outdated,
                pinned: pinned,
                pinnedVersion: pinnedVersion,
                installedOnRequest: installedOnRequest,
                hasService: hasService,
                kegOnly: kegOnly,
                autoUpdates: autoUpdates,
                rankTier: rankTier,
                score: score
            )
            mergeCandidate(candidate, into: &bestByID)
        }
    }

    // MARK: - Installed Inventory

    public func replaceInstalledInventory(
        _ records: [InstalledInventoryRecord],
        kind: PackageKind? = nil
    ) throws(RackError) {
        if let kind {
            for record in records where record.kind != kind {
                let actual = record.kind.rawValue
                let expected = kind.rawValue
                throw .databaseError(
                    detail: "Installed record '\(record.id)' has kind '\(actual)', expected '\(expected)'."
                )
            }
        }

        let encodedAppPaths: [String]
        let encoder = JSONEncoder()
        do {
            encodedAppPaths = try records.map { record in
                let data = try encoder.encode(record.appPaths)
                return String(decoding: data, as: UTF8.self)
            }
        } catch {
            throw .jsonDecodeFailed(source: "installed_inventory.app_paths_json", detail: error.localizedDescription)
        }

        try databaseManager.writeCatalog { db in
            if let kind {
                try db.execute(
                    sql: "DELETE FROM installed_inventory WHERE kind = ?",
                    arguments: [kind.rawValue]
                )
            } else {
                try db.execute(sql: "DELETE FROM installed_inventory")
            }

            let statement = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO installed_inventory (
                        id, kind, token, tap, installed_version, outdated,
                        pinned, pinned_version, installed_on_request,
                        has_service, keg_only, auto_updates,
                        app_paths_json, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """
            )
            for (record, appPathsJSON) in zip(records, encodedAppPaths) {
                try statement.execute(
                    arguments: [
                        record.id,
                        record.kind.rawValue,
                        record.token,
                        record.tap,
                        record.installedVersion,
                        record.outdated ? 1 : 0,
                        record.pinned ? 1 : 0,
                        record.pinnedVersion,
                        record.installedOnRequest.map { $0 ? 1 : 0 },
                        record.hasService ? 1 : 0,
                        record.kegOnly ? 1 : 0,
                        record.autoUpdates ? 1 : 0,
                        appPathsJSON,
                        record.updatedAt.timeIntervalSince1970,
                    ]
                )
            }
        }
    }

    public func listInstalledInventory(
        kind: PackageKind? = nil,
        outdatedOnly: Bool = false
    ) throws(RackError) -> [InstalledInventoryRecord] {
        try databaseManager.readCatalog { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let kind {
                clauses.append("kind = ?")
                arguments.append(kind.rawValue)
            }
            if outdatedOnly {
                clauses.append("outdated = 1")
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT
                        id, kind, token, tap, installed_version, outdated,
                        pinned, pinned_version, installed_on_request,
                        has_service, keg_only, auto_updates,
                        app_paths_json, updated_at
                    FROM installed_inventory
                    \(whereSQL)
                    ORDER BY token COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(arguments)
            )
            return try rows.map(Self.decodeInstalledRecord)
        } ?? []
    }

    /// Returns installed packages enriched with `brew_catalog` metadata in a single batched `LEFT JOIN`
    /// query, synthesizing fallback `BrewCatalogRecord` entries for inventory-only (custom tap) items.
    public func listInstalledWithCatalogMetadata(
        kind: PackageKind? = nil,
        outdatedOnly: Bool = false
    ) throws(RackError) -> [BrewSearchResult] {
        try databaseManager.readCatalog { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let kind {
                clauses.append("i.kind = ?")
                arguments.append(kind.rawValue)
            }
            if outdatedOnly {
                clauses.append("i.outdated = 1")
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT
                        c.id, c.kind, c.token, c.full_name, c.display_name,
                        c.aliases_text, c.oldnames_text, c.desc, c.version, c.tap,
                        c.runtime_owner, c.has_pkg_artifact, c.deprecated, c.disabled,
                        i.kind AS inv_kind, i.token AS inv_token, i.tap AS inv_tap,
                        i.installed_version, i.outdated,
                        i.pinned, i.pinned_version, i.installed_on_request,
                        i.has_service, i.keg_only, i.auto_updates
                    FROM installed_inventory i
                    LEFT JOIN brew_catalog c ON c.id = i.id
                    \(whereSQL)
                    ORDER BY i.token COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(arguments)
            )
            return rows.map { row in
                let installedVersion: String = row[17]
                let outdated = (row[18] as Int) != 0
                let pinned = (row[19] as Int) != 0
                let pinnedVersion: String? = row[20]
                let installedOnRequestInt: Int? = row[21]
                let installedOnRequest: Bool? = installedOnRequestInt.map { $0 != 0 }
                let hasService = (row[22] as Int) != 0
                let kegOnly = (row[23] as Int) != 0
                let autoUpdates = (row[24] as Int) != 0
                let catalogID: String? = row[0]
                let record: BrewCatalogRecord
                if catalogID != nil {
                    record = Self.decodeCatalogRecord(from: row)
                } else {
                    let kindRaw: String = row[14]
                    let itemKind: PackageKind = (kindRaw == PackageKind.cask.rawValue) ? .cask : .formula
                    let token: String = row[15]
                    let tap: String = row[16]
                    record = BrewCatalogRecord(
                        kind: itemKind,
                        token: token,
                        version: installedVersion,
                        tap: tap,
                        runtimeOwner: itemKind == .formula
                            ? RuntimeGuardrail.runtimeOwnerTag(forFormulaToken: token) : nil
                    )
                }
                return BrewSearchResult(
                    record: record,
                    installedVersion: installedVersion,
                    outdated: outdated,
                    pinned: pinned,
                    pinnedVersion: pinnedVersion,
                    installedOnRequest: installedOnRequest,
                    hasService: hasService,
                    kegOnly: kegOnly,
                    autoUpdates: autoUpdates,
                    rankTier: 0,
                    score: 0
                )
            }
        } ?? []
    }

    public func installedRecord(kind: PackageKind, token: String) throws(RackError) -> InstalledInventoryRecord? {
        try databaseManager.readCatalog { db in
            let id = "\(kind.rawValue):\(token)"
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT
                            id, kind, token, tap, installed_version, outdated,
                            pinned, pinned_version, installed_on_request,
                            has_service, keg_only, auto_updates,
                            app_paths_json, updated_at
                        FROM installed_inventory
                        WHERE id = ?
                        """,
                    arguments: [id]
                )
            else {
                return nil
            }
            return try Self.decodeInstalledRecord(from: row)
        } ?? nil
    }

    // MARK: - vfox Plugins Catalog

    public func replaceVfoxPlugins(_ records: [VfoxPluginRecord]) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(sql: "DELETE FROM vfox_plugins_catalog")
            let statement = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO vfox_plugins_catalog (
                        name, description, homepage, manifest_url, registry_url, updated_at
                    )
                    VALUES (?, ?, ?, ?, ?, ?)
                    """
            )
            for record in records {
                try statement.execute(
                    arguments: [
                        record.name,
                        record.description,
                        record.homepage,
                        record.manifestURL,
                        record.registryURL,
                        record.updatedAt.timeIntervalSince1970,
                    ]
                )
            }
        }
    }

    public func listVfoxPlugins(query: String? = nil) throws(RackError) -> [VfoxPluginRecord] {
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return try databaseManager.readCatalog { db in
            let rows: [Row]
            if trimmed.isEmpty {
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT name, description, homepage, manifest_url, registry_url, updated_at
                        FROM vfox_plugins_catalog
                        ORDER BY name COLLATE NOCASE ASC
                        """
                )
            } else {
                let pattern = "%" + Self.escapeLikePattern(trimmed) + "%"
                rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT name, description, homepage, manifest_url, registry_url, updated_at
                        FROM vfox_plugins_catalog
                        WHERE name LIKE ? ESCAPE '\\' OR description LIKE ? ESCAPE '\\'
                        ORDER BY
                            CASE WHEN name = ? COLLATE NOCASE THEN 0 ELSE 1 END,
                            name COLLATE NOCASE ASC
                        """,
                    arguments: [pattern, pattern, trimmed]
                )
            }
            return rows.map(Self.decodeVfoxPlugin)
        } ?? []
    }

    public struct VfoxPluginLookupSnapshot: Sendable, Equatable {
        public let plugin: VfoxPluginRecord?
        public let isCatalogEmpty: Bool

        public init(plugin: VfoxPluginRecord?, isCatalogEmpty: Bool) {
            self.plugin = plugin
            self.isCatalogEmpty = isCatalogEmpty
        }
    }

    public func vfoxPlugin(named name: String) throws(RackError) -> VfoxPluginRecord? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT name, description, homepage, manifest_url, registry_url, updated_at
                        FROM vfox_plugins_catalog
                        WHERE LOWER(name) = LOWER(?)
                        ORDER BY CASE WHEN name = ? THEN 0 ELSE 1 END, name ASC
                        LIMIT 1
                        """,
                    arguments: [name, name]
                )
            else {
                return nil
            }
            return Self.decodeVfoxPlugin(from: row)
        } ?? nil
    }

    /// Reads both plugin membership and whether `vfox_plugins_catalog` is empty inside a single
    /// atomic SQLite read snapshot so concurrent `replaceVfoxPlugins` writes cannot split the check.
    public func vfoxPluginLookupSnapshot(named name: String) throws(RackError) -> VfoxPluginLookupSnapshot {
        try databaseManager.readCatalog { db in
            if let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT name, description, homepage, manifest_url, registry_url, updated_at
                    FROM vfox_plugins_catalog
                    WHERE LOWER(name) = LOWER(?)
                    ORDER BY CASE WHEN name = ? THEN 0 ELSE 1 END, name ASC
                    LIMIT 1
                    """,
                arguments: [name, name]
            ) {
                return VfoxPluginLookupSnapshot(plugin: Self.decodeVfoxPlugin(from: row), isCatalogEmpty: false)
            }
            let hasAny =
                (try Int.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM vfox_plugins_catalog LIMIT 1)") ?? 0) != 0
            return VfoxPluginLookupSnapshot(plugin: nil, isCatalogEmpty: !hasAny)
        } ?? VfoxPluginLookupSnapshot(plugin: nil, isCatalogEmpty: true)
    }

    // MARK: - vfox Versions Cache (12 h TTL)

    public func upsertVfoxVersionsCache(_ record: VfoxVersionsCacheRecord) throws(RackError) {
        let versionsJSON: String
        do {
            let data = try JSONEncoder().encode(record.versions)
            versionsJSON = String(decoding: data, as: UTF8.self)
        } catch {
            throw .jsonDecodeFailed(source: "vfox_versions_cache", detail: error.localizedDescription)
        }

        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO vfox_versions_cache (
                        cache_key, plugin_name, versions_json, fetched_at, ttl_seconds
                    )
                    VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT(cache_key) DO UPDATE SET
                        plugin_name = excluded.plugin_name,
                        versions_json = excluded.versions_json,
                        fetched_at = excluded.fetched_at,
                        ttl_seconds = excluded.ttl_seconds
                    """,
                arguments: [
                    record.cacheKey,
                    record.pluginName,
                    versionsJSON,
                    record.fetchedAt.timeIntervalSince1970,
                    record.ttlSeconds,
                ]
            )
        }
    }

    public func vfoxVersionsCache(
        forKey cacheKey: String,
        requireFresh: Bool = false,
        at referenceDate: Date = Date()
    ) throws(RackError) -> VfoxVersionsCacheRecord? {
        let fetched: VfoxVersionsCacheRecord? =
            try databaseManager.readCatalog { db in
                guard
                    let row = try Row.fetchOne(
                        db,
                        sql: """
                            SELECT cache_key, plugin_name, versions_json, fetched_at, ttl_seconds
                            FROM vfox_versions_cache
                            WHERE cache_key = ?
                            """,
                        arguments: [cacheKey]
                    )
                else {
                    return nil
                }
                let versionsJSON: String = row["versions_json"]
                let versions: [VfoxAvailableVersionDTO]
                do {
                    versions = try JSONDecoder().decode([VfoxAvailableVersionDTO].self, from: Data(versionsJSON.utf8))
                } catch {
                    throw RackError.jsonDecodeFailed(
                        source: "vfox_versions_cache[\(cacheKey)]",
                        detail: error.localizedDescription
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

        guard let fetched else {
            return nil
        }
        if requireFresh && !fetched.isFresh(at: referenceDate) {
            return nil
        }
        return fetched
    }

    public func deleteVfoxVersionsCache(forPlugin pluginName: String) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: "DELETE FROM vfox_versions_cache WHERE plugin_name = ?",
                arguments: [pluginName]
            )
        }
    }

    // MARK: - Diagnostics Cache

    public func upsertDiagnosticSnapshot(_ snapshot: DiagnosticSnapshot) throws(RackError) {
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
                    snapshot.source.rawValue,
                    snapshot.payloadJSON,
                    snapshot.ok ? 1 : 0,
                    snapshot.updatedAt.timeIntervalSince1970,
                ]
            )
        }
    }

    public func diagnosticSnapshot(for source: DiagnosticSource) throws(RackError) -> DiagnosticSnapshot? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT source, payload_json, ok, updated_at
                        FROM diagnostics_cache
                        WHERE source = ?
                        """,
                    arguments: [source.rawValue]
                )
            else {
                return nil
            }
            return try Self.decodeDiagnosticSnapshot(from: row)
        } ?? nil
    }

    public func listDiagnosticSnapshots() throws(RackError) -> [DiagnosticSnapshot] {
        try databaseManager.readCatalog { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT source, payload_json, ok, updated_at
                    FROM diagnostics_cache
                    ORDER BY source ASC
                    """
            )
            return try rows.map(Self.decodeDiagnosticSnapshot)
        } ?? []
    }

    // MARK: - Sync State

    public func upsertSyncState(_ record: SyncStateRecord) throws(RackError) {
        try databaseManager.writeCatalog { db in
            try db.execute(
                sql: """
                    INSERT INTO sync_state (
                        source, endpoint_url, etag, last_ok_at, last_error,
                        duration_ms, record_count, schema_fallback_used
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(source) DO UPDATE SET
                        endpoint_url = excluded.endpoint_url,
                        etag = excluded.etag,
                        last_ok_at = excluded.last_ok_at,
                        last_error = excluded.last_error,
                        duration_ms = excluded.duration_ms,
                        record_count = excluded.record_count,
                        schema_fallback_used = excluded.schema_fallback_used
                    """,
                arguments: [
                    record.source.rawValue,
                    record.endpointURL,
                    record.etag,
                    record.lastOKAt?.timeIntervalSince1970,
                    record.lastError,
                    record.durationMS,
                    record.recordCount,
                    record.schemaFallbackUsed ? 1 : 0,
                ]
            )
        }
    }

    public func syncState(for source: SyncSource) throws(RackError) -> SyncStateRecord? {
        try databaseManager.readCatalog { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT source, endpoint_url, etag, last_ok_at, last_error,
                               duration_ms, record_count, schema_fallback_used
                        FROM sync_state
                        WHERE source = ?
                        """,
                    arguments: [source.rawValue]
                )
            else {
                return nil
            }
            return try Self.decodeSyncState(from: row)
        } ?? nil
    }

    public func listSyncStates() throws(RackError) -> [SyncStateRecord] {
        try databaseManager.readCatalog { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT source, endpoint_url, etag, last_ok_at, last_error,
                           duration_ms, record_count, schema_fallback_used
                    FROM sync_state
                    ORDER BY source ASC
                    """
            )
            return try rows.map(Self.decodeSyncState)
        } ?? []
    }

    // MARK: - Ranking & Decoding Helpers

    private static func classifySearchRow(
        _ row: Row,
        foldedQuery: String,
        hasRankScore: Bool
    ) -> BrewSearchResult {
        let record = decodeCatalogRecord(from: row)
        let installedVersion: String? = row[14]
        let outdatedInt: Int? = row[15]
        let outdated = (outdatedInt ?? 0) != 0
        let pinnedInt: Int? = row[16]
        let pinned = (pinnedInt ?? 0) != 0
        let pinnedVersion: String? = row[17]
        let installedOnRequestInt: Int? = row[18]
        let installedOnRequest: Bool? = installedOnRequestInt.map { $0 != 0 }
        let hasServiceInt: Int? = row[19]
        let hasService = (hasServiceInt ?? 0) != 0
        let kegOnlyInt: Int? = row[20]
        let kegOnly = (kegOnlyInt ?? 0) != 0
        let autoUpdatesInt: Int? = row[21]
        let autoUpdates = (autoUpdatesInt ?? 0) != 0
        let bm25Score: Double = hasRankScore ? row[22] : 0.0

        let tokenLower = record.token.lowercased()
        let fullNameLower = record.fullName.lowercased()

        let rankTier: Int
        let score: Double
        if tokenLower == foldedQuery || fullNameLower == foldedQuery {
            rankTier = 0
            score = 0.0
        } else if containsExactToken(foldedQuery, in: record.aliasesText)
            || containsExactToken(foldedQuery, in: record.oldnamesText)
        {
            rankTier = 1
            score = 0.0
        } else if tokenLower.hasPrefix(foldedQuery) {
            rankTier = 1
            score = 1.0 + Double(tokenLower.count - foldedQuery.count) * 0.001
        } else {
            rankTier = 2
            score = bm25Score
        }

        return BrewSearchResult(
            record: record,
            installedVersion: installedVersion,
            outdated: outdated,
            pinned: pinned,
            pinnedVersion: pinnedVersion,
            installedOnRequest: installedOnRequest,
            hasService: hasService,
            kegOnly: kegOnly,
            autoUpdates: autoUpdates,
            rankTier: rankTier,
            score: score
        )
    }

    private static func mergeCandidate(
        _ candidate: BrewSearchResult,
        into map: inout [String: BrewSearchResult]
    ) {
        if let existing = map[candidate.id] {
            if isHigherRanked(candidate, existing) {
                map[candidate.id] = candidate
            }
        } else {
            map[candidate.id] = candidate
        }
    }

    private static func isHigherRanked(_ lhs: BrewSearchResult, _ rhs: BrewSearchResult) -> Bool {
        if lhs.rankTier != rhs.rankTier {
            return lhs.rankTier < rhs.rankTier
        }
        if lhs.score != rhs.score {
            return lhs.score < rhs.score
        }
        let tokenOrder = lhs.record.token.localizedCaseInsensitiveCompare(rhs.record.token)
        if tokenOrder != .orderedSame {
            return tokenOrder == .orderedAscending
        }
        return lhs.id < rhs.id
    }

    internal static func containsExactToken(_ foldedQuery: String, in fieldText: String) -> Bool {
        guard !fieldText.isEmpty else {
            return false
        }
        return
            fieldText
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .contains { $0.lowercased() == foldedQuery }
    }

    private static func escapeLikePattern(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func decodeCatalogRecord(from row: Row) -> BrewCatalogRecord {
        let kindRaw: String = row[1]
        let kind: PackageKind = (kindRaw == PackageKind.cask.rawValue) ? .cask : .formula
        return BrewCatalogRecord(
            kind: kind,
            token: row[2],
            fullName: row[3],
            displayName: row[4],
            aliasesText: row[5],
            oldnamesText: row[6],
            desc: row[7],
            version: row[8],
            tap: row[9],
            runtimeOwner: row[10],
            hasPkgArtifact: (row[11] as Int) != 0,
            deprecated: (row[12] as Int) != 0,
            disabled: (row[13] as Int) != 0
        )
    }

    private static func decodeInstalledRecord(from row: Row) throws -> InstalledInventoryRecord {
        let kindRaw: String = row["kind"]
        let kind: PackageKind = (kindRaw == PackageKind.cask.rawValue) ? .cask : .formula
        let appPathsJSON: String = row["app_paths_json"]
        let appPaths: [String]
        do {
            appPaths = try JSONDecoder().decode([String].self, from: Data(appPathsJSON.utf8))
        } catch {
            throw RackError.jsonDecodeFailed(
                source: "installed_inventory.app_paths_json",
                detail: error.localizedDescription
            )
        }
        let installedOnRequestInt: Int? = row["installed_on_request"]
        return InstalledInventoryRecord(
            kind: kind,
            token: row["token"],
            tap: row["tap"],
            installedVersion: row["installed_version"],
            outdated: (row["outdated"] as Int) != 0,
            pinned: (row["pinned"] as Int) != 0,
            pinnedVersion: row["pinned_version"],
            installedOnRequest: installedOnRequestInt.map { $0 != 0 },
            hasService: (row["has_service"] as Int) != 0,
            kegOnly: (row["keg_only"] as Int) != 0,
            autoUpdates: (row["auto_updates"] as Int) != 0,
            appPaths: appPaths,
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }

    private static func decodeVfoxPlugin(from row: Row) -> VfoxPluginRecord {
        VfoxPluginRecord(
            name: row["name"],
            description: row["description"],
            homepage: row["homepage"],
            manifestURL: row["manifest_url"],
            registryURL: row["registry_url"],
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }

    private static func decodeDiagnosticSnapshot(from row: Row) throws -> DiagnosticSnapshot {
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

    private static func decodeSyncState(from row: Row) throws -> SyncStateRecord {
        let sourceRaw: String = row["source"]
        guard let source = SyncSource(rawValue: sourceRaw) else {
            throw RackError.databaseError(detail: "Unknown sync source '\(sourceRaw)'.")
        }
        let lastOKTimestamp: Double? = row["last_ok_at"]
        return SyncStateRecord(
            source: source,
            endpointURL: row["endpoint_url"],
            etag: row["etag"],
            lastOKAt: lastOKTimestamp.map { Date(timeIntervalSince1970: $0) },
            lastError: row["last_error"],
            durationMS: row["duration_ms"],
            recordCount: row["record_count"],
            schemaFallbackUsed: (row["schema_fallback_used"] as Int) != 0
        )
    }
}
