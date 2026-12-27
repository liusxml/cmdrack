public import Foundation

public enum BrewCatalogIngestOutcome: String, Codable, Sendable, Equatable {
    case ingested
    case coldStartedLocal = "cold_started_local"
    case notModified = "not_modified"
}

public struct BrewCatalogIngestResult: Sendable, Equatable {
    public let outcome: BrewCatalogIngestOutcome
    public let endpointURL: String
    public let bottleTag: String
    public let etag: String?
    public let formulaCount: Int
    public let caskCount: Int
    public let executableCount: Int
    public let durationMS: Int
    public let usedTagFallback: Bool

    public init(
        outcome: BrewCatalogIngestOutcome, endpointURL: String, bottleTag: String, etag: String? = nil,
        formulaCount: Int, caskCount: Int, executableCount: Int, durationMS: Int, usedTagFallback: Bool = false
    ) {
        self.outcome = outcome
        self.endpointURL = endpointURL
        self.bottleTag = bottleTag
        self.etag = etag
        self.formulaCount = formulaCount
        self.caskCount = caskCount
        self.executableCount = executableCount
        self.durationMS = durationMS
        self.usedTagFallback = usedTagFallback
    }
}

public struct BrewAdvisorySyncResult: Sendable, Equatable {
    public let outcome: BrewCatalogIngestOutcome
    public let endpointURL: String
    public let etag: String?
    public let recordCount: Int
    public let durationMS: Int

    public init(
        outcome: BrewCatalogIngestOutcome, endpointURL: String, etag: String? = nil, recordCount: Int, durationMS: Int
    ) {
        self.outcome = outcome
        self.endpointURL = endpointURL
        self.etag = etag
        self.recordCount = recordCount
        self.durationMS = durationMS
    }
}

/// Ingests Homebrew 7.x signed `internal/packages.<bottle_tag>.jws.json` and `advisories.json`
/// into `catalog.db` v3. Enforces RFC 7797 (`b64: false`) `PS512` verification before any DB write.
public struct BrewCatalogIngestor: Sendable {
    public static let defaultAPIDomain = BrewService.defaultAPIDomain
    public static let defaultBatchSize = BrewCatalogRepo.defaultBatchSize
    public static let supportedARM64BottleTags: [String] = [
        "arm64_golden_gate", "arm64_tahoe", "arm64_sequoia", "arm64_sonoma", "arm64_ventura",
    ]

    public let paths: AppPaths
    private let httpFetcher: any HTTPFetching
    private let catalogStore: CatalogStore
    private let publicKeyPEM: Data?
    private let apiDomain: String
    private let bottleTags: [String]
    private let batchSize: Int
    private let nowProvider: @Sendable () -> Date

    public init(
        paths: AppPaths,
        httpFetcher: any HTTPFetching,
        catalogStore: CatalogStore,
        publicKeyPEM: Data? = nil,
        apiDomain: String = BrewCatalogIngestor.defaultAPIDomain,
        bottleTags: [String] = BrewCatalogIngestor.defaultBottleTags(),
        batchSize: Int = BrewCatalogIngestor.defaultBatchSize,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.httpFetcher = httpFetcher
        self.catalogStore = catalogStore
        self.publicKeyPEM = publicKeyPEM
        self.apiDomain = Self.normalizedAPIDomain(apiDomain)
        self.bottleTags = bottleTags.isEmpty ? Self.defaultBottleTags() : bottleTags
        self.batchSize = max(1, batchSize)
        self.nowProvider = nowProvider
    }

    public static func defaultBottleTags(
        majorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> [String] {
        let preferred: String =
            switch majorVersion {
            case 27...: "arm64_golden_gate"
            case 26: "arm64_tahoe"
            case 15: "arm64_sequoia"
            case 14: "arm64_sonoma"
            default: "arm64_ventura"
            }
        guard let idx = supportedARM64BottleTags.firstIndex(of: preferred) else { return supportedARM64BottleTags }
        return Array(supportedARM64BottleTags[idx...])
    }

    public static func verifyAndExtractJWSPayload(jwsData: Data, publicKeyPEM: Data) throws(RackError) -> Data {
        try BrewJSONByteScanner.verifyAndExtractJWSPayload(jwsData: jwsData, publicKeyPEM: publicKeyPEM)
    }

    /// Reads the first matching `packages.<tag>.jws.json` from Homebrew's local API cache,
    /// verifies its `PS512` JWS signature, and ingests it without hitting the network.
    @discardableResult
    public func coldStartFromLocalCache() throws(RackError) -> BrewCatalogIngestResult? {
        let clock = ContinuousClock()
        let startedAt = clock.now
        for (index, tag) in bottleTags.enumerated() {
            let fileURL = paths.brewInternalAPIDirURL
                .appendingPathComponent("packages.\(tag).jws.json", isDirectory: false)
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let payloadData = try Self.mapVerifyAndReleaseJWS(at: fileURL, publicKeyPEM: try loadPublicKeyPEM())
            let counts = try ingestVerifiedPayload(payloadData)
            let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
            let endpoint = fileURL.absoluteString
            try recordSync(
                .brewPackages, endpoint: endpoint, etag: nil, durationMS: durationMS,
                count: counts.0 + counts.1, fallback: index > 0
            )
            return BrewCatalogIngestResult(
                outcome: .coldStartedLocal, endpointURL: endpoint, bottleTag: tag, etag: nil,
                formulaCount: counts.0, caskCount: counts.1, executableCount: counts.2,
                durationMS: durationMS, usedTagFallback: index > 0
            )
        }
        return nil
    }

    /// Syncs `internal/packages.<bottle_tag>.jws.json` via local cold-start or HTTPS `ETag`
    /// conditional download with `HTTP 404` fallback across `bottleTags`.
    @discardableResult
    public func syncPackages(
        force: Bool = false, allowLocalColdStart: Bool = true, proxyConfig: ProxyConfig? = nil
    ) async throws(RackError) -> BrewCatalogIngestResult {
        let existingCount = try catalogStore.brewCatalog.count()
        if allowLocalColdStart, !force, existingCount == 0, let local = try coldStartFromLocalCache() { return local }

        let clock = ContinuousClock()
        let startedAt = clock.now
        let priorSync = try catalogStore.syncStates.state(for: .brewPackages)
        let tempURL = try makeTempFileURL(prefix: "packages", ext: "jws.json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        for (index, tag) in bottleTags.enumerated() {
            let endpoint = "\(apiDomain)/internal/packages.\(tag).jws.json"
            let url = try Self.validatedURL(endpoint)
            let priorETag = (!force && existingCount > 0 && priorSync?.endpointURL == endpoint) ? priorSync?.etag : nil
            let fetch: ConditionalDownload
            do {
                fetch = try await downloadConditional(url: url, to: tempURL, etag: priorETag, proxyConfig: proxyConfig)
            } catch {
                if Self.isHTTPStatus(404, error: error), index + 1 < bottleTags.count { continue }
                throw error
            }
            let usedFallback = index > 0
            switch fetch {
            case let .notModified(etag):
                let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
                let fCount = try catalogStore.brewCatalog.count(kind: .formula)
                let cCount = try catalogStore.brewCatalog.count(kind: .cask)
                try recordSync(
                    .brewPackages, endpoint: endpoint, etag: etag, durationMS: durationMS,
                    count: fCount + cCount, fallback: usedFallback
                )
                return BrewCatalogIngestResult(
                    outcome: .notModified, endpointURL: endpoint, bottleTag: tag, etag: etag,
                    formulaCount: fCount, caskCount: cCount, executableCount: 0,
                    durationMS: durationMS, usedTagFallback: usedFallback
                )
            case let .downloaded(result):
                let payloadData = try Self.mapVerifyAndReleaseJWS(
                    at: result.fileURL, publicKeyPEM: try loadPublicKeyPEM()
                )
                let counts = try ingestVerifiedPayload(payloadData)
                let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
                let newETag = Self.nonEmptyTrimmed(result.etag)
                try recordSync(
                    .brewPackages, endpoint: endpoint, etag: newETag, durationMS: durationMS,
                    count: counts.0 + counts.1, fallback: usedFallback
                )
                return BrewCatalogIngestResult(
                    outcome: .ingested, endpointURL: endpoint, bottleTag: tag, etag: newETag,
                    formulaCount: counts.0, caskCount: counts.1, executableCount: counts.2,
                    durationMS: durationMS, usedTagFallback: usedFallback
                )
            }
        }
        throw .networkError(detail: "No supported Homebrew bottle tag succeeded.")
    }

    /// Syncs `advisories.json` using conditional `ETag` / `304 Not Modified`.
    @discardableResult
    public func syncAdvisories(force: Bool = false, proxyConfig: ProxyConfig? = nil) async throws(RackError)
        -> BrewAdvisorySyncResult
    {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let endpoint = "\(apiDomain)/advisories.json"
        let url = try Self.validatedURL(endpoint)
        let priorSync = try catalogStore.syncStates.state(for: .brewAdvisories)
        let existingCount = try catalogStore.brewAdvisories.count()
        let priorETag = (!force && existingCount > 0 && priorSync?.endpointURL == endpoint) ? priorSync?.etag : nil
        let tempURL = try makeTempFileURL(prefix: "advisories", ext: "json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        switch try await downloadConditional(url: url, to: tempURL, etag: priorETag, proxyConfig: proxyConfig) {
        case let .notModified(etag):
            let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
            try recordSync(
                .brewAdvisories, endpoint: endpoint, etag: etag, durationMS: durationMS, count: existingCount)
            return BrewAdvisorySyncResult(
                outcome: .notModified, endpointURL: endpoint, etag: etag,
                recordCount: existingCount, durationMS: durationMS
            )
        case let .downloaded(result):
            let data: Data
            do {
                data = try Data(contentsOf: result.fileURL, options: .mappedIfSafe)
            } catch {
                throw .ioError(path: result.fileURL.path, detail: error.localizedDescription)
            }
            let records = try BrewPackagesPayloadDecoder.decodeAdvisories(from: data)
            try catalogStore.brewAdvisories.replaceAll(records)
            let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
            let newETag = Self.nonEmptyTrimmed(result.etag)
            try recordSync(
                .brewAdvisories, endpoint: endpoint, etag: newETag, durationMS: durationMS, count: records.count)
            return BrewAdvisorySyncResult(
                outcome: .ingested, endpointURL: endpoint, etag: newETag,
                recordCount: records.count, durationMS: durationMS
            )
        }
    }

    // MARK: - Private Helpers

    private enum ConditionalDownload {
        case notModified(etag: String?)
        case downloaded(HTTPDownloadResult)
    }

    private func downloadConditional(
        url: URL, to tempURL: URL, etag: String?, proxyConfig: ProxyConfig?
    ) async throws(RackError) -> ConditionalDownload {
        do {
            let result = try await httpFetcher.download(
                url: url, to: tempURL, headers: ["Accept": "application/json"], etag: etag,
                minimumRequiredBytes: nil, timeoutTier: .apiMetadata, proxyConfig: proxyConfig, onProgress: nil
            )
            if result.statusCode == 304 { return .notModified(etag: Self.nonEmptyTrimmed(result.etag) ?? etag) }
            return .downloaded(result)
        } catch {
            if etag != nil, Self.isHTTPStatus(304, error: error) { return .notModified(etag: etag) }
            throw error
        }
    }

    private func ingestVerifiedPayload(_ payloadData: Data) throws(RackError) -> (Int, Int, Int) {
        let ranges = try BrewJSONByteScanner.topLevelObjectRanges(in: payloadData, source: "packages.jws.json")
        guard let formulaeRange = ranges["formulae"], let casksRange = ranges["casks"] else {
            throw .jsonDecodeFailed(
                source: "packages.jws.json", detail: "Missing 'formulae' or 'casks' object in verified payload."
            )
        }
        let context = BrewPackagesPayloadDecoder.DecodeContext(
            metadata: try BrewPackagesPayloadDecoder.decodeMetadata(from: payloadData, ranges: ranges),
            expander: BrewPackagesPayloadDecoder.PlaceholderContext(paths: paths),
            todayUTC: BrewPackagesPayloadDecoder.utcDateString(for: nowProvider())
        )
        let fCount = try replaceKind(.formula, in: payloadData, range: formulaeRange, context: context)
        let cCount = try replaceKind(.cask, in: payloadData, range: casksRange, context: context)
        let execs = try upsertDetails(.formula, in: payloadData, range: formulaeRange, context: context)
        try catalogStore.brewCatalog.replaceExecutables(execs)
        _ = try upsertDetails(.cask, in: payloadData, range: casksRange, context: context)
        return (fCount, cCount, execs.count)
    }

    private func decodeEntry(
        _ kind: PackageKind, token: String, payloadData: Data, valueRange: Range<Int>,
        context: BrewPackagesPayloadDecoder.DecodeContext
    ) throws(RackError) -> BrewPackagesPayloadDecoder.DecodedEntry {
        let valueData = BrewJSONByteScanner.slice(payloadData, range: valueRange)
        return kind == .formula
            ? try BrewPackagesPayloadDecoder.decodeFormulaEntry(token: token, valueData: valueData, context: context)
            : try BrewPackagesPayloadDecoder.decodeCaskEntry(token: token, valueData: valueData, context: context)
    }

    private func replaceKind(
        _ kind: PackageKind, in payloadData: Data, range: Range<Int>,
        context: BrewPackagesPayloadDecoder.DecodeContext
    ) throws(RackError) -> Int {
        let size = batchSize
        return try catalogStore.brewCatalog.replaceInBatches(kind: kind, batchSize: size) { consume in
            var batch: [BrewCatalogRecord] = []
            batch.reserveCapacity(size)
            try BrewJSONByteScanner.forEachObjectEntry(
                in: payloadData, objectRange: range, source: "packages.jws.json"
            ) { token, valueRange in
                let rec = try autoreleasepool { () throws(RackError) -> BrewCatalogRecord in
                    try decodeEntry(
                        kind, token: token, payloadData: payloadData, valueRange: valueRange, context: context
                    )
                    .catalog
                }
                batch.append(rec)
                if batch.count >= size {
                    try consume(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if !batch.isEmpty { try consume(batch) }
        }
    }

    private func upsertDetails(
        _ kind: PackageKind, in payloadData: Data, range: Range<Int>,
        context: BrewPackagesPayloadDecoder.DecodeContext
    ) throws(RackError) -> [BrewExecutableRecord] {
        var batch: [BrewCatalogDetailRecord] = []
        batch.reserveCapacity(batchSize)
        var executables: [BrewExecutableRecord] = []
        do {
            try BrewJSONByteScanner.forEachObjectEntry(
                in: payloadData, objectRange: range, source: "packages.jws.json"
            ) { token, valueRange in
                let decoded = try autoreleasepool {
                    () throws(RackError) -> (BrewCatalogDetailRecord, [BrewExecutableRecord]) in
                    let entry = try decodeEntry(
                        kind, token: token, payloadData: payloadData, valueRange: valueRange, context: context
                    )
                    return (entry.detail, entry.executables)
                }
                batch.append(decoded.0)
                if !decoded.1.isEmpty { executables.append(contentsOf: decoded.1) }
                if batch.count >= batchSize {
                    try catalogStore.brewCatalog.upsertDetails(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
        } catch let error as RackError {
            throw error
        } catch {
            throw .jsonDecodeFailed(source: "packages.jws.json", detail: error.localizedDescription)
        }
        if !batch.isEmpty { try catalogStore.brewCatalog.upsertDetails(batch) }
        return executables
    }

    private func recordSync(
        _ source: SyncSource, endpoint: String, etag: String?, durationMS: Int, count: Int, fallback: Bool = false
    ) throws(RackError) {
        try catalogStore.syncStates.upsert(
            SyncStateRecord(
                source: source, endpointURL: endpoint, etag: etag, lastOKAt: nowProvider(),
                lastError: nil, durationMS: durationMS, recordCount: count, schemaFallbackUsed: fallback
            )
        )
    }

    private func makeTempFileURL(prefix: String, ext: String) throws(RackError) -> URL {
        let dir = paths.cachesDirURL.appendingPathComponent("jws-sync", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw .ioError(path: dir.path, detail: error.localizedDescription)
        }
        return dir.appendingPathComponent("\(prefix)-\(UUID().uuidString.lowercased()).\(ext)", isDirectory: false)
    }

    private func loadPublicKeyPEM() throws(RackError) -> Data {
        if let publicKeyPEM, !publicKeyPEM.isEmpty { return publicKeyPEM }
        let pemURL = paths.homebrewPrefixURL.appendingPathComponent("Library/Homebrew/api/homebrew-1.pem")
        do {
            let data = try Data(contentsOf: pemURL)
            guard !data.isEmpty else {
                throw RackError.pkgSignatureInvalid(detail: "Homebrew JWS public key is empty at \(pemURL.path).")
            }
            return data
        } catch let error as RackError {
            throw error
        } catch {
            throw .pkgSignatureInvalid(detail: "Homebrew JWS public key is unreadable at \(pemURL.path).")
        }
    }

    private static func mapVerifyAndReleaseJWS(at fileURL: URL, publicKeyPEM: Data) throws(RackError) -> Data {
        let jwsData: Data
        do {
            jwsData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }
        return try verifyAndExtractJWSPayload(jwsData: jwsData, publicKeyPEM: publicKeyPEM)
    }

    private static func normalizedAPIDomain(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultAPIDomain }
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    }

    private static func validatedURL(_ raw: String) throws(RackError) -> URL {
        guard let url = URL(string: raw, encodingInvalidCharacters: false),
            let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil
        else {
            throw .networkError(detail: "Invalid Homebrew API URL: \(CredentialRedactor.redact(raw)).")
        }
        return url
    }

    private static func isHTTPStatus(_ code: Int, error: RackError) -> Bool {
        if case let .networkError(detail) = error { return detail.hasPrefix("HTTP \(code) ") }
        return false
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func milliseconds(from duration: Duration) -> Int {
        Int(duration.components.seconds) * 1_000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
