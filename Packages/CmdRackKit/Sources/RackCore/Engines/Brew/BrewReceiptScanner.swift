public import Foundation
import GRDB

public struct BrewReceiptScanResult: Sendable, Equatable {
    public let inventory: [InstalledInventoryRecord]
    public let edges: [InstalledDepEdge]
    public let receiptVersionSchemes: [String: Int]
    public let skippedDirectories: [String]

    public init(
        inventory: [InstalledInventoryRecord],
        edges: [InstalledDepEdge],
        receiptVersionSchemes: [String: Int] = [:],
        skippedDirectories: [String] = []
    ) {
        self.inventory = inventory
        self.edges = edges
        self.receiptVersionSchemes = receiptVersionSchemes
        self.skippedDirectories = skippedDirectories
    }
}

/// Pure-Swift native scanner for `Cellar/*/*/INSTALL_RECEIPT.json`, `Caskroom/*/.metadata`,
/// and `var/homebrew/{pinned,pinned_casks}` — zero Ruby subprocesses, zero symlinks followed,
/// skipping `*.upgrading` staging dirs, and normalizing `installed_deps_edges` across
/// `[name, *oldnames, *aliases]` plus Cask -> Formula edges.
public struct BrewReceiptScanner: Sendable {
    public let paths: AppPaths

    public init(paths: AppPaths) {
        self.paths = paths
    }

    /// Scans disk and persists `installed_inventory` + `installed_deps_edges` using `catalog.db` metadata.
    @discardableResult
    public func scanAndPersist(
        databaseManager: DatabaseManager,
        greedy: Bool = false,
        now: Date = Date()
    ) throws(RackError) -> BrewReceiptScanResult {
        let catalogRecords = try loadCatalogRecords(from: databaseManager)
        let result = scan(catalogRecords: catalogRecords, greedy: greedy, now: now)
        let graphRepo = InstalledGraphRepo(databaseManager: databaseManager)
        try graphRepo.replaceInventory(result.inventory)
        try graphRepo.replaceEdges(result.edges)
        return result
    }

    public func scan(
        catalogRecords: [BrewCatalogRecord] = [],
        greedy: Bool = false,
        now: Date = Date(),
        appVersionReader: (URL) -> String? = BrewVersionComparator.readAppBundleVersion(at:)
    ) -> BrewReceiptScanResult {
        let pinnedFormulae = readPinnedMap(at: paths.varHomebrewPinnedDirURL)
        let pinnedCasks = readPinnedMap(at: paths.varHomebrewPinnedCasksDirURL)

        var catalogByID: [String: BrewCatalogRecord] = [:]
        var formulaAliasMap: [String: String] = [:]
        var caskAliasMap: [String: String] = [:]
        for record in catalogRecords {
            catalogByID[record.id] = record
            let canonical = record.token.lowercased()
            let names = Self.possibleNames(for: record)
            if record.kind == .formula {
                for name in names { formulaAliasMap[name] = canonical }
            } else {
                for name in names { caskAliasMap[name] = canonical }
            }
        }

        var skipped: [String] = []
        let formulaScan = scanCellar(
            pinnedFormulae: pinnedFormulae,
            catalogByID: catalogByID,
            formulaAliasMap: &formulaAliasMap,
            skipped: &skipped,
            now: now
        )
        let caskScan = scanCaskroom(
            pinnedCasks: pinnedCasks,
            catalogByID: catalogByID,
            greedy: greedy,
            skipped: &skipped,
            now: now,
            appVersionReader: appVersionReader
        )

        var allEdges: [InstalledDepEdge] = []
        allEdges.reserveCapacity(formulaScan.rawEdges.count + caskScan.rawEdges.count)
        for rawEdge in formulaScan.rawEdges {
            let resolved = Self.normalizeDependencyToken(rawEdge.depToken, aliasMap: formulaAliasMap)
            allEdges.append(
                InstalledDepEdge(
                    parentID: rawEdge.parentID,
                    depToken: resolved,
                    depKind: .formula,
                    declaredDirectly: rawEdge.declaredDirectly
                )
            )
        }
        for rawEdge in caskScan.rawEdges {
            let aliasMap = rawEdge.depKind == .formula ? formulaAliasMap : caskAliasMap
            let resolved = Self.normalizeDependencyToken(rawEdge.depToken, aliasMap: aliasMap)
            allEdges.append(
                InstalledDepEdge(
                    parentID: rawEdge.parentID,
                    depToken: resolved,
                    depKind: rawEdge.depKind,
                    declaredDirectly: rawEdge.declaredDirectly
                )
            )
        }

        var inventory = formulaScan.inventory + caskScan.inventory
        inventory.sort { $0.id < $1.id }
        var schemes = formulaScan.schemes
        for (k, v) in caskScan.schemes { schemes[k] = v }

        return BrewReceiptScanResult(
            inventory: inventory,
            edges: Self.deduplicateSorted(allEdges),
            receiptVersionSchemes: schemes,
            skippedDirectories: skipped.sorted()
        )
    }

    // MARK: - Cellar Scan

    private struct RawEdge {
        let parentID: String
        let depToken: String
        let depKind: PackageKind
        let declaredDirectly: Bool
    }

    private struct ScanChunk {
        var inventory: [InstalledInventoryRecord] = []
        var rawEdges: [RawEdge] = []
        var schemes: [String: Int] = [:]
    }

    private func scanCellar(
        pinnedFormulae: [String: String?],
        catalogByID: [String: BrewCatalogRecord],
        formulaAliasMap: inout [String: String],
        skipped: inout [String],
        now: Date
    ) -> ScanChunk {
        var chunk = ScanChunk()
        for formulaDir in listSafeSubdirectories(at: paths.homebrewCellarURL, skipped: &skipped) {
            let token = formulaDir.lastPathComponent
            let versionDirs = listSafeSubdirectories(at: formulaDir, skipped: &skipped)
            guard let picked = pickLatestFormulaReceipt(in: versionDirs) else { continue }

            let receipt = picked.receipt
            let tap = BrewPackageID.normalizeTap(receipt?.source?.tap, for: .formula)
            let id = BrewPackageID.canonical(kind: .formula, token: token, tap: tap)
            let canonicalToken = token.lowercased()
            formulaAliasMap[canonicalToken] = canonicalToken
            formulaAliasMap["\(tap)/\(canonicalToken)"] = canonicalToken
            for alias in receipt?.aliases ?? [] {
                let lowered = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !lowered.isEmpty { formulaAliasMap[lowered] = canonicalToken }
            }

            let installedScheme = receipt?.source?.versions?.versionScheme ?? 0
            chunk.schemes[id] = installedScheme
            let catalog = catalogByID[id]
            let isOutdated: Bool =
                if let catalog {
                    BrewVersionComparator.isOutdated(
                        installedVersion: picked.versionName,
                        installedVersionScheme: installedScheme,
                        catalogVersion: catalog.version,
                        catalogVersionScheme: catalog.versionScheme,
                        catalogRevision: catalog.revision,
                        disabled: catalog.disabled
                    )
                } else {
                    false
                }

            let pinEntry = pinnedFormulae[canonicalToken]
            chunk.inventory.append(
                InstalledInventoryRecord(
                    kind: .formula,
                    token: token,
                    tap: tap,
                    installedVersion: picked.versionName,
                    outdated: isOutdated,
                    pinned: pinEntry != nil,
                    pinnedVersion: pinEntry ?? nil,
                    installedOnRequest: receipt?.installedOnRequest,
                    hasService: catalog?.hasService ?? false,
                    kegOnly: catalog?.kegOnly ?? false,
                    autoUpdates: false,
                    appPaths: [],
                    updatedAt: now
                )
            )
            for dep in receipt?.runtimeDependencies ?? [] {
                guard let name = Self.nonEmpty(dep.fullName) else { continue }
                chunk.rawEdges.append(
                    RawEdge(
                        parentID: id,
                        depToken: name,
                        depKind: .formula,
                        declaredDirectly: dep.declaredDirectly ?? true
                    )
                )
            }
        }
        return chunk
    }

    private func pickLatestFormulaReceipt(
        in versionDirs: [URL]
    ) -> (versionName: String, receipt: FormulaReceiptDTO?)? {
        var best: (versionName: String, time: Double, receipt: FormulaReceiptDTO?)?
        let decoder = JSONDecoder()
        for dir in versionDirs {
            let receiptURL = dir.appendingPathComponent("INSTALL_RECEIPT.json", isDirectory: false)
            let status = UnsafeDarwinBridge.inspectPath(receiptURL.path)
            let receipt: FormulaReceiptDTO? =
                if status.exists, !status.isSymlink, let data = try? Data(contentsOf: receiptURL) {
                    try? decoder.decode(FormulaReceiptDTO.self, from: data)
                } else {
                    nil
                }
            guard status.exists || receipt != nil else { continue }
            let ts = receipt?.time ?? 0
            let name = dir.lastPathComponent
            if let current = best {
                if ts > current.time
                    || (ts == current.time && Self.isNewerVersionName(name, than: current.versionName))
                {
                    best = (name, ts, receipt)
                }
            } else {
                best = (name, ts, receipt)
            }
        }
        return best.map { ($0.versionName, $0.receipt) }
    }

    // MARK: - Caskroom Scan

    private func scanCaskroom(
        pinnedCasks: [String: String?],
        catalogByID: [String: BrewCatalogRecord],
        greedy: Bool,
        skipped: inout [String],
        now: Date,
        appVersionReader: (URL) -> String?
    ) -> ScanChunk {
        var chunk = ScanChunk()
        let decoder = JSONDecoder()

        for caskDir in listSafeSubdirectories(at: paths.homebrewCaskroomURL, skipped: &skipped) {
            let token = caskDir.lastPathComponent
            let metadataURL = caskDir.appendingPathComponent(".metadata", isDirectory: true)
            let metaStatus = UnsafeDarwinBridge.inspectPath(metadataURL.path)
            if metaStatus.exists && metaStatus.isSymlink {
                skipped.append(metadataURL.path)
                continue
            }

            let receipt = decodeIfRegular(
                CaskReceiptDTO.self,
                at: metadataURL.appendingPathComponent("INSTALL_RECEIPT.json"),
                decoder: decoder
            )
            let config = decodeIfRegular(
                CaskMetadataConfigDTO.self,
                at: metadataURL.appendingPathComponent("config.json"),
                decoder: decoder
            )
            let latestMeta = findLatestCaskMetadata(token: token, in: metadataURL, decoder: decoder, skipped: &skipped)
            let versionDirs = listSafeSubdirectories(at: caskDir, skipped: &skipped)
            guard
                let installedVersion = Self.nonEmpty(receipt?.source?.version)
                    ?? Self.nonEmpty(latestMeta?.version)
                    ?? latestMeta?.dirVersion
                    ?? versionDirs.map(\.lastPathComponent).max(by: { Self.isNewerVersionName($1, than: $0) })
            else { continue }

            let tap = BrewPackageID.normalizeTap(receipt?.source?.tap ?? latestMeta?.tap, for: .cask)
            let id = BrewPackageID.canonical(kind: .cask, token: token, tap: tap)
            let appDir = Self.resolveAppDir(config: config, paths: paths)
            let appPaths = Self.extractAppPaths(
                receiptArtifacts: receipt?.uninstallArtifacts,
                metadataApps: latestMeta?.appNames ?? [],
                appDir: appDir
            )
            let catalog = catalogByID[id]
            let autoUpdates = latestMeta?.autoUpdates ?? catalog?.autoUpdates ?? false
            let isOutdated: Bool =
                if let catalog {
                    BrewVersionComparator.isOutdated(
                        installedVersion: installedVersion,
                        catalogVersion: catalog.version,
                        catalogVersionScheme: catalog.versionScheme,
                        catalogRevision: catalog.revision,
                        disabled: catalog.disabled,
                        autoUpdates: autoUpdates,
                        greedy: greedy,
                        appPaths: appPaths,
                        appVersionReader: appVersionReader
                    )
                } else {
                    false
                }

            let pinEntry = pinnedCasks[token.lowercased()]
            chunk.inventory.append(
                InstalledInventoryRecord(
                    kind: .cask,
                    token: token,
                    tap: tap,
                    installedVersion: installedVersion,
                    outdated: isOutdated,
                    pinned: pinEntry != nil,
                    pinnedVersion: pinEntry ?? nil,
                    installedOnRequest: receipt?.installedOnRequest,
                    hasService: false,
                    kegOnly: false,
                    autoUpdates: autoUpdates,
                    appPaths: appPaths,
                    updatedAt: now
                )
            )
            for depName in Self.mergeUnique(receipt?.formulaDependencies ?? [], latestMeta?.formulaDeps ?? []) {
                chunk.rawEdges.append(
                    RawEdge(parentID: id, depToken: depName, depKind: .formula, declaredDirectly: true))
            }
            for caskDep in latestMeta?.caskDeps ?? [] {
                chunk.rawEdges.append(RawEdge(parentID: id, depToken: caskDep, depKind: .cask, declaredDirectly: true))
            }
        }
        return chunk
    }

    private func findLatestCaskMetadata(
        token: String,
        in metadataURL: URL,
        decoder: JSONDecoder,
        skipped: inout [String]
    ) -> ParsedCaskMetadata? {
        var latest: (timestamp: Double, rawTS: String, dirVersion: String, url: URL)?
        for versionDir in listSafeSubdirectories(at: metadataURL, skipped: &skipped) {
            for tsDir in listSafeSubdirectories(at: versionDir, skipped: &skipped) {
                let rawTS = tsDir.lastPathComponent
                guard let numeric = Double(rawTS) else { continue }
                if let existing = latest {
                    let versionName = versionDir.lastPathComponent
                    if numeric > existing.timestamp
                        || (numeric == existing.timestamp && rawTS > existing.rawTS)
                        || (numeric == existing.timestamp && rawTS == existing.rawTS
                            && Self.isNewerVersionName(versionName, than: existing.dirVersion))
                    {
                        latest = (numeric, rawTS, versionName, tsDir)
                    }
                } else {
                    latest = (numeric, rawTS, versionDir.lastPathComponent, tsDir)
                }
            }
        }
        guard let latest else { return nil }
        let casksDir = latest.url.appendingPathComponent("Casks", isDirectory: true)
        for name in ["\(token).json", "\(token).internal.json"] {
            if let dto = decodeIfRegular(
                CaskMetadataFileDTO.self,
                at: casksDir.appendingPathComponent(name),
                decoder: decoder
            ) {
                return ParsedCaskMetadata(dto: dto, dirVersion: latest.dirVersion)
            }
        }
        let rbURL = casksDir.appendingPathComponent("\(token).rb")
        let rbStatus = UnsafeDarwinBridge.inspectPath(rbURL.path)
        if rbStatus.exists, !rbStatus.isSymlink, let text = try? String(contentsOf: rbURL, encoding: .utf8) {
            return ParsedCaskMetadata.parseRubyFallback(text, dirVersion: latest.dirVersion)
        }
        return ParsedCaskMetadata(dirVersion: latest.dirVersion)
    }

    private func loadCatalogRecords(from databaseManager: DatabaseManager) throws(RackError) -> [BrewCatalogRecord] {
        try databaseManager.readCatalog { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT \(BrewCatalogSearchSupport.catalogColumnsSQL) FROM brew_catalog"
            )
            return rows.map(BrewCatalogSearchSupport.decodeCatalogRecord)
        } ?? []
    }
}
