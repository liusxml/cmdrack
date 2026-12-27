import Foundation

public enum BrewSecurityFindingSource: String, Sendable, Equatable {
    case homebrewAdvisory = "homebrew_advisory"
    case osv
}

public enum BrewSecurityFindingStatus: String, Sendable, Equatable {
    case affected
    case patched
    case fixed
    case unverifiedCommitRange = "unverified_commit_range"
}

public struct BrewSecurityFinding: Sendable, Equatable {
    public let formulaToken: String
    public let installedVersion: String
    public let vulnID: String
    public let identifiers: [String]
    public let source: BrewSecurityFindingSource
    public let status: BrewSecurityFindingStatus
    public let severity: String?
    public let summary: String?
    public let fixedIn: String?

    public init(
        formulaToken: String, installedVersion: String, vulnID: String, identifiers: [String],
        source: BrewSecurityFindingSource, status: BrewSecurityFindingStatus, severity: String? = nil,
        summary: String? = nil, fixedIn: String? = nil
    ) {
        self.formulaToken = formulaToken
        self.installedVersion = installedVersion
        self.vulnID = vulnID
        self.identifiers = identifiers
        self.source = source
        self.status = status
        self.severity = severity
        self.summary = summary
        self.fixedIn = fixedIn
    }
}

public struct BrewSecurityScanReport: Sendable, Equatable {
    public let findings: [BrewSecurityFinding]
    public let scannedFormulaCount: Int
    public let osvCacheHits: Int
    public let osvNetworkFetches: Int
    public let durationMS: Int
}

/// Dual-layer Homebrew security scanner combining authoritative Layer 1 `brew_advisories`
/// matching with Layer 2 OSV batch queries (`osv_advisories_cache`), strict `patches_resolves_json`
/// version-equality guards, and ADR-3 `unverifiedCommitRange` labeling.
public struct BrewOSVSecurityEngine: Sendable {
    private let paths: AppPaths
    private let catalogStore: CatalogStore
    private let advisoryMatcher: BrewAdvisoryMatcher
    private let osvClient: BrewOSVBatchClient?

    public init(
        paths: AppPaths,
        catalogStore: CatalogStore,
        advisoryMatcher: BrewAdvisoryMatcher? = nil,
        osvClient: BrewOSVBatchClient? = nil
    ) {
        self.paths = paths
        self.catalogStore = catalogStore
        self.advisoryMatcher = advisoryMatcher ?? BrewAdvisoryMatcher(advisoryRepo: catalogStore.brewAdvisories)
        self.osvClient = osvClient
    }

    public func scanInstalledFormulae(proxyConfig: ProxyConfig? = nil) async throws(RackError) -> BrewSecurityScanReport
    {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let inventory = try catalogStore.installedGraph.listInventory(kind: .formula)
        guard !inventory.isEmpty else {
            return BrewSecurityScanReport(
                findings: [], scannedFormulaCount: 0, osvCacheHits: 0, osvNetworkFetches: 0, durationMS: 0
            )
        }

        var findings: [BrewSecurityFinding] = []
        var supersededByFormula: [String: Set<String>] = [:]
        var securityPatchesByFormula: [String: Set<String>] = [:]
        var flatQueries: [(formulaIndex: Int, identity: BrewUpstreamIdentity)] = []

        for (formulaIdx, inv) in inventory.enumerated() {
            let detail = try catalogStore.brewCatalog.detail(forID: inv.id)
            let catalog = try catalogStore.brewCatalog.record(kind: .formula, token: inv.token, tap: inv.tap)
            let resolvedSecurityIDs = Self.extractSecurityPatchedIDs(
                patchesJSON: detail?.patchesResolvesJSON,
                installedVersion: inv.installedVersion,
                catalogVersion: catalog?.version,
                catalogRevision: catalog?.revision ?? 0
            )
            securityPatchesByFormula[inv.id] = resolvedSecurityIDs

            // Layer 1 (authoritative Homebrew advisory database).
            let layer1Matches = try advisoryMatcher.match(
                formulaName: inv.token, installedVersion: inv.installedVersion
            )
            var superseded: Set<String> = []
            for match in layer1Matches {
                for id in match.identifiers { superseded.insert(id.uppercased()) }
                let status = Self.resolveStatus(
                    verdict: match.verdict, identityIdentifiers: match.identityIdentifiers, fixKind: match.fixKind,
                    resolvedSecurityIDs: resolvedSecurityIDs
                )
                guard let status else { continue }
                findings.append(
                    BrewSecurityFinding(
                        formulaToken: inv.token, installedVersion: inv.installedVersion, vulnID: match.vulnID,
                        identifiers: match.identifiers, source: .homebrewAdvisory, status: status,
                        severity: match.severity, summary: match.summary, fixedIn: match.fixedIn
                    )
                )
            }
            supersededByFormula[inv.id] = superseded

            if osvClient != nil {
                let cellarURL = paths.homebrewCellarURL.appendingPathComponent(inv.token, isDirectory: true)
                let ids = BrewOSVBatchClient.extractIdentities(
                    cellarFormulaURL: cellarURL, installedVersion: inv.installedVersion, urlsJSON: detail?.urlsJSON
                )
                flatQueries.append(contentsOf: ids.map { (formulaIndex: formulaIdx, identity: $0) })
            }
        }

        // Layer 2 (OSV batch with incremental cache & Layer 1 authoritative dedup).
        var cacheHits = 0
        var networkFetches = 0
        if let osvClient, !flatQueries.isEmpty {
            let outcome = try await osvClient.queryBatch(
                identities: flatQueries.map(\.identity), proxyConfig: proxyConfig
            )
            cacheHits = outcome.cacheHits
            networkFetches = outcome.networkFetches
            var seenOSVByFormula: [String: Set<String>] = [:]

            for (entry, records) in zip(flatQueries, outcome.recordsBySlot) {
                let inv = inventory[entry.formulaIndex]
                let superseded = supersededByFormula[inv.id] ?? []
                let securityPatched = securityPatchesByFormula[inv.id] ?? []
                for record in records
                where seenOSVByFormula[inv.id, default: []].insert(record.id.uppercased()).inserted {
                    guard let data = record.payloadJSON.data(using: .utf8),
                        let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { continue }
                    let identityIDs = BrewAdvisoryMatcher.collectIdentifiers(
                        from: obj, fallbackID: record.id, includeUpstream: false
                    )
                    let dedupIDs = BrewAdvisoryMatcher.collectIdentifiers(
                        from: obj, fallbackID: record.id, includeUpstream: true
                    )
                    if dedupIDs.contains(where: { superseded.contains($0.uppercased()) }) { continue }
                    let baseInstalledVersion = BrewVersionComparator.parse(inv.installedVersion).base
                    let eval = BrewAdvisoryMatcher.evaluateOSVObject(
                        obj, ecosystem: entry.identity.ecosystem, packageName: entry.identity.packageName,
                        installedVersion: baseInstalledVersion
                    )
                    guard
                        let status = Self.resolveStatus(
                            verdict: eval.verdict, identityIdentifiers: identityIDs, fixKind: eval.fixKind,
                            resolvedSecurityIDs: securityPatched
                        )
                    else { continue }
                    findings.append(
                        BrewSecurityFinding(
                            formulaToken: inv.token, installedVersion: inv.installedVersion, vulnID: record.id,
                            identifiers: dedupIDs, source: .osv, status: status,
                            severity: BrewAdvisoryMatcher.extractSeverity(from: obj),
                            summary: obj["summary"] as? String, fixedIn: eval.fixedIn
                        )
                    )
                }
            }
        }

        let elapsed = startedAt.duration(to: clock.now)
        let durationMS =
            Int(elapsed.components.seconds) * 1_000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        return BrewSecurityScanReport(
            findings: findings, scannedFormulaCount: inventory.count,
            osvCacheHits: cacheHits, osvNetworkFetches: networkFetches, durationMS: durationMS
        )
    }

    /// Extracts security-patched vulnerability IDs ONLY when `installedVersion` matches the
    /// expected Homebrew `pkg_version` (`revision > 0 ? "\(version)_\(revision)" : version`)
    /// and the patch annotation explicitly declares `type == "security"`.
    static func extractSecurityPatchedIDs(
        patchesJSON: String?,
        installedVersion: String,
        catalogVersion: String?,
        catalogRevision: Int = 0
    ) -> Set<String> {
        guard let catalogVersion, !catalogVersion.isEmpty else { return [] }
        let expectedPkgVersion = catalogRevision > 0 ? "\(catalogVersion)_\(catalogRevision)" : catalogVersion
        guard installedVersion == expectedPkgVersion,
            let patchesJSON, let data = patchesJSON.data(using: .utf8),
            let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }

        var ids: Set<String> = []
        func collect(from resolve: [String: Any]) {
            guard (resolve["type"] as? String)?.lowercased() == "security",
                let rawID = resolve["id"] as? String
            else { return }
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { ids.insert(trimmed.uppercased()) }
        }
        for item in items {
            collect(from: item)
            for resolve in item["resolves"] as? [[String: Any]] ?? [] { collect(from: resolve) }
        }
        return ids
    }

    private static func resolveStatus(
        verdict: BrewAdvisoryVerdict,
        identityIdentifiers: [String],
        fixKind: String?,
        resolvedSecurityIDs: Set<String>
    ) -> BrewSecurityFindingStatus? {
        let isSecurityPatched = identityIdentifiers.contains { resolvedSecurityIDs.contains($0.uppercased()) }
        switch verdict {
        case .affected:
            return isSecurityPatched ? .patched : .affected
        case .fixed:
            return (fixKind == "patch" && isSecurityPatched) ? .patched : .fixed
        case .unverifiedCommitRange:
            return .unverifiedCommitRange
        case .notApplicable, .uncomparable:
            return nil
        }
    }
}
