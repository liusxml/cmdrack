public import Foundation
import Synchronization

/// Pooled ephemeral `URLSession` HTTP/2 client enforcing isolated cache/cookies, dynamic proxy binding
/// with stale-pool eviction, `POST` request bodies, conditional `ETag`/`304` downloads with 1x transport
/// fallback retry, HTTP-date `Retry-After` / `X-RateLimit-Reset` parsing, and pre-flight disk-space checks.
public final class EphemeralHTTPFetcher: HTTPFetching, Sendable {
    public typealias ConfigurationMutator = @Sendable (URLSessionConfiguration) -> Void
    public typealias DiskSpaceChecker = @Sendable (URL) throws -> Int64
    public typealias ProxyConfigProvider = @Sendable () -> ProxyConfig?

    private struct PooledDataSession: @unchecked Sendable {
        let id: UInt64
        let session: URLSession
    }

    struct PooledDownloadSession: @unchecked Sendable {
        let id: UInt64
        let session: URLSession
        let multiplexer: HTTPDownloadDelegateMultiplexer
    }

    private struct SessionPoolState: @unchecked Sendable {
        var activeProxyKey: NormalizedProxyKey?
        var hasActiveProxyKey = false
        var nextSessionID: UInt64 = 1
        var dataSessions: [SessionPoolKey: PooledDataSession] = [:]
        var downloadSessions: [SessionPoolKey: PooledDownloadSession] = [:]
        var evictedSessionCount = 0
    }

    private let defaultProxyProvider: ProxyConfigProvider?
    private let configurationMutator: ConfigurationMutator?
    private let diskSpaceChecker: DiskSpaceChecker
    private let nowProvider: @Sendable () -> Date
    private let sessionPool = Mutex(SessionPoolState())

    public init(
        defaultProxyProvider: ProxyConfigProvider? = nil,
        configurationMutator: ConfigurationMutator? = nil,
        diskSpaceChecker: DiskSpaceChecker? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.defaultProxyProvider = defaultProxyProvider
        self.configurationMutator = configurationMutator
        self.diskSpaceChecker = diskSpaceChecker ?? Self.defaultAvailableDiskSpace(at:)
        self.nowProvider = nowProvider
    }

    deinit {
        let sessionsToInvalidate = sessionPool.withLock { state -> [URLSession] in
            let drained = state.dataSessions.values.map(\.session) + state.downloadSessions.values.map(\.session)
            state.dataSessions.removeAll()
            state.downloadSessions.removeAll()
            return drained
        }
        for session in sessionsToInvalidate {
            session.finishTasksAndInvalidate()
        }
    }

    /// Builds an isolated `URLSessionConfiguration.ephemeral` configured for `timeoutTier` and `proxyConfig`.
    public func makeSessionConfiguration(
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) -> URLSessionConfiguration {
        let resolvedProxy = proxyConfig ?? defaultProxyProvider?()
        let config = Self.buildEphemeralConfiguration(timeoutTier: timeoutTier, proxyConfig: resolvedProxy)
        configurationMutator?(config)
        return config
    }

    // MARK: - Pool Introspection (Internal Tests)

    internal var cachedDataSessionCount: Int { sessionPool.withLock { $0.dataSessions.count } }
    internal var cachedDownloadSessionCount: Int { sessionPool.withLock { $0.downloadSessions.count } }
    internal var evictedSessionCount: Int { sessionPool.withLock { $0.evictedSessionCount } }

    internal func dataSessionID(for timeoutTier: HTTPTimeoutTier, proxyConfig: ProxyConfig?) -> UInt64? {
        let key = SessionPoolKey(timeoutTier: timeoutTier, proxyKey: NormalizedProxyKey(proxyConfig))
        return sessionPool.withLock { $0.dataSessions[key]?.id }
    }

    internal func downloadSessionID(for timeoutTier: HTTPTimeoutTier, proxyConfig: ProxyConfig?) -> UInt64? {
        let key = SessionPoolKey(timeoutTier: timeoutTier, proxyKey: NormalizedProxyKey(proxyConfig))
        return sessionPool.withLock { $0.downloadSessions[key]?.id }
    }

    // MARK: - HTTPFetching

    public func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        try await executeFetch(
            url: url,
            method: method,
            headers: headers,
            body: nil,
            etag: etag,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            validateStatus: true
        )
    }

    public func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        try await executeFetch(
            url: url,
            method: method,
            headers: headers,
            body: body,
            etag: etag,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            validateStatus: true
        )
    }

    public func probe(
        url: URL,
        method: String,
        headers: [String: String],
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        try await executeFetch(
            url: url,
            method: method,
            headers: headers,
            body: nil,
            etag: nil,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            validateStatus: false
        )
    }

    public func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        try await download(
            url: url,
            to: destinationURL,
            headers: headers,
            etag: nil,
            minimumRequiredBytes: minimumRequiredBytes,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            redirectValidator: nil,
            onProgress: onProgress
        )
    }

    public func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        try await download(
            url: url,
            to: destinationURL,
            headers: headers,
            etag: nil,
            minimumRequiredBytes: minimumRequiredBytes,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            redirectValidator: redirectValidator,
            onProgress: onProgress
        )
    }

    public func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        etag: String?,
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        let destStatus = UnsafeDarwinBridge.inspectPath(destinationURL.path)
        if destStatus.exists, destStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: destinationURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: destinationURL.path, target: target)
        }
        if let minimumRequiredBytes, minimumRequiredBytes > 0 {
            try Self.verifyDiskSpace(
                for: destinationURL,
                requiredBytes: minimumRequiredBytes,
                using: diskSpaceChecker
            )
        }

        let conditionalETag =
            Self.nonEmptyTrimmed(etag) ?? Self.nonEmptyTrimmed(Self.headerValue("If-None-Match", in: headers))
        let baseHeaders = headers.filter { $0.key.lowercased() != "if-none-match" }
        let acquired = acquireDownloadSession(timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        defer {
            if acquired.transient {
                acquired.pooled.session.finishTasksAndInvalidate()
            }
        }

        do {
            return try await performStreamingDownload(
                using: acquired.pooled,
                url: url,
                to: destinationURL,
                headers: baseHeaders,
                ifNoneMatch: conditionalETag,
                timeoutTier: timeoutTier,
                diskSpaceChecker: diskSpaceChecker,
                nowProvider: nowProvider,
                redirectValidator: redirectValidator,
                onProgress: onProgress
            )
        } catch let transportError as DownloadTransportError
            where conditionalETag != nil && !Task.isCancelled
            && Self.isConditionalRetryableTransportError(transportError.code)
        {
            do {
                return try await performStreamingDownload(
                    using: acquired.pooled,
                    url: url,
                    to: destinationURL,
                    headers: baseHeaders,
                    ifNoneMatch: nil,
                    timeoutTier: timeoutTier,
                    diskSpaceChecker: diskSpaceChecker,
                    nowProvider: nowProvider,
                    redirectValidator: redirectValidator,
                    onProgress: onProgress
                )
            } catch let rackError as RackError {
                throw rackError
            } catch {
                throw .networkError(detail: CredentialRedactor.redact(error.localizedDescription))
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .networkError(detail: CredentialRedactor.redact(error.localizedDescription))
        }
    }

    // MARK: - Execution & Session Pooling

    private func executeFetch(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        validateStatus: Bool
    ) async throws(RackError) -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeoutTier.requestTimeout
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body { request.httpBody = body }
        if let etag, !etag.isEmpty { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }

        let acquired = acquireDataSession(timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        defer {
            if acquired.transient {
                acquired.session.finishTasksAndInvalidate()
            }
        }

        let data: Data
        let rawResponse: URLResponse
        do {
            (data, rawResponse) = try await acquired.session.data(for: request)
        } catch {
            throw .networkError(detail: CredentialRedactor.redact(error.localizedDescription))
        }

        guard let httpResponse = rawResponse as? HTTPURLResponse else {
            throw .networkError(
                detail: "Received non-HTTP response for \(CredentialRedactor.redact(url.absoluteString))."
            )
        }
        let responseHeaders = Self.extractHeaders(from: httpResponse)
        let responseETag = Self.headerValue("ETag", in: responseHeaders)
        if httpResponse.statusCode == 304 {
            return HTTPResponse(statusCode: 304, headers: responseHeaders, etag: responseETag ?? etag, body: Data())
        }
        if validateStatus,
            let statusError = Self.validateHTTPStatus(
                httpResponse.statusCode,
                headers: responseHeaders,
                url: url,
                now: nowProvider()
            )
        {
            throw statusError
        }
        return HTTPResponse(
            statusCode: httpResponse.statusCode,
            headers: responseHeaders,
            etag: responseETag,
            body: data
        )
    }

    private func acquireDataSession(
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) -> (session: URLSession, transient: Bool) {
        let resolvedProxy = proxyConfig ?? defaultProxyProvider?()
        let proxyKey = NormalizedProxyKey(resolvedProxy)
        let key = SessionPoolKey(timeoutTier: timeoutTier, proxyKey: proxyKey)
        let existing = sessionPool.withLock { state -> (URLSession?, [URLSession]) in
            let evicted = Self.evictStaleSessions(in: &state, matching: proxyKey)
            return (state.dataSessions[key]?.session, evicted)
        }
        for session in existing.1 { session.finishTasksAndInvalidate() }
        if let cached = existing.0 { return (cached, false) }

        let config = Self.buildEphemeralConfiguration(timeoutTier: timeoutTier, proxyConfig: resolvedProxy)
        configurationMutator?(config)
        let candidate = URLSession(configuration: config)
        let result = sessionPool.withLock { state -> (URLSession, Bool, URLSession?) in
            if state.activeProxyKey != proxyKey { return (candidate, true, nil) }
            if let raced = state.dataSessions[key]?.session { return (raced, false, candidate) }
            let sessionID = state.nextSessionID
            state.nextSessionID &+= 1
            state.dataSessions[key] = PooledDataSession(id: sessionID, session: candidate)
            return (candidate, false, nil)
        }
        result.2?.finishTasksAndInvalidate()
        return (result.0, result.1)
    }

    private func acquireDownloadSession(
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) -> (pooled: PooledDownloadSession, transient: Bool) {
        let resolvedProxy = proxyConfig ?? defaultProxyProvider?()
        let proxyKey = NormalizedProxyKey(resolvedProxy)
        let key = SessionPoolKey(timeoutTier: timeoutTier, proxyKey: proxyKey)
        let existing = sessionPool.withLock { state -> (PooledDownloadSession?, [URLSession]) in
            let evicted = Self.evictStaleSessions(in: &state, matching: proxyKey)
            return (state.downloadSessions[key], evicted)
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
            if let raced = state.downloadSessions[key] { return (raced, false, session) }
            let sessionID = state.nextSessionID
            state.nextSessionID &+= 1
            let pooled = PooledDownloadSession(id: sessionID, session: session, multiplexer: multiplexer)
            state.downloadSessions[key] = pooled
            return (pooled, false, nil)
        }
        result.2?.finishTasksAndInvalidate()
        return (result.0, result.1)
    }

    private static func evictStaleSessions(
        in state: inout SessionPoolState,
        matching proxyKey: NormalizedProxyKey
    ) -> [URLSession] {
        var evicted: [URLSession] = []
        if state.hasActiveProxyKey && state.activeProxyKey != proxyKey {
            for (key, pooled) in state.dataSessions where key.proxyKey != proxyKey {
                evicted.append(pooled.session)
                state.dataSessions.removeValue(forKey: key)
            }
            for (key, pooled) in state.downloadSessions where key.proxyKey != proxyKey {
                evicted.append(pooled.session)
                state.downloadSessions.removeValue(forKey: key)
            }
            state.evictedSessionCount += evicted.count
        }
        state.activeProxyKey = proxyKey
        state.hasActiveProxyKey = true
        return evicted
    }
}
