import Foundation
import Security
import Synchronization
import Testing

@testable import RackCore

private struct StubDownloadStep: Sendable {
    let payload: Data?
    let statusCode: Int
    let etag: String?
    let error: RackError?
}

private final class IngestorStubHTTPFetcher: HTTPFetching, Sendable {
    struct RequestRecord: Sendable {
        let url: URL
        let etag: String?
    }

    private let state: Mutex<(steps: [String: [StubDownloadStep]], requests: [RequestRecord])>

    init(steps: [String: [StubDownloadStep]]) {
        self.state = Mutex((steps, []))
    }

    var recordedRequests: [RequestRecord] {
        state.withLock { $0.requests }
    }

    func fetch(
        url: URL, method: String, headers: [String: String], etag: String?,
        timeoutTier: HTTPTimeoutTier, proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        throw .networkError(detail: "Unexpected fetch call for \(url.absoluteString).")
    }

    func download(
        url: URL, to destinationURL: URL, headers: [String: String],
        minimumRequiredBytes: Int64?, timeoutTier: HTTPTimeoutTier, proxyConfig: ProxyConfig?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        let etag = EphemeralHTTPFetcher.headerValue("If-None-Match", in: headers)
        let next = state.withLock { box -> StubDownloadStep? in
            box.requests.append(RequestRecord(url: url, etag: etag))
            let key = url.absoluteString
            guard var queue = box.steps[key], !queue.isEmpty else { return nil }
            let item = queue.removeFirst()
            box.steps[key] = queue
            return item
        }
        guard let step = next else {
            throw .networkError(detail: "No stubbed response for \(url.absoluteString).")
        }
        if let error = step.error { throw error }
        if step.statusCode == 304 {
            return HTTPDownloadResult(fileURL: destinationURL, statusCode: 304, etag: step.etag, bytesWritten: 0)
        }
        let body = step.payload ?? Data()
        do {
            try FileManager.default.createDirectory(
                at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try body.write(to: destinationURL, options: .atomic)
        } catch {
            throw .ioError(path: destinationURL.path, detail: error.localizedDescription)
        }
        return HTTPDownloadResult(
            fileURL: destinationURL, statusCode: step.statusCode, etag: step.etag, bytesWritten: Int64(body.count)
        )
    }
}

private func loadIngestorFixture(_ filename: String) throws -> Data {
    guard let url = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "Fixtures") else {
        throw RackError.ioError(path: "Fixtures/\(filename)", detail: "Fixture missing.")
    }
    return try Data(contentsOf: url)
}

private func makeIsolatedIngestorEnv() throws -> (URL, AppPaths, DatabaseManager, CatalogStore) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-ingestor-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths.isolated(root: root)
    let dbManager = try DatabaseManager(paths: paths)
    let catalogStore = CatalogStore(databaseManager: dbManager)
    return (root, paths, dbManager, catalogStore)
}

private func fixedReferenceDate() -> Date {
    // 2026-12-27T12:00:00Z
    Date(timeIntervalSince1970: 1_798_372_800)
}

private func makeBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func base64URLDecode(_ raw: String) -> Data? {
    BrewJSONByteScanner.base64URLDecode(raw)
}

@Suite("BrewCatalogIngestor Tests")
struct BrewCatalogIngestorTests {
    @Test("Offline cold-start verifies PS512 JWS and ingests cached bottle tag")
    func offlineColdStartFromLocalCache() throws {
        let (root, paths, _, store) = try makeIsolatedIngestorEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let jwsData = try loadIngestorFixture("packages_sample.jws.json")
        let pubPEM = try loadIngestorFixture("test_homebrew_pub.pem")
        try FileManager.default.createDirectory(at: paths.brewInternalAPIDirURL, withIntermediateDirectories: true)
        let localURL = paths.brewInternalAPIDirURL.appendingPathComponent("packages.arm64_sequoia.jws.json")
        try jwsData.write(to: localURL)

        let fetcher = IngestorStubHTTPFetcher(steps: [:])
        let ingestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: fetcher, catalogStore: store, publicKeyPEM: pubPEM,
            bottleTags: ["arm64_tahoe", "arm64_sequoia"], batchSize: 2, nowProvider: fixedReferenceDate
        )

        let result = try awaitSync(ingestor)
        #expect(result.outcome == .coldStartedLocal)
        #expect(result.bottleTag == "arm64_sequoia")
        #expect(result.usedTagFallback)
        #expect(result.formulaCount == 5)
        #expect(result.caskCount == 2)
        #expect(result.executableCount == 6)
        #expect(fetcher.recordedRequests.isEmpty)

        let sync = try store.syncStates.state(for: .brewPackages)
        #expect(sync?.endpointURL == localURL.absoluteString)
        #expect(sync?.schemaFallbackUsed == true)
        #expect(sync?.recordCount == 7)
    }

    @Test("Remote ingest expands all 4 placeholders, normalizes Ruby symbols, and populates detail & executables")
    func remoteIngestNormalizationAndDetails() async throws {
        let (root, paths, _, store) = try makeIsolatedIngestorEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let jwsData = try loadIngestorFixture("packages_sample.jws.json")
        let pubPEM = try loadIngestorFixture("test_homebrew_pub.pem")
        let endpoint = "https://formulae.brew.sh/api/internal/packages.arm64_tahoe.jws.json"
        let fetcher = IngestorStubHTTPFetcher(steps: [
            endpoint: [StubDownloadStep(payload: jwsData, statusCode: 200, etag: "\"etag-v1\"", error: nil)]
        ])
        let ingestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: fetcher, catalogStore: store, publicKeyPEM: pubPEM,
            bottleTags: ["arm64_tahoe"], batchSize: 2, nowProvider: fixedReferenceDate
        )

        let result = try await ingestor.syncPackages()
        #expect(result.outcome == .ingested)
        #expect(result.etag == "\"etag-v1\"")
        #expect(result.formulaCount == 5)
        #expect(result.caskCount == 2)
        #expect(result.executableCount == 6)

        // jq: Unicode + surrogate pair escape + executables + hex ruby_source_checksum
        let jq = try #require(try store.brewCatalog.record(kind: .formula, token: "jq"))
        #expect(jq.desc == "Lightweight JSON processor é 🚀")
        let jqDetail = try #require(try store.brewCatalog.detail(forID: jq.id))
        #expect(jqDetail.rubySourceSHA256 == String(repeating: "a", count: 64))
        #expect(jqDetail.tapGitHead == String(repeating: "1", count: 40))
        #expect(jqDetail.dependenciesJSON == "[\"oniguruma\"]")
        #expect(jqDetail.buildDependenciesJSON == nil)

        // ripgrep: aliases + formula_renames + :build dependency split
        let rg = try #require(try store.brewCatalog.record(kind: .formula, token: "ripgrep"))
        #expect(rg.aliasesText == "rg")
        #expect(rg.oldnamesText == "ripgrep-old")
        let rgDetail = try #require(try store.brewCatalog.detail(forID: rg.id))
        #expect(rgDetail.dependenciesJSON == "[\"pcre2\"]")
        #expect(rgDetail.buildDependenciesJSON == "[{\"rust\":\"build\"}]")

        // openssl@3: keg_only, version_scheme, revision, future deprecation date, service, placeholders
        let openssl = try #require(try store.brewCatalog.record(kind: .formula, token: "openssl@3"))
        #expect(openssl.kegOnly)
        #expect(openssl.versionScheme == 1)
        #expect(openssl.revision == 2)
        #expect(openssl.hasService)
        #expect(!openssl.deprecated)
        let opensslDetail = try #require(try store.brewCatalog.detail(forID: openssl.id))
        let caveats = try #require(opensslDetail.caveats)
        #expect(caveats.contains("Prefix=\(paths.homebrewPrefixURL.path)"))
        #expect(caveats.contains("Cellar=\(paths.homebrewCellarURL.path)"))
        #expect(caveats.contains("Home=\(paths.homeDirectoryURL.path)/.openssl"))
        #expect(!caveats.contains("//\(paths.homeDirectoryURL.path.dropFirst())"))
        #expect(opensslDetail.kegOnlyReasonJSON == "[\"versioned_formula\"]")
        #expect(opensslDetail.patchesResolvesJSON == "[\"DATA\"]")
        #expect(opensslDetail.dependenciesJSON == "[{\"ca-certificates\":\"no_linkage\"}]")
        #expect(opensslDetail.conflictsJSON?.contains("\"because\"") == true)
        #expect(opensslDetail.serviceMetaJSON?.contains("\"run_type\"") == true)
        #expect(opensslDetail.serviceMetaJSON?.contains(paths.homebrewPrefixURL.path) == true)

        // node: runtimeOwner + array :build dep tag
        let node = try #require(try store.brewCatalog.record(kind: .formula, token: "node"))
        #expect(node.runtimeOwner == "vfox")
        let nodeDetail = try #require(try store.brewCatalog.detail(forID: node.id))
        #expect(nodeDetail.buildDependenciesJSON?.contains("cmake") == true)
        #expect(nodeDetail.dependenciesJSON == "[\"libuv\"]")

        // legacy-tool: past deprecate/disable dates + formula_aliases
        let legacy = try #require(try store.brewCatalog.record(kind: .formula, token: "legacy-tool"))
        #expect(legacy.deprecated)
        #expect(legacy.disabled)
        #expect(legacy.aliasesText == "lt")

        // visual-studio-code: :latest, auto_updates, cask_renames, $APPDIR & /$HOME
        let vscode = try #require(try store.brewCatalog.record(kind: .cask, token: "visual-studio-code"))
        #expect(vscode.autoUpdates)
        #expect(vscode.version == "latest")
        #expect(vscode.displayName == "Microsoft Visual Studio Code")
        #expect(vscode.oldnamesText == "vscode")
        #expect(!vscode.hasPkgArtifact)
        let vscodeDetail = try #require(try store.brewCatalog.detail(forID: vscode.id))
        #expect(vscodeDetail.rubySourceSHA256 == String(repeating: "c", count: 64))
        #expect(vscodeDetail.tapGitHead == String(repeating: "2", count: 40))
        #expect(vscodeDetail.dependenciesJSON == "{\"macos\":\"any\"}")
        #expect(vscodeDetail.conflictsJSON == "{\"cask\":[\"vscodium\"]}")
        #expect(vscodeDetail.urlsJSON?.contains("\"no_check\"") == true)
        #expect(vscodeDetail.urlsJSON?.contains("\"verified\"") == true)
        #expect(vscodeDetail.caveats?.contains(paths.homebrewCaskAppDirURL.path) == true)
        #expect(vscodeDetail.caveats?.contains("\(paths.homeDirectoryURL.path)/.vscode") == true)
        #expect(vscodeDetail.caskArtifactsJSON?.contains(paths.homebrewCaskAppDirURL.path) == true)
        #expect(vscodeDetail.caskArtifactsJSON?.contains("\(paths.homeDirectoryURL.path)/.vscode") == true)

        // sample-pkg-tool: :pkg artifact + dateless deprecate_args
        let pkgTool = try #require(try store.brewCatalog.record(kind: .cask, token: "sample-pkg-tool"))
        #expect(pkgTool.hasPkgArtifact)
        #expect(pkgTool.deprecated)

        // Executables lookup
        #expect(try store.brewCatalog.formulaeProviding(executable: "openssl") == ["openssl@3"])
        #expect(try store.brewCatalog.formulaeProviding(executable: "rg") == ["ripgrep"])
        #expect(try store.brewCatalog.formulaeProviding(executable: "jq") == ["jq"])
    }

    @Test("Conditional ETag 304 skips rewrite and 404 falls back to older bottle tag")
    func etagNotModifiedAndBottleTagFallback() async throws {
        let (root, paths, _, store) = try makeIsolatedIngestorEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let jwsData = try loadIngestorFixture("packages_sample.jws.json")
        let pubPEM = try loadIngestorFixture("test_homebrew_pub.pem")
        let tahoeURL = "https://formulae.brew.sh/api/internal/packages.arm64_tahoe.jws.json"
        let sequoiaURL = "https://formulae.brew.sh/api/internal/packages.arm64_sequoia.jws.json"

        let fetcher = IngestorStubHTTPFetcher(steps: [
            tahoeURL: [
                StubDownloadStep(
                    payload: nil, statusCode: 404, etag: nil,
                    error: .networkError(detail: "HTTP 404 for \(tahoeURL).")
                ),
                StubDownloadStep(
                    payload: nil, statusCode: 404, etag: nil,
                    error: .networkError(detail: "HTTP 404 for \(tahoeURL).")
                ),
                StubDownloadStep(
                    payload: nil, statusCode: 404, etag: nil,
                    error: .networkError(detail: "HTTP 404 for \(tahoeURL).")
                ),
            ],
            sequoiaURL: [
                StubDownloadStep(payload: jwsData, statusCode: 200, etag: "\"seq-1\"", error: nil),
                StubDownloadStep(payload: nil, statusCode: 304, etag: "\"seq-1\"", error: nil),
                StubDownloadStep(
                    payload: nil, statusCode: 304, etag: nil,
                    error: .networkError(detail: "HTTP 304 for \(sequoiaURL).")
                ),
            ],
        ])
        let ingestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: fetcher, catalogStore: store, publicKeyPEM: pubPEM,
            bottleTags: ["arm64_tahoe", "arm64_sequoia"], nowProvider: fixedReferenceDate
        )

        let first = try await ingestor.syncPackages()
        #expect(first.outcome == .ingested)
        #expect(first.bottleTag == "arm64_sequoia")
        #expect(first.usedTagFallback)
        #expect(first.etag == "\"seq-1\"")

        let second = try await ingestor.syncPackages()
        #expect(second.outcome == .notModified)
        #expect(second.etag == "\"seq-1\"")
        #expect(second.formulaCount == 5)
        #expect(second.caskCount == 2)

        let third = try await ingestor.syncPackages()
        #expect(third.outcome == .notModified)
        #expect(third.etag == "\"seq-1\"")
        #expect(fetcher.recordedRequests.last?.etag == "\"seq-1\"")
    }

    @Test("Tampered JWS payload, header, signature, and missing key hard-reject with zero DB writes")
    func tamperedJWSHardRejectsBeforeAnyWrite() async throws {
        let jwsData = try loadIngestorFixture("packages_sample.jws.json")
        let pubPEM = try loadIngestorFixture("test_homebrew_pub.pem")
        let baseObj = try #require(try JSONSerialization.jsonObject(with: jwsData) as? [String: Any])
        let payload = try #require(baseObj["payload"] as? String)
        let sigEntry = try #require((baseObj["signatures"] as? [[String: Any]])?.first)
        let sigB64 = try #require(sigEntry["signature"] as? String)

        var badPayload = baseObj
        badPayload["payload"] = payload.replacingOccurrences(of: "1.7.1", with: "9.9.9")

        var badSigBytes = try #require(base64URLDecode(sigB64))
        badSigBytes[0] ^= 0xFF
        var badSig = baseObj
        var badSigEntry = sigEntry
        badSigEntry["signature"] = makeBase64URL(badSigBytes)
        badSig["signatures"] = [badSigEntry]

        func withProtected(_ obj: [String: Any]) throws -> Data {
            let encoded = try JSONSerialization.data(withJSONObject: obj)
            var copy = baseObj
            var entry = sigEntry
            entry["protected"] = makeBase64URL(encoded)
            copy["signatures"] = [entry]
            return try JSONSerialization.data(withJSONObject: copy)
        }

        var wrongKid = baseObj
        var wrongKidEntry = sigEntry
        wrongKidEntry["header"] = ["kid": "other-key"]
        wrongKid["signatures"] = [wrongKidEntry]

        let cases: [Data] = [
            try JSONSerialization.data(withJSONObject: badPayload),
            try JSONSerialization.data(withJSONObject: badSig),
            try withProtected(["alg": "RS256", "b64": false, "crit": ["b64"]]),
            try withProtected(["alg": "PS512", "b64": true, "crit": ["b64"]]),
            try withProtected(["alg": "PS512", "crit": ["b64"]]),
            try withProtected(["alg": "PS512", "b64": false]),
            try withProtected(["alg": "PS512", "b64": false, "crit": []]),
            try withProtected(["alg": "PS512", "b64": false, "crit": ["exp"]]),
            try withProtected(["alg": "PS512", "b64": false, "crit": ["b64", "unknown"]]),
            try JSONSerialization.data(withJSONObject: wrongKid),
            Data("{\"payload\":\"{}\"}".utf8),
            Data("{\"payload\":123,\"signatures\":[]}".utf8),
            Data("not-json".utf8),
        ]

        for candidate in cases {
            let (root, paths, _, store) = try makeIsolatedIngestorEnv()
            defer { try? FileManager.default.removeItem(at: root) }
            let endpoint = "https://formulae.brew.sh/api/internal/packages.arm64_tahoe.jws.json"
            let fetcher = IngestorStubHTTPFetcher(steps: [
                endpoint: [StubDownloadStep(payload: candidate, statusCode: 200, etag: "\"bad\"", error: nil)]
            ])
            let ingestor = BrewCatalogIngestor(
                paths: paths, httpFetcher: fetcher, catalogStore: store, publicKeyPEM: pubPEM,
                bottleTags: ["arm64_tahoe"], nowProvider: fixedReferenceDate
            )
            await #expect(throws: RackError.self) {
                try await ingestor.syncPackages()
            }
            #expect(try store.brewCatalog.count() == 0)
            #expect(try store.brewCatalog.formulaeProviding(executable: "jq").isEmpty)
            #expect(try store.syncStates.state(for: .brewPackages) == nil)
        }

        // Missing default homebrew-1.pem also fails closed as pkgSignatureInvalid
        let (root, paths, _, store) = try makeIsolatedIngestorEnv()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: paths.brewInternalAPIDirURL, withIntermediateDirectories: true)
        try jwsData.write(to: paths.brewInternalAPIDirURL.appendingPathComponent("packages.arm64_tahoe.jws.json"))
        let missingKeyIngestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: IngestorStubHTTPFetcher(steps: [:]), catalogStore: store,
            bottleTags: ["arm64_tahoe"]
        )
        do {
            _ = try missingKeyIngestor.coldStartFromLocalCache()
            Issue.record("Expected pkgSignatureInvalid when public key PEM is missing.")
        } catch let error {
            guard case .pkgSignatureInvalid = error else {
                Issue.record("Expected pkgSignatureInvalid, got \(error).")
                return
            }
        }
        #expect(try store.brewCatalog.count() == 0)
    }

    @Test("Advisories sync upserts records, honors 304 Not Modified, and rejects invalid root")
    func advisoriesSyncAndConditional304() async throws {
        let (root, paths, _, store) = try makeIsolatedIngestorEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let advisoriesData = try loadIngestorFixture("advisories_sample.json")
        let endpoint = "https://formulae.brew.sh/api/advisories.json"
        let fetcher = IngestorStubHTTPFetcher(steps: [
            endpoint: [
                StubDownloadStep(payload: advisoriesData, statusCode: 200, etag: "\"adv-1\"", error: nil),
                StubDownloadStep(payload: nil, statusCode: 304, etag: "\"adv-1\"", error: nil),
                StubDownloadStep(payload: Data("{\"meta\":{}}".utf8), statusCode: 200, etag: "\"adv-2\"", error: nil),
            ]
        ])
        let ingestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: fetcher, catalogStore: store, nowProvider: fixedReferenceDate
        )

        let first = try await ingestor.syncAdvisories()
        #expect(first.outcome == .ingested)
        #expect(first.recordCount == 3)
        #expect(first.etag == "\"adv-1\"")
        #expect(try store.brewAdvisories.count() == 3)
        #expect(
            try store.brewAdvisories.advisories(forFormula: "openssl@3").map(\.vulnID)
                == ["BREW-openssl@3-CVE-2026-0002", "BREW-openssl@3-CVE-2026-0003"]
        )

        let second = try await ingestor.syncAdvisories()
        #expect(second.outcome == .notModified)
        #expect(second.recordCount == 3)
        #expect(fetcher.recordedRequests.last?.etag == "\"adv-1\"")

        await #expect(throws: RackError.self) {
            try await ingestor.syncAdvisories(force: true)
        }
    }

    @Test("PS512 verification completes under 100 ms and batch-ingests 450 formulae")
    func ps512LatencyAndMultiBatchIngestion() async throws {
        let jwsData = try loadIngestorFixture("packages_sample.jws.json")
        let pubPEM = try loadIngestorFixture("test_homebrew_pub.pem")
        let clock = ContinuousClock()
        let start = clock.now
        let verifiedPayload = try BrewCatalogIngestor.verifyAndExtractJWSPayload(
            jwsData: jwsData, publicKeyPEM: pubPEM
        )
        let elapsed = start.duration(to: clock.now)
        let elapsedMS =
            Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        #expect(!verifiedPayload.isEmpty)
        #expect(elapsedMS < 100.0)

        // Generate an ephemeral RSA-2048 keypair and sign a 450-formula JWS for multi-batch verification.
        let keyAttrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
        ]
        let generatedKey = SecKeyCreateRandomKey(keyAttrs as CFDictionary, nil)
        let privateKey = try #require(generatedKey)
        let derivedPub = SecKeyCopyPublicKey(privateKey)
        let publicKey = try #require(derivedPub)
        let rawPub = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        let pkcs1DER = try #require(rawPub)
        let pemBody = pkcs1DER.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        let syntheticPEM = Data("-----BEGIN RSA PUBLIC KEY-----\n\(pemBody)\n-----END RSA PUBLIC KEY-----\n".utf8)

        var formulae: [String: Any] = [:]
        for idx in 0..<450 {
            formulae["pkg-\(idx)"] = [
                "desc": "Synthetic package \(idx)",
                "stable_version": "1.0.\(idx)",
                "executables": ["bin-\(idx)"],
            ]
        }
        let payloadObj: [String: Any] = ["formulae": formulae, "casks": [String: Any]()]
        let payloadBytes = try JSONSerialization.data(withJSONObject: payloadObj, options: [.sortedKeys])
        let payloadString = try #require(String(data: payloadBytes, encoding: .utf8))
        let protectedB64 = makeBase64URL(
            try JSONSerialization.data(withJSONObject: ["alg": "PS512", "b64": false, "crit": ["b64"]])
        )
        var signingInput = Data(protectedB64.utf8)
        signingInput.append(0x2E)
        signingInput.append(payloadBytes)
        let createdSig =
            SecKeyCreateSignature(
                privateKey, .rsaSignatureMessagePSSSHA512, signingInput as CFData, nil
            ) as Data?
        let signatureData = try #require(createdSig)
        let envelope: [String: Any] = [
            "payload": payloadString,
            "signatures": [
                ["protected": protectedB64, "header": ["kid": "homebrew-1"], "signature": makeBase64URL(signatureData)]
            ],
        ]
        let syntheticJWS = try JSONSerialization.data(withJSONObject: envelope)

        let (root, paths, _, store) = try makeIsolatedIngestorEnv()
        defer { try? FileManager.default.removeItem(at: root) }
        let endpoint = "https://formulae.brew.sh/api/internal/packages.arm64_tahoe.jws.json"
        let fetcher = IngestorStubHTTPFetcher(steps: [
            endpoint: [StubDownloadStep(payload: syntheticJWS, statusCode: 200, etag: "\"bulk\"", error: nil)]
        ])
        let ingestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: fetcher, catalogStore: store, publicKeyPEM: syntheticPEM,
            bottleTags: ["arm64_tahoe"], batchSize: 50, nowProvider: fixedReferenceDate
        )
        let result = try await ingestor.syncPackages()
        #expect(result.formulaCount == 450)
        #expect(result.executableCount == 450)
        #expect(try store.brewCatalog.count(kind: .formula) == 450)
        #expect(try store.brewCatalog.formulaeProviding(executable: "bin-449") == ["pkg-449"])

        // P2-2: Re-ingest with a smaller valid payload prunes stale brew_catalog_detail rows transactionally.
        let smallPayloadObj: [String: Any] = [
            "formulae": ["kept": ["desc": "Only kept formula", "stable_version": "2.0.0"]],
            "casks": [String: Any](),
        ]
        let smallPayloadBytes = try JSONSerialization.data(withJSONObject: smallPayloadObj, options: [.sortedKeys])
        let smallPayloadString = try #require(String(data: smallPayloadBytes, encoding: .utf8))
        var smallSigningInput = Data(protectedB64.utf8)
        smallSigningInput.append(0x2E)
        smallSigningInput.append(smallPayloadBytes)
        let smallSigRaw =
            SecKeyCreateSignature(
                privateKey, .rsaSignatureMessagePSSSHA512, smallSigningInput as CFData, nil
            ) as Data?
        let smallSig = try #require(smallSigRaw)
        let smallEnvelope: [String: Any] = [
            "payload": smallPayloadString,
            "signatures": [
                ["protected": protectedB64, "header": ["kid": "homebrew-1"], "signature": makeBase64URL(smallSig)]
            ],
        ]
        let smallJWS = try JSONSerialization.data(withJSONObject: smallEnvelope)
        let staleDetailID = BrewPackageID.canonical(kind: .formula, token: "pkg-449")
        #expect(try store.brewCatalog.detail(forID: staleDetailID) != nil)
        let pruneFetcher = IngestorStubHTTPFetcher(steps: [
            endpoint: [StubDownloadStep(payload: smallJWS, statusCode: 200, etag: "\"small\"", error: nil)]
        ])
        let pruneIngestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: pruneFetcher, catalogStore: store, publicKeyPEM: syntheticPEM,
            bottleTags: ["arm64_tahoe"], batchSize: 10, nowProvider: fixedReferenceDate
        )
        let prunedResult = try await pruneIngestor.syncPackages(force: true, allowLocalColdStart: false)
        #expect(prunedResult.formulaCount == 1)
        #expect(try store.brewCatalog.detail(forID: staleDetailID) == nil)
        #expect(try store.brewCatalog.detail(forID: BrewPackageID.canonical(kind: .formula, token: "kept")) != nil)

        // Signed payload that fails mid-decode MUST roll back cleanly without wiping committed rows.
        let badMidPayloadObj: [String: Any] = [
            "formulae": ["good": ["desc": "ok"], "broken": "not-an-object"] as [String: Any],
            "casks": [String: Any](),
        ]
        let badMidPayloadBytes = try JSONSerialization.data(withJSONObject: badMidPayloadObj, options: [.sortedKeys])
        let badMidPayloadString = try #require(String(data: badMidPayloadBytes, encoding: .utf8))
        var badMidInput = Data(protectedB64.utf8)
        badMidInput.append(0x2E)
        badMidInput.append(badMidPayloadBytes)
        let badMidSigRaw =
            SecKeyCreateSignature(
                privateKey, .rsaSignatureMessagePSSSHA512, badMidInput as CFData, nil
            ) as Data?
        let badMidSig = try #require(badMidSigRaw)
        let badMidEnvelope: [String: Any] = [
            "payload": badMidPayloadString,
            "signatures": [
                ["protected": protectedB64, "header": ["kid": "homebrew-1"], "signature": makeBase64URL(badMidSig)]
            ],
        ]
        let badMidJWS = try JSONSerialization.data(withJSONObject: badMidEnvelope)
        let rollbackFetcher = IngestorStubHTTPFetcher(steps: [
            endpoint: [StubDownloadStep(payload: badMidJWS, statusCode: 200, etag: "\"bad-mid\"", error: nil)]
        ])
        let rollbackIngestor = BrewCatalogIngestor(
            paths: paths, httpFetcher: rollbackFetcher, catalogStore: store, publicKeyPEM: syntheticPEM,
            bottleTags: ["arm64_tahoe"], batchSize: 1, nowProvider: fixedReferenceDate
        )
        await #expect(throws: RackError.self) {
            try await rollbackIngestor.syncPackages(force: true, allowLocalColdStart: false)
        }
        #expect(try store.brewCatalog.count(kind: .formula) == 1)
        #expect(try store.brewCatalog.detail(forID: BrewPackageID.canonical(kind: .formula, token: "kept")) != nil)
    }

    @Test("Bottle tags, symbol normalization, and JSON scanner edge cases")
    func helpersAndScannerEdgeCases() {
        #expect(BrewCatalogIngestor.defaultBottleTags(majorVersion: 27).first == "arm64_golden_gate")
        #expect(BrewCatalogIngestor.defaultBottleTags(majorVersion: 26).first == "arm64_tahoe")
        #expect(BrewCatalogIngestor.defaultBottleTags(majorVersion: 15).first == "arm64_sequoia")
        #expect(BrewCatalogIngestor.defaultBottleTags(majorVersion: 14).first == "arm64_sonoma")
        #expect(BrewCatalogIngestor.defaultBottleTags(majorVersion: 13) == ["arm64_ventura"])

        #expect(BrewPackagesPayloadDecoder.normalizeSymbolString(":build") == "build")
        #expect(BrewPackagesPayloadDecoder.normalizeSymbolString(":no_linkage") == "no_linkage")
        #expect(BrewPackagesPayloadDecoder.normalizeSymbolString("://not-a-symbol") == "://not-a-symbol")
        #expect(BrewPackagesPayloadDecoder.normalizeSymbolString("https://example.com") == "https://example.com")
        #expect(BrewPackagesPayloadDecoder.normalizeSymbolString("foo:bar") == "foo:bar")
        #expect(BrewJSONByteScanner.base64URLDecode("a") == nil)
        #expect(BrewJSONByteScanner.base64URLDecode("") == nil)

        for malformed in ["{\"a\": ", "[]", "{\"a\":1", "{bad:1}", "{\"a\" 1}"] {
            #expect(throws: RackError.self) {
                try BrewJSONByteScanner.topLevelObjectRanges(in: Data(malformed.utf8), source: "test")
            }
        }
        for badString in ["\"\\x\"", "\"\\u12\"", "\"\\uD83D\"", "\"\\uD83D\\u0041\"", "\"unterminated", "\"\\"] {
            let bytes = Data(badString.utf8)
            #expect(throws: RackError.self) {
                _ = try BrewJSONByteScanner.readUnescapedString(
                    in: bytes, base: bytes.startIndex, from: 0, end: bytes.count, source: "test"
                )
            }
        }
    }
}

private func awaitSync(_ ingestor: BrewCatalogIngestor) throws -> BrewCatalogIngestResult {
    guard let result = try ingestor.coldStartFromLocalCache() else {
        throw RackError.ioError(path: "cache", detail: "Expected local cache cold-start result.")
    }
    return result
}
