import Foundation
import Synchronization
import Testing

@testable import RackCore

private final class OSVStubHTTPFetcher: HTTPFetching, Sendable {
    struct CapturedRequest: Sendable {
        let url: String
        let method: String
        let body: Data?
    }

    private let state:
        Mutex<(handler: @Sendable (CapturedRequest) throws(RackError) -> HTTPResponse, requests: [CapturedRequest])>

    init(handler: @escaping @Sendable (CapturedRequest) throws(RackError) -> HTTPResponse) {
        self.state = Mutex((handler, []))
    }

    var requests: [CapturedRequest] { state.withLock { $0.requests } }

    func fetch(
        url: URL, method: String, headers: [String: String], etag: String?,
        timeoutTier: HTTPTimeoutTier, proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        try await fetch(
            url: url, method: method, headers: headers, body: nil, etag: etag,
            timeoutTier: timeoutTier, proxyConfig: proxyConfig
        )
    }

    func fetch(
        url: URL, method: String, headers: [String: String], body: Data?, etag: String?,
        timeoutTier: HTTPTimeoutTier, proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        let req = CapturedRequest(url: url.absoluteString, method: method, body: body)
        let handler = state.withLock { box in
            box.requests.append(req)
            return box.handler
        }
        return try handler(req)
    }

    func download(
        url: URL, to destinationURL: URL, headers: [String: String],
        minimumRequiredBytes: Int64?, timeoutTier: HTTPTimeoutTier, proxyConfig: ProxyConfig?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        throw .networkError(detail: "Unexpected download call in OSV tests.")
    }
}

private func makeOSVTestEnv() throws -> (URL, AppPaths, CatalogStore) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-osv-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths.isolated(root: root)
    let db = try DatabaseManager(paths: paths)
    return (root, paths, CatalogStore(databaseManager: db))
}

private func jsonString(_ object: [String: Any]) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return try #require(String(data: data, encoding: .utf8))
}

private func jsonResponse(_ object: [String: Any], status: Int = 200) throws(RackError) -> HTTPResponse {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        throw .jsonDecodeFailed(source: "stub", detail: "Failed to encode stub response.")
    }
    return HTTPResponse(statusCode: status, headers: ["Content-Type": "application/json"], body: data)
}

@Suite("BrewOSVSecurityEngine Tests")
struct BrewOSVSecurityEngineTests {
    @Test("Layer 1 suppresses backported _1 revision and authoritatively deduplicates Layer 2 matches")
    func backportedRevisionSuppressionAndLayer1Dedup() async throws {
        let (root, paths, store) = try makeOSVTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        try store.installedGraph.replaceInventory([
            InstalledInventoryRecord(kind: .formula, token: "libfoo", tap: "homebrew/core", installedVersion: "1.2.3_1")
        ])
        let catalogRec = BrewCatalogRecord(kind: .formula, token: "libfoo", version: "1.2.3_1")
        try store.brewCatalog.upsert(catalogRec)
        try store.brewCatalog.upsertDetails([
            BrewCatalogDetailRecord(
                id: catalogRec.id,
                urlsJSON: try jsonString(["stable": ["https://github.com/Acme/LibFoo/archive/v1.2.3.tar.gz"]])
            )
        ])

        // Layer 1 says BREW-libfoo-CVE-2026-1001 is fixed at 1.2.3_1 (aliases GHSA-dup-1, upstream CVE-2026-1001).
        let advPayload: [String: Any] = [
            "id": "BREW-libfoo-CVE-2026-1001",
            "aliases": ["GHSA-dup-1"],
            "upstream": ["CVE-2026-1001"],
            "summary": "Fixed via revision _1 backport",
            "database_specific": ["severity": "HIGH"],
            "affected": [
                [
                    "package": ["ecosystem": "Homebrew", "name": "libfoo"],
                    "ranges": [["type": "ECOSYSTEM", "events": [["introduced": "0"], ["fixed": "1.2.3_1"]]]],
                ]
            ],
        ]
        try store.brewAdvisories.replaceAll([
            BrewAdvisoryRecord(
                formulaName: "libfoo", vulnID: "BREW-libfoo-CVE-2026-1001", payloadJSON: try jsonString(advPayload)
            )
        ])

        // Also confirm unrevised 1.2.3 is still affected while 1.2.3_1 is fixed.
        let matcher = BrewAdvisoryMatcher(advisoryRepo: store.brewAdvisories)
        #expect(try matcher.match(formulaName: "libfoo", installedVersion: "1.2.3").first?.verdict == .affected)
        #expect(try matcher.match(formulaName: "libfoo", installedVersion: "1.2.3_1").first?.verdict == .fixed)

        // Layer 2 returns GHSA-dup-1 (should be suppressed by Layer 1) + GHSA-new-2 (kept!).
        let dupVuln: [String: Any] = [
            "id": "GHSA-dup-1",
            "modified": "2026-12-01T00:00:00Z",
            "aliases": ["CVE-2026-1001"],
            "affected": [
                [
                    "package": ["ecosystem": "GIT", "name": "https://github.com/acme/libfoo"],
                    "ranges": [["type": "SEMVER", "events": [["introduced": "1.0.0"], ["fixed": "2.0.0"]]]],
                ]
            ],
        ]
        let newVuln: [String: Any] = [
            "id": "GHSA-new-2",
            "modified": "2026-12-02T00:00:00Z",
            "summary": "New upstream issue",
            "affected": [
                [
                    "package": ["ecosystem": "GIT", "name": "https://github.com/acme/libfoo"],
                    "ranges": [["type": "SEMVER", "events": [["introduced": "1.0.0"], ["last_affected": "1.9.0"]]]],
                    "ecosystem_specific": ["severity": "MEDIUM"],
                ]
            ],
        ]
        let dupVulnData = try JSONSerialization.data(withJSONObject: dupVuln, options: [.sortedKeys])
        let newVulnData = try JSONSerialization.data(withJSONObject: newVuln, options: [.sortedKeys])
        let fetcher = OSVStubHTTPFetcher { req throws(RackError) -> HTTPResponse in
            if req.url.hasSuffix("/querybatch") {
                return try jsonResponse([
                    "results": [
                        [
                            "vulns": [
                                ["id": "GHSA-dup-1", "modified": "2026-12-01T00:00:00Z"],
                                ["id": "GHSA-new-2", "modified": "2026-12-02T00:00:00Z"],
                            ]
                        ]
                    ]
                ])
            }
            if req.url.hasSuffix("/vulns/GHSA-dup-1") {
                return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: dupVulnData)
            }
            if req.url.hasSuffix("/vulns/GHSA-new-2") {
                return HTTPResponse(statusCode: 200, headers: ["Content-Type": "application/json"], body: newVulnData)
            }
            throw .networkError(detail: "Unexpected URL \(req.url)")
        }

        let engine = BrewOSVSecurityEngine(
            paths: paths, catalogStore: store,
            osvClient: BrewOSVBatchClient(httpFetcher: fetcher, osvCacheRepo: store.osvCache)
        )
        let report = try await engine.scanInstalledFormulae()
        #expect(report.scannedFormulaCount == 1)
        #expect(report.findings.count == 2)
        let brewFinding = report.findings.first(where: { $0.vulnID == "BREW-libfoo-CVE-2026-1001" })
        #expect(brewFinding?.status == .fixed)
        #expect(report.findings.first(where: { $0.vulnID == "GHSA-dup-1" }) == nil)
        let osvFinding = report.findings.first(where: { $0.vulnID == "GHSA-new-2" })
        #expect(osvFinding?.status == .affected)
        #expect(osvFinding?.source == .osv)
        #expect(report.osvNetworkFetches == 2)

        // Incremental cached rescan hits osv_advisories_cache with 0 detail GETs and finishes < 300 ms.
        let cachedReport = try await engine.scanInstalledFormulae()
        #expect(cachedReport.osvCacheHits == 2)
        #expect(cachedReport.osvNetworkFetches == 0)
        #expect(cachedReport.durationMS < 300)
    }

    @Test("patches_resolves_json requires exact version equality AND type==security, plus unverifiedCommitRange")
    func patchGuardAndCommitRangeLabeling() async throws {
        let (root, paths, store) = try makeOSVTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let matching = BrewCatalogRecord(kind: .formula, token: "alpha", version: "2.0.0")
        let mismatched = BrewCatalogRecord(kind: .formula, token: "beta", version: "2.1.0")
        try store.brewCatalog.upsert(matching)
        try store.brewCatalog.upsert(mismatched)
        let patchesJSON = try String(
            decoding: JSONSerialization.data(withJSONObject: [
                ["resolves": [["type": "security", "id": "CVE-2026-2001"], ["type": "bug", "id": "CVE-2026-2002"]]]
            ]),
            as: UTF8.self
        )
        try store.brewCatalog.upsertDetails([
            BrewCatalogDetailRecord(id: matching.id, patchesResolvesJSON: patchesJSON),
            BrewCatalogDetailRecord(id: mismatched.id, patchesResolvesJSON: patchesJSON),
        ])
        try store.installedGraph.replaceInventory([
            InstalledInventoryRecord(kind: .formula, token: "alpha", tap: "homebrew/core", installedVersion: "2.0.0"),
            InstalledInventoryRecord(kind: .formula, token: "beta", tap: "homebrew/core", installedVersion: "2.0.0"),
        ])

        func adv(_ formula: String, _ id: String, _ alias: String, gitOnly: Bool = false) throws -> BrewAdvisoryRecord {
            let range: [String: Any] =
                gitOnly
                ? ["type": "GIT", "events": [["introduced": "deadbeef"], ["fixed": "cafebabe"]]]
                : ["type": "ECOSYSTEM", "events": [["introduced": "0"], ["fixed": "3.0.0"]]]
            return BrewAdvisoryRecord(
                formulaName: formula, vulnID: id,
                payloadJSON: try jsonString([
                    "id": id, "aliases": [alias],
                    "affected": [["package": ["ecosystem": "Homebrew", "name": formula], "ranges": [range]]],
                ])
            )
        }
        try store.brewAdvisories.replaceAll([
            try adv("alpha", "BREW-alpha-1", "CVE-2026-2001"),
            try adv("alpha", "BREW-alpha-2", "CVE-2026-2002"),
            try adv("alpha", "BREW-alpha-git", "CVE-2026-2003", gitOnly: true),
            try adv("beta", "BREW-beta-1", "CVE-2026-2001"),
        ])

        let engine = BrewOSVSecurityEngine(paths: paths, catalogStore: store)
        let report = try await engine.scanInstalledFormulae()
        let byID = Dictionary(uniqueKeysWithValues: report.findings.map { ($0.vulnID, $0.status) })
        #expect(byID["BREW-alpha-1"] == .patched)
        #expect(byID["BREW-alpha-2"] == .affected)
        #expect(byID["BREW-alpha-git"] == .unverifiedCommitRange)
        #expect(byID["BREW-beta-1"] == .affected)
    }

    @Test("SBOM extraction normalizes GitHub/PyPI, skips CPAN, and querybatch paginates > 1000 chunks")
    func sbomExtractionAndBatchPagination() async throws {
        let (root, paths, store) = try makeOSVTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let formulaDir = paths.homebrewCellarURL.appendingPathComponent("demo", isDirectory: true)
        let verDir = formulaDir.appendingPathComponent("1.0.0", isDirectory: true)
        try FileManager.default.createDirectory(at: verDir, withIntermediateDirectories: true)
        let sbom: [String: Any] = [
            "packages": [
                [
                    "SPDXID": "SPDXRef-Archive-demo-src",
                    "downloadLocation": "https://github.com/ExampleOrg/Demo_Repo.git",
                    "externalRefs": [
                        ["referenceType": "purl", "referenceLocator": "pkg:brew/homebrew/core/demo@1.0.0"],
                        ["referenceType": "purl", "referenceLocator": "pkg:pypi/My_Pkg.Name@1.0.0"],
                        ["referenceType": "purl", "referenceLocator": "pkg:cpan/Image-ExifTool@12.0"],
                        ["referenceType": "purl", "referenceLocator": "pkg:cargo/ripgrep@14.0.0"],
                        ["referenceType": "purl", "referenceLocator": "pkg:npm/%40scope/pkg@1.0.0"],
                        ["referenceType": "purl", "referenceLocator": "pkg:golang/github.com/a/b@1.0.0"],
                        ["referenceType": "purl", "referenceLocator": "pkg:gem/rails@7.0.0"],
                    ],
                ],
                [
                    "SPDXID": "SPDXRef-Ignored-Other",
                    "downloadLocation": "https://github.com/ignored/ignored/archive/1.0.tar.gz",
                ],
            ]
        ]
        try JSONSerialization.data(withJSONObject: sbom)
            .write(to: verDir.appendingPathComponent("sbom.spdx.json"))

        let extracted = BrewOSVBatchClient.extractIdentities(
            cellarFormulaURL: formulaDir, installedVersion: "1.0.0",
            urlsJSON: try jsonString(["stable": ["https://metacpan.org/pod/Foo"]])
        )
        #expect(extracted.contains(BrewUpstreamIdentity(ecosystem: "PyPI", packageName: "my-pkg-name")))
        #expect(
            extracted.contains(
                BrewUpstreamIdentity(ecosystem: "GIT", packageName: "https://github.com/exampleorg/demo_repo")
            )
        )
        #expect(extracted.contains(BrewUpstreamIdentity(ecosystem: "crates.io", packageName: "ripgrep")))
        #expect(extracted.contains(BrewUpstreamIdentity(ecosystem: "npm", packageName: "@scope/pkg")))
        #expect(extracted.contains(BrewUpstreamIdentity(ecosystem: "RubyGems", packageName: "rails")))
        #expect(!extracted.contains(where: { $0.ecosystem.caseInsensitiveCompare("GitHub") == .orderedSame }))
        #expect(!extracted.contains(where: { $0.ecosystem.caseInsensitiveCompare("CPAN") == .orderedSame }))
        #expect(!extracted.contains(where: { $0.packageName.contains("ignored") }))

        // Fallback URL classification (PyPI wheel/sdist + CPAN skip)
        let fallback = BrewOSVBatchClient.extractIdentities(
            cellarFormulaURL: nil, installedVersion: "1.0.0",
            urlsJSON: try jsonString([
                "stable": [
                    "https://files.pythonhosted.org/packages/x/Flask_Cors-4.0.0.tar.gz",
                    "https://cpan.org/authors/id/A/AB/Foo-1.0.tar.gz",
                ]
            ])
        )
        #expect(fallback == [BrewUpstreamIdentity(ecosystem: "PyPI", packageName: "flask-cors")])

        // Pagination + >1000 chunk split (1002 queries => 2 chunks, first slot paginates via next_page_token).
        let fetcher = OSVStubHTTPFetcher { req throws(RackError) -> HTTPResponse in
            if req.url.hasSuffix("/querybatch") {
                let obj = try? JSONSerialization.jsonObject(with: req.body ?? Data()) as? [String: Any]
                let queries = (obj?["queries"] as? [[String: Any]]) ?? []
                if queries.count == 1, queries.first?["page_token"] as? String == "p2" {
                    return try jsonResponse([
                        "results": [["vulns": [["id": "OSV-PAGE-2", "modified": "2026-12-02T00:00:00Z"]]]]
                    ])
                }
                let results: [[String: Any]] = queries.enumerated().map { idx, _ in
                    if queries.count == 1_000 && idx == 0 {
                        return [
                            "vulns": [["id": "OSV-PAGE-1", "modified": "2026-12-01T00:00:00Z"]],
                            "next_page_token": "p2",
                        ]
                    }
                    return ["vulns": []]
                }
                return try jsonResponse(["results": results])
            }
            let id = String(req.url.split(separator: "/").last ?? "OSV-UNKNOWN")
            return try jsonResponse([
                "id": id, "modified": id == "OSV-PAGE-1" ? "2026-12-01T00:00:00Z" : "2026-12-02T00:00:00Z",
            ])
        }
        let client = BrewOSVBatchClient(httpFetcher: fetcher, osvCacheRepo: store.osvCache)
        let batch = (0..<1_002).map { BrewUpstreamIdentity(ecosystem: "PyPI", packageName: "pkg-\($0)") }
        let outcome = try await client.queryBatch(identities: batch)
        #expect(outcome.recordsBySlot.count == 1_002)
        #expect(outcome.recordsBySlot[0].map { $0.id } == ["OSV-PAGE-1", "OSV-PAGE-2"])
        #expect(outcome.networkFetches == 2)
        #expect(fetcher.requests.filter { $0.url.hasSuffix("/querybatch") }.count == 3)
    }

    @Test("Advisory matcher handles versions list, limit, notApplicable, tie-break, v-prefix, and client edge cases")
    func matcherAndClientEdgeCases() async throws {
        let (root, _, store) = try makeOSVTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let advisories: [BrewAdvisoryRecord] = [
            BrewAdvisoryRecord(
                formulaName: "edge", vulnID: "BREW-versions",
                payloadJSON: try jsonString([
                    "id": "BREW-versions",
                    "affected": [
                        [
                            "package": ["ecosystem": "Homebrew", "name": "edge"],
                            "versions": ["v1.5.0"],
                            "database_specific": ["severity": "low"],
                        ]
                    ],
                ])
            ),
            BrewAdvisoryRecord(
                formulaName: "edge", vulnID: "BREW-limit",
                payloadJSON: try jsonString([
                    "id": "BREW-limit",
                    "affected": [
                        [
                            "package": ["ecosystem": "Homebrew", "name": "edge"],
                            "ranges": [
                                [
                                    "type": "ECOSYSTEM",
                                    "events": [["introduced": "2.0.0"], ["limit": "3.0.0"]],
                                ]
                            ],
                        ],
                        [
                            "package": ["ecosystem": "Homebrew", "name": "edge"],
                            "ranges": [
                                [
                                    "type": "ECOSYSTEM",
                                    "events": [["introduced": "2.0.0"], ["fixed": "3.0.0"]],
                                ]
                            ],
                        ],
                    ],
                ])
            ),
            BrewAdvisoryRecord(
                formulaName: "edge", vulnID: "BREW-open-limit",
                payloadJSON: try jsonString([
                    "id": "BREW-open-limit",
                    "affected": [
                        [
                            "package": ["ecosystem": "Homebrew", "name": "edge"],
                            "ranges": [
                                ["type": "ECOSYSTEM", "events": [["introduced": "1.0.0"], ["limit": "*"]]]
                            ],
                        ]
                    ],
                ])
            ),
            BrewAdvisoryRecord(
                formulaName: "edge", vulnID: "BREW-empty",
                payloadJSON: try jsonString(["id": "BREW-empty", "affected": []])
            ),
        ]
        try store.brewAdvisories.replaceAll(advisories)
        let matcher = BrewAdvisoryMatcher(advisoryRepo: store.brewAdvisories)

        let at15 = Dictionary(
            uniqueKeysWithValues: try matcher.match(formulaName: "edge", installedVersion: "1.5.0").map {
                ($0.vulnID, $0)
            }
        )
        #expect(at15["BREW-versions"]?.verdict == .affected)
        #expect(at15["BREW-versions"]?.severity == "LOW")
        #expect(at15["BREW-limit"]?.verdict == .notApplicable)
        #expect(at15["BREW-open-limit"]?.verdict == .affected)
        #expect(at15["BREW-empty"]?.verdict == .uncomparable)

        let at30 = Dictionary(
            uniqueKeysWithValues: try matcher.match(formulaName: "edge", installedVersion: "3.0.0").map {
                ($0.vulnID, $0)
            }
        )
        #expect(at30["BREW-limit"]?.verdict == .fixed)
        #expect(at30["BREW-limit"]?.fixedIn == nil)
        #expect(BrewAdvisoryMatcher.compareVersions("vv1.0", "vv1.0") == .orderedSame)

        // Client empty batch + malformed response + single-string urlsJSON fallback.
        let single = BrewOSVBatchClient.extractIdentities(
            cellarFormulaURL: nil, installedVersion: "1.0.0",
            urlsJSON: try jsonString(["stable": "https://codeload.github.com/Org/Repo/tar.gz/v1.0.0"])
        )
        #expect(single == [BrewUpstreamIdentity(ecosystem: "GIT", packageName: "https://github.com/org/repo")])

        let emptyClient = BrewOSVBatchClient(
            httpFetcher: OSVStubHTTPFetcher { _ throws(RackError) -> HTTPResponse in
                try jsonResponse(["results": []])
            },
            osvCacheRepo: store.osvCache
        )
        let emptyOutcome = try await emptyClient.queryBatch(identities: [])
        #expect(emptyOutcome.recordsBySlot.isEmpty)
        await #expect(throws: RackError.self) {
            try await emptyClient.queryBatch(identities: single)
        }
    }

    @Test(
        "P0-7/P1-1/P1-2/P3: revision pkg_version, GIT repo matching, base version, empty events, ID split & validation")
    func osvHardeningRegressions() async throws {
        let (root, paths, store) = try makeOSVTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        // P0-7: revision > 0 requires "<version>_<revision>" exact match for patch suppression.
        let patchesJSON = try String(
            decoding: JSONSerialization.data(withJSONObject: [
                [
                    "resolves": [
                        ["type": "security", "id": "CVE-2026-3001"], ["type": "security", "id": "CVE-2026-UP"],
                    ]
                ]
            ]),
            as: UTF8.self
        )
        #expect(
            BrewOSVSecurityEngine.extractSecurityPatchedIDs(
                patchesJSON: patchesJSON, installedVersion: "1.2.3", catalogVersion: "1.2.3", catalogRevision: 1
            ).isEmpty
        )
        #expect(
            BrewOSVSecurityEngine.extractSecurityPatchedIDs(
                patchesJSON: patchesJSON, installedVersion: "1.2.3_1", catalogVersion: "1.2.3", catalogRevision: 1
            ) == ["CVE-2026-3001", "CVE-2026-UP"]
        )
        #expect(
            BrewOSVSecurityEngine.extractSecurityPatchedIDs(
                patchesJSON: patchesJSON, installedVersion: "1.2.3", catalogVersion: "1.2.3", catalogRevision: 0
            ) == ["CVE-2026-3001", "CVE-2026-UP"]
        )

        let unrevCat = BrewCatalogRecord(kind: .formula, token: "gamma", version: "1.2.3", revision: 1)
        let revCat = BrewCatalogRecord(kind: .formula, token: "delta", version: "1.2.3", revision: 1)
        try store.brewCatalog.upsert(unrevCat)
        try store.brewCatalog.upsert(revCat)
        try store.brewCatalog.upsertDetails([
            BrewCatalogDetailRecord(
                id: unrevCat.id,
                urlsJSON: try jsonString(["stable": ["https://github.com/Acme/Gamma/archive/v1.2.3.tar.gz"]]),
                patchesResolvesJSON: patchesJSON
            ),
            BrewCatalogDetailRecord(id: revCat.id, patchesResolvesJSON: patchesJSON),
        ])
        try store.installedGraph.replaceInventory([
            InstalledInventoryRecord(kind: .formula, token: "gamma", tap: "homebrew/core", installedVersion: "1.2.3"),
            InstalledInventoryRecord(kind: .formula, token: "delta", tap: "homebrew/core", installedVersion: "1.2.3_1"),
        ])

        // P1-2: `upstream` deduplicates Layer 2 against Layer 1 but does NOT trigger patch suppression.
        try store.brewAdvisories.replaceAll([
            BrewAdvisoryRecord(
                formulaName: "gamma", vulnID: "BREW-gamma-1",
                payloadJSON: try jsonString([
                    "id": "BREW-gamma-1",
                    "upstream": ["CVE-2026-UP"],
                    "affected": [
                        [
                            "package": ["ecosystem": "Homebrew", "name": "gamma"],
                            "ranges": [["type": "ECOSYSTEM", "events": [["introduced": "0"], ["fixed": "2.0.0"]]]],
                        ]
                    ],
                ])
            ),
            BrewAdvisoryRecord(
                formulaName: "delta", vulnID: "BREW-delta-up",
                payloadJSON: try jsonString([
                    "id": "BREW-delta-up",
                    "upstream": ["CVE-2026-UP"],
                    "affected": [
                        [
                            "package": ["ecosystem": "Homebrew", "name": "delta"],
                            "ranges": [["type": "ECOSYSTEM", "events": [["introduced": "0"], ["fixed": "2.0.0"]]]],
                        ]
                    ],
                ])
            ),
            BrewAdvisoryRecord(
                formulaName: "delta", vulnID: "BREW-delta-alias",
                payloadJSON: try jsonString([
                    "id": "BREW-delta-alias",
                    "aliases": ["CVE-2026-3001"],
                    "affected": [
                        [
                            "package": ["ecosystem": "Homebrew", "name": "delta"],
                            "ranges": [["type": "ECOSYSTEM", "events": [["introduced": "0"], ["fixed": "2.0.0"]]]],
                        ]
                    ],
                ])
            ),
        ])

        // P1-1 + P1-2: Layer 2 emits GIT URL, dedups via upstream, and compares base version (1.2.3, not 1.2.3_1).
        let fetcher = OSVStubHTTPFetcher { req throws(RackError) -> HTTPResponse in
            if req.url.hasSuffix("/querybatch") {
                let obj = try? JSONSerialization.jsonObject(with: req.body ?? Data()) as? [String: Any]
                let queries = (obj?["queries"] as? [[String: Any]]) ?? []
                let pkg = queries.first?["package"] as? [String: Any]
                #expect(pkg?["ecosystem"] as? String == "GIT")
                #expect(pkg?["name"] as? String == "https://github.com/acme/gamma")
                return try jsonResponse([
                    "results": [
                        [
                            "vulns": [
                                ["id": "OSV-DUP-UP", "modified": "2026-12-01T00:00:00Z"],
                                ["id": "OSV-BASE-VER", "modified": "2026-12-01T00:00:00Z"],
                            ]
                        ]
                    ]
                ])
            }
            if req.url.hasSuffix("/vulns/OSV-DUP-UP") {
                return try jsonResponse([
                    "id": "OSV-DUP-UP", "modified": "2026-12-01T00:00:00Z", "aliases": ["CVE-2026-UP"],
                    "affected": [
                        [
                            "ranges": [
                                [
                                    "type": "SEMVER", "repo": "https://github.com/Acme/Gamma.git",
                                    "events": [["introduced": "0"], ["fixed": "9.0.0"]],
                                ]
                            ]
                        ]
                    ],
                ])
            }
            if req.url.hasSuffix("/vulns/OSV-BASE-VER") {
                return try jsonResponse([
                    "id": "OSV-BASE-VER", "modified": "2026-12-01T00:00:00Z",
                    "affected": [
                        [
                            "ranges": [
                                [
                                    "type": "SEMVER", "repo": "https://github.com/acme/gamma/",
                                    "events": [["introduced": "0"], ["last_affected": "1.2.3"]],
                                ]
                            ]
                        ]
                    ],
                ])
            }
            throw .networkError(detail: "Unexpected URL \(req.url)")
        }
        let engine = BrewOSVSecurityEngine(
            paths: paths, catalogStore: store,
            osvClient: BrewOSVBatchClient(httpFetcher: fetcher, osvCacheRepo: store.osvCache)
        )
        let report = try await engine.scanInstalledFormulae()
        let statusByID = Dictionary(uniqueKeysWithValues: report.findings.map { ($0.vulnID, $0.status) })
        #expect(statusByID["BREW-gamma-1"] == .affected)
        #expect(statusByID["BREW-delta-up"] == .affected)
        #expect(statusByID["BREW-delta-alias"] == .patched)
        #expect(statusByID["OSV-DUP-UP"] == nil)
        #expect(statusByID["OSV-BASE-VER"] == .affected)

        // Verify Layer 2 strips `_1` revision when evaluating last_affected: "1.2.3".
        let lastAffectedObj: [String: Any] = [
            "affected": [
                [
                    "ranges": [
                        [
                            "type": "SEMVER", "repo": "https://github.com/acme/gamma.git",
                            "events": [["introduced": "0"], ["last_affected": "1.2.3"]],
                        ]
                    ]
                ]
            ]
        ]
        #expect(
            BrewAdvisoryMatcher.evaluateOSVObject(
                lastAffectedObj, ecosystem: "GIT", packageName: "https://github.com/acme/gamma",
                installedVersion: BrewVersionComparator.parse("1.2.3_1").base
            ).verdict == .affected
        )
        #expect(
            BrewAdvisoryMatcher.evaluateOSVObject(
                lastAffectedObj, ecosystem: "GIT", packageName: "https://github.com/other/repo",
                installedVersion: "1.2.3"
            ).verdict == .uncomparable
        )

        // P1-2: sawGitOnly + non-matching comparable range returns .unverifiedCommitRange; empty events -> .uncomparable.
        let mixedGitObj: [String: Any] = [
            "affected": [
                [
                    "ranges": [
                        ["type": "GIT", "repo": "https://github.com/acme/gamma", "events": [["introduced": "abc"]]],
                        ["type": "SEMVER", "events": [["introduced": "2.0.0"], ["fixed": "3.0.0"]]],
                    ]
                ]
            ]
        ]
        #expect(
            BrewAdvisoryMatcher.evaluateOSVObject(
                mixedGitObj, ecosystem: "GIT", packageName: "https://github.com/acme/gamma",
                installedVersion: "1.0.0"
            ).verdict == .unverifiedCommitRange
        )
        let emptyEventsObj: [String: Any] = [
            "affected": [
                ["package": ["ecosystem": "PyPI", "name": "demo"], "ranges": [["type": "ECOSYSTEM", "events": []]]]
            ]
        ]
        #expect(
            BrewAdvisoryMatcher.evaluateOSVObject(
                emptyEventsObj, ecosystem: "PyPI", packageName: "demo", installedVersion: "1.0.0"
            ).verdict == .uncomparable
        )
        let openIntroObj: [String: Any] = [
            "affected": [
                [
                    "package": ["ecosystem": "PyPI", "name": "demo"],
                    "ranges": [["type": "ECOSYSTEM", "events": [["introduced": "0"]]]],
                ]
            ]
        ]
        #expect(
            BrewAdvisoryMatcher.evaluateOSVObject(
                openIntroObj, ecosystem: "PyPI", packageName: "demo", installedVersion: "1.0.0"
            ).verdict == .affected
        )

        // P3: strict vuln ID validation, PyPI lastIndex(of: "-") + wheel parsing, and npm %40 decoding.
        for badID in ["", ".", "..", "a/b", "a\\b", "../secret", "GHSA?x=1", "GHSA#frag", "GHSA%2F1", " GHSA-1"] {
            #expect(!BrewOSVBatchClient.isValidVulnID(badID))
        }
        #expect(BrewOSVBatchClient.isValidVulnID("GHSA-1234-abcd-5678"))
        #expect(BrewOSVBatchClient.isValidVulnID("ALSA-2026.1"))

        let traversalClient = BrewOSVBatchClient(
            httpFetcher: OSVStubHTTPFetcher { _ throws(RackError) -> HTTPResponse in
                try jsonResponse(["results": [["vulns": [["id": "../admin", "modified": "2026-12-01T00:00:00Z"]]]]])
            },
            osvCacheRepo: store.osvCache
        )
        await #expect(throws: RackError.self) {
            _ = try await traversalClient.queryBatch(
                identities: [BrewUpstreamIdentity(ecosystem: "PyPI", packageName: "demo")]
            )
        }

        let pypiEdge = BrewOSVBatchClient.extractIdentities(
            cellarFormulaURL: nil, installedVersion: "1.0.0",
            urlsJSON: try jsonString([
                "stable": [
                    "https://files.pythonhosted.org/packages/a/py-2fa-1.0.0.tar.gz",
                    "https://files.pythonhosted.org/packages/b/foo-3d-2.1.0.tar.gz",
                    "https://files.pythonhosted.org/packages/c/Flask_Cors-4.0.0-py3-none-any.whl",
                ]
            ])
        )
        #expect(
            pypiEdge == [
                BrewUpstreamIdentity(ecosystem: "PyPI", packageName: "py-2fa"),
                BrewUpstreamIdentity(ecosystem: "PyPI", packageName: "foo-3d"),
                BrewUpstreamIdentity(ecosystem: "PyPI", packageName: "flask-cors"),
            ]
        )
    }
}
