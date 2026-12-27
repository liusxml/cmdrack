import Foundation
import GRDB

internal enum BrewCatalogSearchSupport: Sendable {
    static let catalogColumnsSQL = """
        id, kind, token, full_name, display_name,
        aliases_text, oldnames_text, desc, version, version_scheme, revision,
        tap, runtime_owner, has_pkg_artifact, has_service, keg_only,
        auto_updates, deprecated, disabled
        """

    static let prefixedCatalogColumnsSQL = """
        c.id, c.kind, c.token, c.full_name, c.display_name,
        c.aliases_text, c.oldnames_text, c.desc, c.version, c.version_scheme, c.revision,
        c.tap, c.runtime_owner, c.has_pkg_artifact, c.has_service, c.keg_only,
        c.auto_updates, c.deprecated, c.disabled
        """

    static func makeFTS5MatchExpression(for rawQuery: String) -> String? {
        let cleaned = sanitizeControlCharacters(rawQuery)
        let terms = cleaned.split(whereSeparator: \.isWhitespace)
        var clauses: [String] = []
        clauses.reserveCapacity(terms.count)

        for rawTerm in terms {
            let alnumCount = rawTerm.reduce(into: 0) { count, character in
                if character.isLetter || character.isNumber { count += 1 }
            }
            guard alnumCount > 0 else { continue }
            let escaped = rawTerm.replacingOccurrences(of: "\"", with: "\"\"")
            clauses.append(alnumCount >= 2 ? "\"\(escaped)\"*" : "\"\(escaped)\"")
        }
        return clauses.isEmpty ? nil : clauses.joined(separator: " ")
    }

    static func sanitizeControlCharacters(_ input: String) -> String {
        String(String.UnicodeScalarView(input.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }))
    }

    static func statusJoinAndWhereSQL(for statusFilter: CatalogStatusFilter) -> (joinSQL: String, whereSQL: String) {
        switch statusFilter {
        case .all: ("LEFT JOIN installed_inventory i ON i.id = c.id", "")
        case .installedOnly: ("INNER JOIN installed_inventory i ON i.id = c.id", "")
        case .outdatedOnly: ("INNER JOIN installed_inventory i ON i.id = c.id", "AND i.outdated = 1")
        }
    }

    static func mergeExactAliasMatches(
        in db: Database,
        matchExpression: String,
        kind: PackageKind?,
        statusFilter: CatalogStatusFilter,
        limit: Int,
        foldedQuery: String,
        into bestByID: inout [String: BrewSearchResult]
    ) throws {
        var arguments: [any DatabaseValueConvertible] = [matchExpression]
        let kindClause = kind.map { _ in "AND c.kind = ?" } ?? ""
        if let kind { arguments.append(kind.rawValue) }
        let (joinSQL, statusWhereSQL) = statusJoinAndWhereSQL(for: statusFilter)
        let needle = " \(foldedQuery) "
        arguments.append(needle)
        arguments.append(needle)
        arguments.append(limit)

        let normA =
            "replace(replace(replace(replace(lower(c.aliases_text), ',', ' '), char(9), ' '), char(10), ' '), char(13), ' ')"
        let normO =
            "replace(replace(replace(replace(lower(c.oldnames_text), ',', ' '), char(9), ' '), char(10), ' '), char(13), ' ')"

        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT \(prefixedCatalogColumnsSQL),
                    i.installed_version, i.outdated, i.pinned, i.pinned_version,
                    i.installed_on_request, i.has_service, i.keg_only, i.auto_updates,
                    brew_catalog_fts.rank AS rank_score
                FROM brew_catalog_fts
                JOIN brew_catalog c ON c.rowid_id = brew_catalog_fts.rowid
                \(joinSQL)
                WHERE brew_catalog_fts MATCH ? \(kindClause) \(statusWhereSQL)
                AND (instr(' ' || \(normA) || ' ', ?) > 0 OR instr(' ' || \(normO) || ' ', ?) > 0)
                ORDER BY brew_catalog_fts.rank
                LIMIT ?
                """,
            arguments: StatementArguments(arguments)
        )
        while let row = try cursor.next() {
            mergeCandidate(classifySearchRow(row, foldedQuery: foldedQuery, hasRankScore: true), into: &bestByID)
        }
    }

    static func mergeFTSMatches(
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
                        FROM brew_catalog_fts WHERE brew_catalog_fts MATCH ?
                        ORDER BY rank LIMIT ?
                    )
                    SELECT \(prefixedCatalogColumnsSQL),
                        i.installed_version, i.outdated, i.pinned, i.pinned_version,
                        i.installed_on_request, i.has_service, i.keg_only, i.auto_updates,
                        matched.rank_score
                    FROM matched
                    JOIN brew_catalog c ON c.rowid_id = matched.rowid
                    LEFT JOIN installed_inventory i ON i.id = c.id
                    """,
                arguments: [matchExpression, limit]
            )
        } else {
            var arguments: [any DatabaseValueConvertible] = [matchExpression]
            let kindClause = kind.map { _ in "AND c.kind = ?" } ?? ""
            if let kind { arguments.append(kind.rawValue) }
            let (joinSQL, statusWhereSQL) = statusJoinAndWhereSQL(for: statusFilter)
            arguments.append(limit)
            cursor = try Row.fetchCursor(
                db,
                sql: """
                    SELECT \(prefixedCatalogColumnsSQL),
                        i.installed_version, i.outdated, i.pinned, i.pinned_version,
                        i.installed_on_request, i.has_service, i.keg_only, i.auto_updates,
                        brew_catalog_fts.rank AS rank_score
                    FROM brew_catalog_fts
                    JOIN brew_catalog c ON c.rowid_id = brew_catalog_fts.rowid
                    \(joinSQL)
                    WHERE brew_catalog_fts MATCH ? \(kindClause) \(statusWhereSQL)
                    ORDER BY brew_catalog_fts.rank LIMIT ?
                    """,
                arguments: StatementArguments(arguments)
            )
        }
        while let row = try cursor.next() {
            mergeCandidate(classifySearchRow(row, foldedQuery: foldedQuery, hasRankScore: true), into: &bestByID)
        }
    }

    static func mergeInventoryOnlyMatches(
        in db: Database,
        foldedQuery: String,
        kind: PackageKind?,
        outdatedOnly: Bool,
        limit: Int,
        into bestByID: inout [String: BrewSearchResult]
    ) throws {
        var clauses = ["c.id IS NULL", "(lower(i.token) LIKE ? ESCAPE '\\' OR lower(i.tap) LIKE ? ESCAPE '\\')"]
        let pattern = "%" + escapeLikePattern(foldedQuery) + "%"
        var arguments: [any DatabaseValueConvertible] = [pattern, pattern]
        if let kind {
            clauses.append("i.kind = ?")
            arguments.append(kind.rawValue)
        }
        if outdatedOnly { clauses.append("i.outdated = 1") }
        arguments.append(limit)

        let cursor = try Row.fetchCursor(
            db,
            sql: """
                SELECT i.kind, i.token, i.tap, i.installed_version, i.outdated,
                    i.pinned, i.pinned_version, i.installed_on_request,
                    i.has_service, i.keg_only, i.auto_updates
                FROM installed_inventory i
                LEFT JOIN brew_catalog c ON c.id = i.id
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY i.token COLLATE NOCASE ASC LIMIT ?
                """,
            arguments: StatementArguments(arguments)
        )
        while let row = try cursor.next() {
            let itemKind: PackageKind = (row[0] as String) == PackageKind.cask.rawValue ? .cask : .formula
            let token: String = row[1]
            let installedVersion: String = row[3]
            let tokenLower = token.lowercased()
            let (tier, score): (Int, Double) =
                tokenLower == foldedQuery
                ? (0, 0.0)
                : (tokenLower.hasPrefix(foldedQuery)
                    ? (1, 1.0 + Double(tokenLower.count - foldedQuery.count) * 0.001) : (2, 0.0))
            let record = BrewCatalogRecord(
                kind: itemKind,
                token: token,
                version: installedVersion,
                tap: row[2],
                runtimeOwner: itemKind == .formula
                    ? RuntimeOwnershipClassifier.runtimeOwnerTag(forFormulaToken: token) : nil
            )
            mergeCandidate(
                BrewSearchResult(
                    record: record,
                    installedVersion: installedVersion,
                    outdated: (row[4] as Int) != 0,
                    pinned: (row[5] as Int) != 0,
                    pinnedVersion: row[6],
                    installedOnRequest: (row[7] as Int?).map { $0 != 0 },
                    hasService: (row[8] as Int) != 0,
                    kegOnly: (row[9] as Int) != 0,
                    autoUpdates: (row[10] as Int) != 0,
                    rankTier: tier,
                    score: score
                ),
                into: &bestByID
            )
        }
    }

    static func classifySearchRow(_ row: Row, foldedQuery: String, hasRankScore: Bool) -> BrewSearchResult {
        let record = decodeCatalogRecord(from: row)
        let installedVersion: String? = row[19]
        let outdated = ((row[20] as Int?) ?? 0) != 0
        let pinned = ((row[21] as Int?) ?? 0) != 0
        let pinnedVersion: String? = row[22]
        let installedOnRequest = (row[23] as Int?).map { $0 != 0 }
        let hasService = (row[24] as Int?).map { $0 != 0 } ?? record.hasService
        let kegOnly = (row[25] as Int?).map { $0 != 0 } ?? record.kegOnly
        let autoUpdates = (row[26] as Int?).map { $0 != 0 } ?? record.autoUpdates
        let bm25Score: Double = hasRankScore ? row[27] : 0.0

        let tokenLower = record.token.lowercased()
        let fullNameLower = record.fullName.lowercased()
        let (tier, score): (Int, Double)
        if tokenLower == foldedQuery || fullNameLower == foldedQuery {
            (tier, score) = (0, 0.0)
        } else if containsExactToken(foldedQuery, in: record.aliasesText)
            || containsExactToken(foldedQuery, in: record.oldnamesText)
        {
            (tier, score) = (1, 0.0)
        } else if tokenLower.hasPrefix(foldedQuery) {
            (tier, score) = (1, 1.0 + Double(tokenLower.count - foldedQuery.count) * 0.001)
        } else {
            (tier, score) = (2, bm25Score)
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
            rankTier: tier,
            score: score
        )
    }

    static func mergeCandidate(_ candidate: BrewSearchResult, into map: inout [String: BrewSearchResult]) {
        if let existing = map[candidate.id] {
            if isHigherRanked(candidate, existing) { map[candidate.id] = candidate }
        } else {
            map[candidate.id] = candidate
        }
    }

    static func isHigherRanked(_ lhs: BrewSearchResult, _ rhs: BrewSearchResult) -> Bool {
        if lhs.rankTier != rhs.rankTier { return lhs.rankTier < rhs.rankTier }
        if lhs.score != rhs.score { return lhs.score < rhs.score }
        let order = lhs.record.token.localizedCaseInsensitiveCompare(rhs.record.token)
        return order != .orderedSame ? order == .orderedAscending : lhs.id < rhs.id
    }

    static func containsExactToken(_ foldedQuery: String, in fieldText: String) -> Bool {
        guard !fieldText.isEmpty else { return false }
        return fieldText.split(whereSeparator: { $0.isWhitespace || $0 == "," }).contains {
            $0.lowercased() == foldedQuery
        }
    }

    static func escapeLikePattern(_ input: String) -> String {
        input.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    static func decodeCatalogRecord(from row: Row) -> BrewCatalogRecord {
        let kind: PackageKind = (row[1] as String) == PackageKind.cask.rawValue ? .cask : .formula
        return BrewCatalogRecord(
            kind: kind,
            token: row[2],
            fullName: row[3],
            displayName: row[4],
            aliasesText: row[5],
            oldnamesText: row[6],
            desc: row[7],
            version: row[8],
            versionScheme: row[9],
            revision: row[10],
            tap: row[11],
            runtimeOwner: row[12],
            hasPkgArtifact: (row[13] as Int) != 0,
            hasService: (row[14] as Int) != 0,
            kegOnly: (row[15] as Int) != 0,
            autoUpdates: (row[16] as Int) != 0,
            deprecated: (row[17] as Int) != 0,
            disabled: (row[18] as Int) != 0
        )
    }
}
