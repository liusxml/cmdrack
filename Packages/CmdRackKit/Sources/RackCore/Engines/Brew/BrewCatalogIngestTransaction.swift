import Foundation
import GRDB

/// Single-pass, single-transaction SQLite ingestor for Homebrew 7.x verified `packages.<tag>.jws.json` payloads.
enum BrewCatalogIngestTransaction {
    static func ingest(
        payloadData: Data,
        paths: AppPaths,
        catalogStore: CatalogStore,
        batchSize: Int,
        now: Date
    ) throws(RackError) -> (Int, Int, Int) {
        let ranges = try BrewJSONByteScanner.topLevelObjectRanges(in: payloadData, source: "packages.jws.json")
        guard let formulaeRange = ranges["formulae"], let casksRange = ranges["casks"] else {
            throw .jsonDecodeFailed(
                source: "packages.jws.json", detail: "Missing 'formulae' or 'casks' object in verified payload."
            )
        }
        let context = BrewPackagesPayloadDecoder.DecodeContext(
            metadata: try BrewPackagesPayloadDecoder.decodeMetadata(from: payloadData, ranges: ranges),
            expander: BrewPackagesPayloadDecoder.PlaceholderContext(paths: paths),
            todayUTC: BrewPackagesPayloadDecoder.utcDateString(for: now)
        )
        return try catalogStore.brewCatalog.databaseManager.writeCatalog { db in
            try db.execute(
                sql: "DELETE FROM brew_catalog; DELETE FROM brew_catalog_detail; DELETE FROM brew_executables;"
            )
            let catalogStmt = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO brew_catalog (
                        \(BrewCatalogSearchSupport.catalogColumnsSQL)
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """
            )
            let detailStmt = try db.makeStatement(
                sql: """
                    INSERT OR REPLACE INTO brew_catalog_detail (
                        id, homepage, license, caveats, keg_only_reason_json,
                        dependencies_json, build_dependencies_json, conflicts_json,
                        urls_json, patches_resolves_json, tap_git_head,
                        ruby_source_path, ruby_source_sha256, service_meta_json, cask_artifacts_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """
            )
            let execStmt = try db.makeStatement(
                sql: "INSERT OR REPLACE INTO brew_executables (executable, formula_token) VALUES (?, ?)"
            )
            try ingestKindSinglePass(
                .formula, in: payloadData, range: formulaeRange, context: context, batchSize: batchSize,
                catalogStmt: catalogStmt, detailStmt: detailStmt, execStmt: execStmt
            )
            try ingestKindSinglePass(
                .cask, in: payloadData, range: casksRange, context: context, batchSize: batchSize,
                catalogStmt: catalogStmt, detailStmt: detailStmt, execStmt: nil
            )
            try db.execute(sql: "DELETE FROM brew_catalog_detail WHERE id NOT IN (SELECT id FROM brew_catalog)")
            let fCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM brew_catalog WHERE kind = 'formula'") ?? 0
            let cCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM brew_catalog WHERE kind = 'cask'") ?? 0
            let eCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM brew_executables") ?? 0
            return (fCount, cCount, eCount)
        }
    }

    private static func ingestKindSinglePass(
        _ kind: PackageKind, in payloadData: Data, range: Range<Int>,
        context: BrewPackagesPayloadDecoder.DecodeContext, batchSize: Int,
        catalogStmt: Statement, detailStmt: Statement, execStmt: Statement?
    ) throws {
        var chunk: [BrewPackagesPayloadDecoder.DecodedEntry] = []
        chunk.reserveCapacity(batchSize)

        func flush() throws {
            for entry in chunk {
                let r = entry.catalog
                let d = entry.detail
                try catalogStmt.execute(arguments: [
                    r.id, r.kind.rawValue, r.token, r.fullName, r.displayName,
                    r.aliasesText, r.oldnamesText, r.desc, r.version,
                    r.versionScheme, r.revision, r.tap, r.runtimeOwner,
                    r.hasPkgArtifact ? 1 : 0, r.hasService ? 1 : 0, r.kegOnly ? 1 : 0,
                    r.autoUpdates ? 1 : 0, r.deprecated ? 1 : 0, r.disabled ? 1 : 0,
                ])
                try detailStmt.execute(arguments: [
                    d.id, d.homepage, d.license, d.caveats, d.kegOnlyReasonJSON,
                    d.dependenciesJSON, d.buildDependenciesJSON, d.conflictsJSON,
                    d.urlsJSON, d.patchesResolvesJSON, d.tapGitHead,
                    d.rubySourcePath, d.rubySourceSHA256, d.serviceMetaJSON, d.caskArtifactsJSON,
                ])
                if let execStmt {
                    for exec in entry.executables {
                        try execStmt.execute(arguments: [exec.executable, exec.formulaToken])
                    }
                }
            }
            chunk.removeAll(keepingCapacity: true)
        }

        do {
            try BrewJSONByteScanner.forEachObjectEntry(
                in: payloadData, objectRange: range, source: "packages.jws.json"
            ) { token, valueRange in
                let entry = try autoreleasepool { () throws(RackError) -> BrewPackagesPayloadDecoder.DecodedEntry in
                    let valueData = BrewJSONByteScanner.slice(payloadData, range: valueRange)
                    return kind == .formula
                        ? try BrewPackagesPayloadDecoder.decodeFormulaEntry(
                            token: token, valueData: valueData, context: context)
                        : try BrewPackagesPayloadDecoder.decodeCaskEntry(
                            token: token, valueData: valueData, context: context)
                }
                chunk.append(entry)
                if chunk.count >= batchSize { try flush() }
            }
            if !chunk.isEmpty { try flush() }
        } catch let error as RackError {
            throw error
        } catch let error as DatabaseError {
            throw error
        } catch {
            throw RackError.jsonDecodeFailed(source: "packages.jws.json", detail: error.localizedDescription)
        }
    }
}
