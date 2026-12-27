public import Foundation
import Synchronization

/// Pooled ephemeral `URLSession` HTTP/2 client enforcing isolated cache/cookies, dynamic proxy binding
/// with stale-pool eviction, `POST` request bodies, conditional `ETag`/`304` downloads with 1x transport
/// fallback retry, HTTP-date `Retry-After` / `X-RateLimit-Reset` parsing, and pre-flight disk-space checks.
public final class EphemeralHTTPFetcher: HTTPFetching, Sendable {
    public typealias ConfigurationMutator = @Sendable (URLSessionConfiguration) -> Void
    public typealias DiskSpaceChecker = @Sendable (URL) throws -> Int64
    public typealias ProxyConfigProvider = @Sendable () -> ProxyConfig?

    internal struct PooledDataSession: @unchecked Sendable {
        let id: UInt64
        let session: URLSession
    }

    struct PooledDownloadSession: @unchecked Sendable {
        let id: UInt64
        let session: URLSession
        let multiplexer: HTTPDownloadDelegateMultiplexer
    }

    internal struct SessionPoolState: @unchecked Sendable {
        var activeProxyKey: NormalizedProxyKey?
        var hasActiveProxyKey = false
        var nextSessionID: UInt64 = 1
        var dataSessions: [SessionPoolKey: PooledDataSession] = [:]
        var downloadSessions: [SessionPoolKey: PooledDownloadSession] = [:]
        var activeCheckouts: [UInt64: Int] = [:]
        var pendingInvalidations: [UInt64: URLSession] = [:]
        var evictedSessionCount = 0
    }

    internal let defaultProxyProvider: ProxyConfigProvider?
    internal let configurationMutator: ConfigurationMutator?
    private let diskSpaceChecker: DiskSpaceChecker
    private let nowProvider: @Sendable () -> Date
    internal let sessionPool = Mutex(SessionPoolState())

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
            Self.drainSessionsForDeinit(in: &state)
        }
        for session in sessionsToInvalidate { session.finishTasksAndInvalidate() }
    }

    func releaseCheckout(sessionID: UInt64, transientSession: URLSession?) {
        if let transientSession {
            transientSession.finishTasksAndInvalidate()
            return
        }
        guard sessionID != 0 else { return }
        let toInvalidate = sessionPool.withLock { state -> URLSession? in
            let remaining = (state.activeCheckouts[sessionID] ?? 1) - 1
            if remaining > 0 {
                state.activeCheckouts[sessionID] = remaining
                return nil
            }
            state.activeCheckouts.removeValue(forKey: sessionID)
            return state.pendingInvalidations.removeValue(forKey: sessionID)
        }
        toInvalidate?.finishTasksAndInvalidate()
    }

    static func drainSessionsForDeinit(in state: inout SessionPoolState) -> [URLSession] {
        var drained: [URLSession] = []
        for pooled in state.dataSessions.values {
            if let ready = scheduleInvalidation(pooled.id, session: pooled.session, in: &state) {
                drained.append(ready)
            }
        }
        for pooled in state.downloadSessions.values {
            if let ready = scheduleInvalidation(pooled.id, session: pooled.session, in: &state) {
                drained.append(ready)
            }
        }
        for (id, session) in state.pendingInvalidations where state.activeCheckouts[id, default: 0] == 0 {
            drained.append(session)
            state.pendingInvalidations.removeValue(forKey: id)
        }
        state.dataSessions.removeAll()
        state.downloadSessions.removeAll()
        return drained
    }

    static func scheduleInvalidation(
        _ sessionID: UInt64,
        session: URLSession,
        in state: inout SessionPoolState
    ) -> URLSession? {
        if state.activeCheckouts[sessionID, default: 0] == 0 {
            state.pendingInvalidations.removeValue(forKey: sessionID)
            return session
        }
        state.pendingInvalidations[sessionID] = session
        return nil
    }

    static func evictStaleSessions(
        in state: inout SessionPoolState,
        matching proxyKey: NormalizedProxyKey
    ) -> [URLSession] {
        var readyToInvalidate: [URLSession] = []
        var evictedCount = 0
        if state.hasActiveProxyKey && state.activeProxyKey != proxyKey {
            for (key, pooled) in state.dataSessions where key.proxyKey != proxyKey {
                state.dataSessions.removeValue(forKey: key)
                evictedCount += 1
                if let ready = scheduleInvalidation(pooled.id, session: pooled.session, in: &state) {
                    readyToInvalidate.append(ready)
                }
            }
            for (key, pooled) in state.downloadSessions where key.proxyKey != proxyKey {
                state.downloadSessions.removeValue(forKey: key)
                evictedCount += 1
                if let ready = scheduleInvalidation(pooled.id, session: pooled.session, in: &state) {
                    readyToInvalidate.append(ready)
                }
            }
            state.evictedSessionCount += evictedCount
        }
        state.activeProxyKey = proxyKey
        state.hasActiveProxyKey = true
        return readyToInvalidate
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
    internal var activeCheckoutCount: Int { sessionPool.withLock { $0.activeCheckouts.values.reduce(0, +) } }
    internal var pendingInvalidationCount: Int { sessionPool.withLock { $0.pendingInvalidations.count } }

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
        try Self.rejectSymlinkIfPresent(at: destinationURL.deletingLastPathComponent())
        try Self.rejectSymlinkIfPresent(at: destinationURL)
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

        do {
            return try await runSingleDownloadAttempt(
                url: url,
                to: destinationURL,
                headers: baseHeaders,
                ifNoneMatch: conditionalETag,
                timeoutTier: timeoutTier,
                proxyConfig: proxyConfig,
                redirectValidator: redirectValidator,
                onProgress: onProgress
            )
        } catch let transportError as DownloadTransportError
            where conditionalETag != nil && !Task.isCancelled
            && Self.isConditionalRetryableTransportError(transportError.code)
        {
            do {
                return try await runSingleDownloadAttempt(
                    url: url,
                    to: destinationURL,
                    headers: baseHeaders,
                    ifNoneMatch: nil,
                    timeoutTier: timeoutTier,
                    proxyConfig: proxyConfig,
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

    private func runSingleDownloadAttempt(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        ifNoneMatch: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws -> HTTPDownloadResult {
        let acquired = acquireDownloadSession(timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        defer {
            releaseCheckout(
                sessionID: acquired.pooled.id,
                transientSession: acquired.transient ? acquired.pooled.session : nil
            )
        }
        return try await performStreamingDownload(
            using: acquired.pooled,
            url: url,
            to: destinationURL,
            headers: headers,
            ifNoneMatch: ifNoneMatch,
            timeoutTier: timeoutTier,
            diskSpaceChecker: diskSpaceChecker,
            nowProvider: nowProvider,
            redirectValidator: redirectValidator,
            onProgress: onProgress
        )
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
            releaseCheckout(
                sessionID: acquired.pooled.id,
                transientSession: acquired.transient ? acquired.pooled.session : nil
            )
        }

        let data: Data
        let rawResponse: URLResponse
        do {
            (data, rawResponse) = try await acquired.pooled.session.data(for: request)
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

}
