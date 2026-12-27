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
                    "package": ["ecosystem": "GitHub", "name": "acme/libfoo"],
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
                    "package": ["ecosystem": "GitHub", "name": "acme/libfoo"],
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
        #expect(extracted.contains(BrewUpstreamIdentity(ecosystem: "GitHub", packageName: "exampleorg/demo_repo")))
        #expect(extracted.contains(BrewUpstreamIdentity(ecosystem: "crates.io", packageName: "ripgrep")))
        #expect(extracted.contains(BrewUpstreamIdentity(ecosystem: "RubyGems", packageName: "rails")))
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
        #expect(single == [BrewUpstreamIdentity(ecosystem: "GitHub", packageName: "org/repo")])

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
}
