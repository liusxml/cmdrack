public import Foundation

public struct BrewUpstreamIdentity: Sendable, Equatable, Hashable {
    public let ecosystem: String
    public let packageName: String

    public init(ecosystem: String, packageName: String) {
        self.ecosystem = ecosystem
        self.packageName = packageName
    }
}

public struct BrewOSVRecord: Sendable, Equatable {
    public let id: String
    public let modified: String
    public let payloadJSON: String

    public init(id: String, modified: String, payloadJSON: String) {
        self.id = id
        self.modified = modified
        self.payloadJSON = payloadJSON
    }
}

public struct BrewOSVBatchQueryOutcome: Sendable, Equatable {
    public let recordsBySlot: [[BrewOSVRecord]]
    public let cacheHits: Int
    public let networkFetches: Int

    public init(recordsBySlot: [[BrewOSVRecord]], cacheHits: Int, networkFetches: Int) {
        self.recordsBySlot = recordsBySlot
        self.cacheHits = cacheHits
        self.networkFetches = networkFetches
    }
}

/// Parses Homebrew Cellar `sbom.spdx.json` (`SPDXRef-Archive-*-src`) with `urls_json` fallback
/// and executes paginated `POST /v1/querybatch` (`<= 1,000` queries/batch) with incremental
/// `osv_advisories_cache` reuse.
public struct BrewOSVBatchClient: Sendable {
    public static let defaultAPIBaseURL = "https://api.osv.dev/v1"
    public static let maxQueriesPerBatch = 1_000
    public static let maxPagesPerBatch = 20

    private let httpFetcher: any HTTPFetching
    private let osvCacheRepo: OSVCacheRepo
    private let apiBaseURL: String
    private let nowProvider: @Sendable () -> Date

    public init(
        httpFetcher: any HTTPFetching,
        osvCacheRepo: OSVCacheRepo,
        apiBaseURL: String = BrewOSVBatchClient.defaultAPIBaseURL,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.httpFetcher = httpFetcher
        self.osvCacheRepo = osvCacheRepo
        let trimmed = apiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiBaseURL = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        self.nowProvider = nowProvider
    }

    /// Extracts upstream package identities from Cellar `sbom.spdx.json`, falling back to
    /// `brew_catalog_detail.urls_json`. Lowercases GitHub `org/repo`, normalizes PyPI per PEP 503,
    /// and skips `CPAN` distributions.
    public static func extractIdentities(
        cellarFormulaURL: URL?,
        installedVersion: String,
        urlsJSON: String?
    ) -> [BrewUpstreamIdentity] {
        var identities: [BrewUpstreamIdentity] = []
        var seen: Set<BrewUpstreamIdentity> = []
        func add(_ identity: BrewUpstreamIdentity?) {
            guard let identity, seen.insert(identity).inserted else { return }
            identities.append(identity)
        }

        if let cellarFormulaURL {
            let sbomURL =
                cellarFormulaURL
                .appendingPathComponent(installedVersion, isDirectory: true)
                .appendingPathComponent("sbom.spdx.json", isDirectory: false)
            let status = UnsafeDarwinBridge.inspectPath(sbomURL.path)
            if status.exists, !status.isSymlink, let data = try? Data(contentsOf: sbomURL),
                let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let packages = doc["packages"] as? [[String: Any]]
            {
                for pkg in packages {
                    guard let spdxID = pkg["SPDXID"] as? String,
                        spdxID.hasPrefix("SPDXRef-Archive-"), spdxID.hasSuffix("-src")
                    else { continue }
                    for ref in pkg["externalRefs"] as? [[String: Any]] ?? [] {
                        if (ref["referenceType"] as? String) == "purl",
                            let purl = ref["referenceLocator"] as? String
                        {
                            add(identityFromPURL(purl))
                        }
                    }
                    if let downloadLocation = pkg["downloadLocation"] as? String {
                        add(identityFromURL(downloadLocation))
                    }
                }
            }
        }

        if identities.isEmpty, let urlsJSON, let data = urlsJSON.data(using: .utf8),
            let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            for key in ["stable", "url", "head"] {
                if let array = parsed[key] as? [Any] {
                    for item in array {
                        if let rawURL = item as? String { add(identityFromURL(rawURL)) }
                    }
                } else if let rawURL = parsed[key] as? String {
                    add(identityFromURL(rawURL))
                }
            }
        }
        return identities
    }

    public static func normalizePEP503Name(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var output = ""
        var previousDash = false
        for char in lower {
            if char == "-" || char == "_" || char == "." {
                if !previousDash && !output.isEmpty {
                    output.append("-")
                    previousDash = true
                }
            } else {
                output.append(char)
                previousDash = false
            }
        }
        return output.hasSuffix("-") ? String(output.dropLast()) : output
    }

    public func queryBatch(
        identities: [BrewUpstreamIdentity],
        proxyConfig: ProxyConfig? = nil
    ) async throws(RackError) -> BrewOSVBatchQueryOutcome {
        guard !identities.isEmpty else {
            return BrewOSVBatchQueryOutcome(recordsBySlot: [], cacheHits: 0, networkFetches: 0)
        }

        var stubsBySlot = Array(repeating: [(id: String, modified: String)](), count: identities.count)
        var offset = 0
        while offset < identities.count {
            let end = min(offset + Self.maxQueriesPerBatch, identities.count)
            try await executeChunk(
                identities: Array(identities[offset..<end]),
                baseSlot: offset,
                into: &stubsBySlot,
                proxyConfig: proxyConfig
            )
            offset = end
        }

        var resolvedCache: [String: BrewOSVRecord] = [:]
        var cacheHits = 0
        var networkFetches = 0
        var recordsBySlot: [[BrewOSVRecord]] = []
        recordsBySlot.reserveCapacity(identities.count)

        for stubs in stubsBySlot {
            var slotRecords: [BrewOSVRecord] = []
            var seenIDs: Set<String> = []
            for stub in stubs where seenIDs.insert(stub.id).inserted {
                let cacheKey = "\(stub.id)|\(stub.modified)"
                if let inMemory = resolvedCache[cacheKey] {
                    slotRecords.append(inMemory)
                    cacheHits += 1
                    continue
                }
                if let cached = try osvCacheRepo.record(forVulnID: stub.id),
                    !stub.modified.isEmpty, cached.modified == stub.modified
                {
                    let rec = BrewOSVRecord(
                        id: cached.vulnID, modified: cached.modified, payloadJSON: cached.payloadJSON)
                    resolvedCache[cacheKey] = rec
                    slotRecords.append(rec)
                    cacheHits += 1
                    continue
                }
                let fetched = try await fetchVulnerabilityDetail(
                    id: stub.id, fallbackModified: stub.modified, proxyConfig: proxyConfig
                )
                try osvCacheRepo.upsert(
                    OSVCacheRecord(
                        vulnID: fetched.id, modified: fetched.modified, payloadJSON: fetched.payloadJSON,
                        fetchedAt: nowProvider()
                    )
                )
                resolvedCache[cacheKey] = fetched
                slotRecords.append(fetched)
                networkFetches += 1
            }
            recordsBySlot.append(slotRecords)
        }
        return BrewOSVBatchQueryOutcome(
            recordsBySlot: recordsBySlot, cacheHits: cacheHits, networkFetches: networkFetches
        )
    }

    // MARK: - Private Network & Parsing Helpers

    private func executeChunk(
        identities: [BrewUpstreamIdentity],
        baseSlot: Int,
        into stubsBySlot: inout [[(id: String, modified: String)]],
        proxyConfig: ProxyConfig?
    ) async throws(RackError) {
        let batchURL = try validatedURL("\(apiBaseURL)/querybatch")
        var pending: [(slot: Int, query: [String: Any])] = identities.enumerated().map { idx, identity in
            (
                slot: baseSlot + idx,
                query: ["package": ["ecosystem": identity.ecosystem, "name": identity.packageName]]
            )
        }
        var page = 0
        while !pending.isEmpty {
            page += 1
            guard page <= Self.maxPagesPerBatch else {
                throw .networkError(detail: "OSV querybatch exceeded \(Self.maxPagesPerBatch) pages.")
            }
            let bodyData: Data
            do {
                bodyData = try JSONSerialization.data(withJSONObject: ["queries": pending.map(\.query)])
            } catch {
                throw .jsonDecodeFailed(source: "osv-querybatch-request", detail: error.localizedDescription)
            }
            let response = try await httpFetcher.fetch(
                url: batchURL, method: "POST", headers: ["Content-Type": "application/json"],
                body: bodyData, etag: nil, timeoutTier: .apiMetadata, proxyConfig: proxyConfig
            )
            guard let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
                let results = json["results"] as? [[String: Any]]
            else {
                throw .jsonDecodeFailed(source: "osv-querybatch", detail: "Missing 'results' array in response.")
            }
            guard results.count == pending.count else {
                throw .jsonDecodeFailed(
                    source: "osv-querybatch",
                    detail: "Expected \(pending.count) result(s), got \(results.count)."
                )
            }

            var nextPending: [(slot: Int, query: [String: Any])] = []
            for (item, result) in zip(pending, results) {
                for vuln in result["vulns"] as? [[String: Any]] ?? [] {
                    guard let id = vuln["id"] as? String, !id.isEmpty else { continue }
                    guard Self.isValidVulnID(id) else {
                        throw .jsonDecodeFailed(
                            source: "osv-querybatch",
                            detail: "Invalid OSV vulnerability ID: \(CredentialRedactor.redact(id))."
                        )
                    }
                    let modified = (vuln["modified"] as? String) ?? ""
                    stubsBySlot[item.slot].append((id: id, modified: modified))
                }
                if let token = result["next_page_token"] as? String, !token.isEmpty {
                    var nextQuery = item.query
                    nextQuery["page_token"] = token
                    nextPending.append((slot: item.slot, query: nextQuery))
                }
            }
            pending = nextPending
        }
    }

    static func isValidVulnID(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == id, id != ".",
            !id.contains("/"), !id.contains("\\"), !id.contains(".."),
            !id.contains("?"), !id.contains("#"), !id.contains("%"),
            !id.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            return false
        }
        return true
    }

    private func fetchVulnerabilityDetail(
        id: String, fallbackModified: String, proxyConfig: ProxyConfig?
    ) async throws(RackError) -> BrewOSVRecord {
        guard Self.isValidVulnID(id) else {
            throw .networkError(detail: "Invalid OSV vulnerability ID: \(CredentialRedactor.redact(id)).")
        }
        let pathAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))
        let encodedID = id.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? id
        let url = try validatedURL("\(apiBaseURL)/vulns/\(encodedID)")
        let response = try await httpFetcher.fetch(
            url: url, method: "GET", headers: ["Accept": "application/json"],
            body: nil, etag: nil, timeoutTier: .apiMetadata, proxyConfig: proxyConfig
        )
        guard let obj = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
            let payloadJSON = String(data: response.body, encoding: .utf8)
        else {
            throw .jsonDecodeFailed(source: "osv-vuln", detail: "Invalid JSON payload for '\(id)'.")
        }
        let modified = (obj["modified"] as? String) ?? fallbackModified
        return BrewOSVRecord(id: (obj["id"] as? String) ?? id, modified: modified, payloadJSON: payloadJSON)
    }

    private func validatedURL(_ raw: String) throws(RackError) -> URL {
        guard let url = URL(string: raw, encodingInvalidCharacters: false),
            let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil
        else {
            throw .networkError(detail: "Invalid OSV API URL: \(CredentialRedactor.redact(raw)).")
        }
        return url
    }

    private static func identityFromPURL(_ raw: String) -> BrewUpstreamIdentity? {
        guard raw.hasPrefix("pkg:") else { return nil }
        let body = String(raw.dropFirst(4)).split(separator: "?", maxSplits: 1)[0]
        let withoutVersion = String(body.split(separator: "@", maxSplits: 1)[0])
        let parts = withoutVersion.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { return nil }
        let type = parts[0].lowercased()
        switch type {
        case "cpan", "brew":
            return nil
        case "pypi":
            let normalized = normalizePEP503Name(parts[1])
            return normalized.isEmpty ? nil : BrewUpstreamIdentity(ecosystem: "PyPI", packageName: normalized)
        case "github":
            guard parts.count >= 3 else { return nil }
            let owner = parts[1].lowercased()
            let repo = stripGitSuffix(parts[2].lowercased())
            guard !owner.isEmpty, !repo.isEmpty else { return nil }
            return BrewUpstreamIdentity(ecosystem: "GIT", packageName: "https://github.com/\(owner)/\(repo)")
        case "cargo":
            return BrewUpstreamIdentity(ecosystem: "crates.io", packageName: parts[1])
        case "npm":
            let rawName = parts.dropFirst().joined(separator: "/")
            let decoded = rawName.removingPercentEncoding ?? rawName
            return decoded.isEmpty ? nil : BrewUpstreamIdentity(ecosystem: "npm", packageName: decoded)
        case "golang":
            return BrewUpstreamIdentity(ecosystem: "Go", packageName: parts.dropFirst().joined(separator: "/"))
        case "gem":
            return BrewUpstreamIdentity(ecosystem: "RubyGems", packageName: parts[1])
        default:
            return nil
        }
    }

    private static func identityFromURL(_ raw: String) -> BrewUpstreamIdentity? {
        guard let url = URL(string: raw), let host = url.host?.lowercased() else { return nil }
        if host.contains("cpan.org") || host.contains("metacpan.org") { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        if host == "github.com" || host == "codeload.github.com" {
            guard components.count >= 2 else { return nil }
            let owner = components[0].lowercased()
            let repo = stripGitSuffix(components[1].lowercased())
            guard !owner.isEmpty, !repo.isEmpty else { return nil }
            return BrewUpstreamIdentity(ecosystem: "GIT", packageName: "https://github.com/\(owner)/\(repo)")
        }
        if host == "files.pythonhosted.org" || host == "pypi.org" || host == "pypi.io" {
            guard let filename = components.last, !filename.isEmpty else { return nil }
            if filename.lowercased().hasSuffix(".whl") {
                let wheelStem = String(filename.dropLast(4))
                let wheelParts = wheelStem.split(separator: "-", omittingEmptySubsequences: true)
                if wheelParts.count >= 5 {
                    let normalized = normalizePEP503Name(String(wheelParts[0]))
                    return normalized.isEmpty ? nil : BrewUpstreamIdentity(ecosystem: "PyPI", packageName: normalized)
                }
            }
            let stem = stripArchiveSuffix(filename)
            if let dashIndex = stem.lastIndex(of: "-") {
                let normalized = normalizePEP503Name(String(stem[..<dashIndex]))
                return normalized.isEmpty ? nil : BrewUpstreamIdentity(ecosystem: "PyPI", packageName: normalized)
            }
        }
        return nil
    }

    private static func stripGitSuffix(_ name: String) -> String {
        name.hasSuffix(".git") ? String(name.dropLast(4)) : name
    }

    private static func stripArchiveSuffix(_ filename: String) -> String {
        let lower = filename.lowercased()
        for suffix in [".tar.gz", ".tar.xz", ".tar.bz2", ".tgz", ".zip", ".whl"] where lower.hasSuffix(suffix) {
            return String(filename.dropLast(suffix.count))
        }
        return filename
    }
}
