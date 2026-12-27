import CFNetwork
public import Foundation
import Synchronization

extension EphemeralHTTPFetcher {
    struct NormalizedProxyKey: Hashable, Sendable {
        let mode: ProxyMode?
        let httpProxy: String?
        let httpsProxy: String?
        let allProxy: String?
        let noProxy: String?

        init(_ config: ProxyConfig?) {
            self.mode = config?.mode
            if config?.mode == .manual {
                self.httpProxy = config?.httpProxy.flatMap(EphemeralHTTPFetcher.nonEmptyTrimmed)
                self.httpsProxy = config?.httpsProxy.flatMap(EphemeralHTTPFetcher.nonEmptyTrimmed)
                self.allProxy = config?.allProxy.flatMap(EphemeralHTTPFetcher.nonEmptyTrimmed)
                self.noProxy = config?.noProxy.flatMap(EphemeralHTTPFetcher.nonEmptyTrimmed)
            } else {
                self.httpProxy = nil
                self.httpsProxy = nil
                self.allProxy = nil
                self.noProxy = nil
            }
        }
    }

    struct SessionPoolKey: Hashable, Sendable {
        let timeoutTier: HTTPTimeoutTier
        let proxyKey: NormalizedProxyKey
    }

    static func verifyDiskSpace(
        for destinationURL: URL,
        requiredBytes: Int64,
        using diskSpaceChecker: DiskSpaceChecker
    ) throws(RackError) {
        let targetDir = destinationURL.deletingLastPathComponent()
        let available: Int64
        do {
            available = try diskSpaceChecker(targetDir)
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .ioError(path: targetDir.path, detail: error.localizedDescription)
        }
        guard available >= requiredBytes else {
            throw .ioError(
                path: destinationURL.path,
                detail: "Insufficient disk space: required \(requiredBytes) bytes, available \(available) bytes."
            )
        }
    }

    static func rejectSymlinkIfPresent(at url: URL) throws(RackError) {
        let status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
        if status.exists, status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: url.path, target: target)
        }
    }

    static func commitStagedFile(
        from location: URL,
        to destinationURL: URL,
        statusCode: Int,
        etag: String?,
        fallbackBytes: Int64
    ) -> Result<HTTPDownloadResult, any Error> {
        let parentDir = destinationURL.deletingLastPathComponent()
        do {
            try rejectSymlinkIfPresent(at: parentDir)
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try rejectSymlinkIfPresent(at: parentDir)
            try rejectSymlinkIfPresent(at: destinationURL)

            // Stage on the destination volume so replacement is atomic even across volumes.
            let stagingDir = try FileManager.default.url(
                for: .itemReplacementDirectory,
                in: .userDomainMask,
                appropriateFor: parentDir,
                create: true
            )
            defer { try? FileManager.default.removeItem(at: stagingDir) }

            let stagedURL = stagingDir.appendingPathComponent(destinationURL.lastPathComponent, isDirectory: false)
            try FileManager.default.moveItem(at: location, to: stagedURL)
            try UnsafeDarwinBridge.setPermissionsOrThrow(0o600, atPath: stagedURL.path)

            try rejectSymlinkIfPresent(at: parentDir)
            let existingStatus = try UnsafeDarwinBridge.inspectPathStrict(destinationURL.path)
            if existingStatus.exists, existingStatus.isSymlink {
                let target =
                    (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: destinationURL.path)) ?? "<unknown>"
                throw RackError.configSymlinkDetected(path: destinationURL.path, target: target)
            }
            if existingStatus.exists {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagedURL)
            } else {
                do {
                    try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
                } catch CocoaError.fileWriteFileExists {
                    try rejectSymlinkIfPresent(at: destinationURL)
                    _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagedURL)
                }
            }
            let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? fallbackBytes
            return .success(
                HTTPDownloadResult(fileURL: destinationURL, statusCode: statusCode, etag: etag, bytesWritten: fileSize)
            )
        } catch {
            if let rackError = error as? RackError { return .failure(rackError) }
            return .failure(RackError.ioError(path: destinationURL.path, detail: error.localizedDescription))
        }
    }

    /// Pure factory building an ephemeral `URLSessionConfiguration` with HTTP/HTTPS/SOCKS `connectionProxyDictionary`.
    public static func buildEphemeralConfiguration(
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = timeoutTier.requestTimeout
        config.timeoutIntervalForResource = timeoutTier.resourceTimeout
        if let proxyConfig {
            config.connectionProxyDictionary = buildProxyDictionary(from: proxyConfig)
        }
        return config
    }

    /// Translates `ProxyConfig` into a CFNetwork `connectionProxyDictionary` with explicit disabled flags and SOCKS5 support.
    public static func buildProxyDictionary(from proxyConfig: ProxyConfig) -> [AnyHashable: Any]? {
        switch proxyConfig.mode {
        case .disabled:
            return [
                kCFNetworkProxiesHTTPEnable as String: 0,
                kCFNetworkProxiesHTTPSEnable as String: 0,
                kCFNetworkProxiesSOCKSEnable as String: 0,
            ]
        case .system:
            return nil
        case .manual:
            var dict: [AnyHashable: Any] = [:]
            let effectiveAll = nonEmptyTrimmed(proxyConfig.allProxy)
            let effectiveHTTP = nonEmptyTrimmed(proxyConfig.httpProxy) ?? effectiveAll
            if let httpEndpoint = parseProxyEndpoint(effectiveHTTP, allowedSchemes: ["http", "https"]) {
                dict[kCFNetworkProxiesHTTPEnable as String] = 1
                dict[kCFNetworkProxiesHTTPProxy as String] = httpEndpoint.host
                dict[kCFNetworkProxiesHTTPPort as String] = httpEndpoint.port
            }

            let effectiveHTTPS = nonEmptyTrimmed(proxyConfig.httpsProxy) ?? effectiveAll
            if let httpsEndpoint = parseProxyEndpoint(effectiveHTTPS, allowedSchemes: ["http", "https"]) {
                dict[kCFNetworkProxiesHTTPSEnable as String] = 1
                dict[kCFNetworkProxiesHTTPSProxy as String] = httpsEndpoint.host
                dict[kCFNetworkProxiesHTTPSPort as String] = httpsEndpoint.port
            }

            for candidate in [effectiveHTTP, effectiveHTTPS, effectiveAll] {
                if let socksEndpoint = parseProxyEndpoint(candidate, allowedSchemes: ["socks5", "socks5h"]) {
                    dict[kCFNetworkProxiesSOCKSEnable as String] = 1
                    dict[kCFNetworkProxiesSOCKSProxy as String] = socksEndpoint.host
                    dict[kCFNetworkProxiesSOCKSPort as String] = socksEndpoint.port
                    break
                }
            }

            if let rawNoProxy = proxyConfig.noProxy {
                let exceptions = rawNoProxy.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !exceptions.isEmpty {
                    dict[kCFNetworkProxiesExceptionsList as String] = exceptions
                }
            }
            return dict
        }
    }

    internal static func defaultAvailableDiskSpace(at directoryURL: URL) throws -> Int64 {
        let probeURL = nearestExistingDirectory(from: directoryURL)
        let values = try probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let capacity = values.volumeAvailableCapacityForImportantUsage else {
            throw RackError.ioError(path: probeURL.path, detail: "Unable to determine available volume capacity.")
        }
        return capacity
    }

    static func sharesVolume(_ urlA: URL, _ urlB: URL) -> Bool {
        let existingA = nearestExistingDirectory(from: urlA)
        let existingB = nearestExistingDirectory(from: urlB)
        guard
            let idA = try? existingA.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
            let idB = try? existingB.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        else { return false }
        return idA.isEqual(idB)
    }

    static func nearestExistingDirectory(from url: URL) -> URL {
        var current = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return current
    }

    static func extractHeaders(from response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (rawKey, rawValue) in response.allHeaderFields {
            result[String(describing: rawKey)] = String(describing: rawValue)
        }
        return result
    }

    static func headerValue(_ name: String, in headers: [String: String]) -> String? {
        if let direct = headers[name] { return direct }
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }

    static func isConditionalRetryableTransportError(_ code: URLError.Code) -> Bool {
        switch code {
        case .networkConnectionLost, .timedOut, .cannotParseResponse, .zeroByteResource, .badServerResponse,
            .cannotLoadFromNetwork:
            true
        default:
            false
        }
    }

    private static let minRetryAfterSeconds: Double = 1.0
    private static let maxRetryAfterSeconds: Double = 86_400.0

    internal static func parseRetryAfterSeconds(headers: [String: String], now: Date = Date()) -> Int? {
        if let rawRetryAfter = nonEmptyTrimmed(headerValue("Retry-After", in: headers)) {
            if let seconds = Int(rawRetryAfter), seconds >= 0 {
                return min(Int(maxRetryAfterSeconds), max(Int(minRetryAfterSeconds), seconds))
            }
            if let targetDate = parseHTTPDate(rawRetryAfter) {
                return clampRetryAfterDelta(targetDate.timeIntervalSince(now))
            }
        }
        if let rawReset = nonEmptyTrimmed(headerValue("X-RateLimit-Reset", in: headers)),
            let epoch = Double(rawReset),
            epoch.isFinite, epoch > 0
        {
            return clampRetryAfterDelta(epoch - now.timeIntervalSince1970)
        }
        return nil
    }

    private static func clampRetryAfterDelta(_ delta: TimeInterval) -> Int {
        guard delta.isFinite else {
            return delta > 0 ? Int(maxRetryAfterSeconds) : Int(minRetryAfterSeconds)
        }
        return Int(min(maxRetryAfterSeconds, max(minRetryAfterSeconds, ceil(delta))))
    }

    static func validateHTTPStatus(
        _ statusCode: Int,
        headers: [String: String],
        url: URL,
        now: Date = Date()
    ) -> RackError? {
        if statusCode == 429 || (statusCode == 403 && headerValue("X-RateLimit-Remaining", in: headers) == "0") {
            let retryAfter = parseRetryAfterSeconds(headers: headers, now: now)
            let source = url.host ?? CredentialRedactor.redact(url.absoluteString)
            return .rateLimited(source: source, retryAfter: retryAfter)
        }
        guard (200..<300).contains(statusCode) else {
            return .networkError(detail: "HTTP \(statusCode) for \(CredentialRedactor.redact(url.absoluteString)).")
        }
        return nil
    }

    static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func parseHTTPDate(_ raw: String) -> Date? {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }

    private static func parseProxyEndpoint(
        _ raw: String?,
        allowedSchemes: Set<String>
    ) -> (host: String, port: Int)? {
        guard let trimmed = nonEmptyTrimmed(raw), let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(), allowedSchemes.contains(scheme),
            let host = components.host, !host.isEmpty
        else { return nil }
        let defaultPort: Int =
            switch scheme {
            case "https": 443
            case "socks5", "socks5h": 1080
            default: 80
            }
        let port = components.port ?? defaultPort
        guard (1...65535).contains(port) else { return nil }
        return (host: host, port: port)
    }

    // MARK: - Pooled Session Ref-Counting & Eviction

    func acquireDataSession(
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) -> (pooled: PooledDataSession, transient: Bool) {
        let resolvedProxy = proxyConfig ?? defaultProxyProvider?()
        let proxyKey = NormalizedProxyKey(resolvedProxy)
        let key = SessionPoolKey(timeoutTier: timeoutTier, proxyKey: proxyKey)
        let existing = sessionPool.withLock { state -> (PooledDataSession?, [URLSession]) in
            let evicted = Self.evictStaleSessions(in: &state, matching: proxyKey)
            if let hit = state.dataSessions[key] {
                state.activeCheckouts[hit.id, default: 0] += 1
                return (hit, evicted)
            }
            return (nil, evicted)
        }
        for session in existing.1 { session.finishTasksAndInvalidate() }
        if let cached = existing.0 { return (cached, false) }

        let config = Self.buildEphemeralConfiguration(timeoutTier: timeoutTier, proxyConfig: resolvedProxy)
        configurationMutator?(config)
        let candidate = URLSession(configuration: config)
        let result = sessionPool.withLock { state -> (PooledDataSession, Bool, URLSession?) in
            if state.activeProxyKey != proxyKey { return (PooledDataSession(id: 0, session: candidate), true, nil) }
            if let raced = state.dataSessions[key] {
                state.activeCheckouts[raced.id, default: 0] += 1
                return (raced, false, candidate)
            }
            let sessionID = state.nextSessionID
            state.nextSessionID &+= 1
            let pooled = PooledDataSession(id: sessionID, session: candidate)
            state.dataSessions[key] = pooled
            state.activeCheckouts[sessionID] = 1
            return (pooled, false, nil)
        }
        result.2?.finishTasksAndInvalidate()
        return (result.0, result.1)
    }

    func acquireDownloadSession(
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) -> (pooled: PooledDownloadSession, transient: Bool) {
        let resolvedProxy = proxyConfig ?? defaultProxyProvider?()
        let proxyKey = NormalizedProxyKey(resolvedProxy)
        let key = SessionPoolKey(timeoutTier: timeoutTier, proxyKey: proxyKey)
        let existing = sessionPool.withLock { state -> (PooledDownloadSession?, [URLSession]) in
            let evicted = Self.evictStaleSessions(in: &state, matching: proxyKey)
            if let hit = state.downloadSessions[key] {
                state.activeCheckouts[hit.id, default: 0] += 1
                return (hit, evicted)
            }
            return (nil, evicted)
        }
        for session in existing.1 { session.finishTasksAndInvalidate() }
        if let cached = existing.0 { return (cached, false) }

        let config = Self.buildEphemeralConfiguration(timeoutTier: timeoutTier, proxyConfig: resolvedProxy)
        configurationMutator?(config)
        let multiplexer = HTTPDownloadDelegateMultiplexer()
        let session = URLSession(configuration: config, delegate: multiplexer, delegateQueue: nil)
        let result = sessionPool.withLock { state -> (PooledDownloadSession, Bool, URLSession?) in
            if state.activeProxyKey != proxyKey {
                return (PooledDownloadSession(id: 0, session: session, multiplexer: multiplexer), true, nil)
            }
            if let raced = state.downloadSessions[key] {
                state.activeCheckouts[raced.id, default: 0] += 1
                return (raced, false, session)
            }
            let sessionID = state.nextSessionID
            state.nextSessionID &+= 1
            let pooled = PooledDownloadSession(id: sessionID, session: session, multiplexer: multiplexer)
            state.downloadSessions[key] = pooled
            state.activeCheckouts[sessionID] = 1
            return (pooled, false, nil)
        }
        result.2?.finishTasksAndInvalidate()
        return (result.0, result.1)
    }
}
