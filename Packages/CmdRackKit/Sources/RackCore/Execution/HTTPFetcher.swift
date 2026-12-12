import CFNetwork
public import Foundation
import os

/// Tiered HTTP timeouts aligned with CmdRack network contracts.
public enum HTTPTimeoutTier: String, Sendable, Equatable, CaseIterable {
    /// Connectivity & proxy probes (`5 s`).
    case probe
    /// Catalog / registry JSON API metadata fetches (`30 s`).
    case apiMetadata
    /// Large installer / binary downloads (`300 s`).
    case largeDownload

    public var timeoutInterval: TimeInterval {
        switch self {
        case .probe:
            5
        case .apiMetadata:
            30
        case .largeDownload:
            300
        }
    }

    public var requestTimeout: TimeInterval {
        switch self {
        case .probe:
            5
        case .apiMetadata:
            30
        case .largeDownload:
            30
        }
    }

    public var resourceTimeout: TimeInterval {
        timeoutInterval
    }
}

/// Response returned by `HTTPFetching.fetch(...)`.
public struct HTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let etag: String?
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], etag: String? = nil, body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.etag = etag
        self.body = body
    }

    public var isNotModified: Bool {
        statusCode == 304
    }

    public func headerValue(for name: String) -> String? {
        if let direct = headers[name] {
            return direct
        }
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }
}

/// Byte-level streaming download progress.
public struct HTTPDownloadProgress: Sendable, Equatable {
    public let bytesWritten: Int64
    public let totalBytesExpected: Int64?

    public init(bytesWritten: Int64, totalBytesExpected: Int64?) {
        self.bytesWritten = bytesWritten
        self.totalBytesExpected = totalBytesExpected
    }

    public var fractionCompleted: Double? {
        guard let totalBytesExpected, totalBytesExpected > 0 else {
            return nil
        }
        return min(1.0, max(0.0, Double(bytesWritten) / Double(totalBytesExpected)))
    }
}

/// Completed download metadata returned by `HTTPFetching.download(...)`.
public struct HTTPDownloadResult: Sendable, Equatable {
    public let fileURL: URL
    public let statusCode: Int
    public let etag: String?
    public let bytesWritten: Int64

    public init(fileURL: URL, statusCode: Int, etag: String? = nil, bytesWritten: Int64) {
        self.fileURL = fileURL
        self.statusCode = statusCode
        self.etag = etag
        self.bytesWritten = bytesWritten
    }
}

/// Unified headless HTTP transport contract.
public protocol HTTPFetching: Sendable {
    func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse

    /// Performs a raw HTTP connectivity probe, returning non-2xx HTTP responses (e.g. HTTP 503)
    /// without converting HTTP status codes into transport errors.
    func probe(
        url: URL,
        method: String,
        headers: [String: String],
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse

    func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult

    func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult
}

extension HTTPFetching {
    public func fetch(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        etag: String? = nil,
        timeoutTier: HTTPTimeoutTier = .apiMetadata,
        proxyConfig: ProxyConfig? = nil
    ) async throws(RackError) -> HTTPResponse {
        try await fetch(
            url: url,
            method: method,
            headers: headers,
            etag: etag,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig
        )
    }

    public func probe(
        url: URL,
        method: String = "HEAD",
        headers: [String: String] = [:],
        timeoutTier: HTTPTimeoutTier = .probe,
        proxyConfig: ProxyConfig? = nil
    ) async throws(RackError) -> HTTPResponse {
        try await fetch(
            url: url,
            method: method,
            headers: headers,
            etag: nil,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig
        )
    }

    public func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String] = [:],
        minimumRequiredBytes: Int64? = nil,
        timeoutTier: HTTPTimeoutTier = .largeDownload,
        proxyConfig: ProxyConfig? = nil,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)? = nil
    ) async throws(RackError) -> HTTPDownloadResult {
        try await download(
            url: url,
            to: destinationURL,
            headers: headers,
            minimumRequiredBytes: minimumRequiredBytes,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            onProgress: onProgress
        )
    }

    public func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String] = [:],
        minimumRequiredBytes: Int64? = nil,
        timeoutTier: HTTPTimeoutTier = .largeDownload,
        proxyConfig: ProxyConfig? = nil,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)? = nil
    ) async throws(RackError) -> HTTPDownloadResult {
        _ = redirectValidator
        return try await download(
            url: url,
            to: destinationURL,
            headers: headers,
            minimumRequiredBytes: minimumRequiredBytes,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            onProgress: onProgress
        )
    }
}

/// Ephemeral `URLSession` HTTP client enforcing isolated cache/cookies, dynamic proxy binding,
/// tiered timeouts, `ETag`/`If-None-Match` (`304`), and pre-flight disk-space checks on downloads.
public final class EphemeralHTTPFetcher: HTTPFetching, Sendable {
    public typealias ConfigurationMutator = @Sendable (URLSessionConfiguration) -> Void
    public typealias DiskSpaceChecker = @Sendable (URL) throws -> Int64
    public typealias ProxyConfigProvider = @Sendable () -> ProxyConfig?

    private let defaultProxyProvider: ProxyConfigProvider?
    private let configurationMutator: ConfigurationMutator?
    private let diskSpaceChecker: DiskSpaceChecker

    public init(
        defaultProxyProvider: ProxyConfigProvider? = nil,
        configurationMutator: ConfigurationMutator? = nil,
        diskSpaceChecker: DiskSpaceChecker? = nil
    ) {
        self.defaultProxyProvider = defaultProxyProvider
        self.configurationMutator = configurationMutator
        self.diskSpaceChecker = diskSpaceChecker ?? Self.defaultAvailableDiskSpace(at:)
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

    /// Pure factory building an ephemeral `URLSessionConfiguration` with HTTP/HTTPS `connectionProxyDictionary`.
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

    /// Translates `ProxyConfig` into a CFNetwork `connectionProxyDictionary` (`HTTP`/`HTTPS` + `noProxy`).
    public static func buildProxyDictionary(from proxyConfig: ProxyConfig) -> [AnyHashable: Any]? {
        switch proxyConfig.mode {
        case .disabled:
            return [:]
        case .system:
            return nil
        case .manual:
            var dict: [AnyHashable: Any] = [:]

            let effectiveHTTP = proxyConfig.httpProxy ?? proxyConfig.allProxy
            if let httpEndpoint = parseHTTPProxyEndpoint(effectiveHTTP) {
                dict[kCFNetworkProxiesHTTPEnable as String] = 1
                dict[kCFNetworkProxiesHTTPProxy as String] = httpEndpoint.host
                dict[kCFNetworkProxiesHTTPPort as String] = httpEndpoint.port
            }

            let effectiveHTTPS = proxyConfig.httpsProxy ?? proxyConfig.allProxy
            if let httpsEndpoint = parseHTTPProxyEndpoint(effectiveHTTPS) {
                dict[kCFNetworkProxiesHTTPSEnable as String] = 1
                dict[kCFNetworkProxiesHTTPSProxy as String] = httpsEndpoint.host
                dict[kCFNetworkProxiesHTTPSPort as String] = httpsEndpoint.port
            }

            if let rawNoProxy = proxyConfig.noProxy {
                let exceptions =
                    rawNoProxy
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !exceptions.isEmpty {
                    dict[kCFNetworkProxiesExceptionsList as String] = exceptions
                }
            }

            return dict
        }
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
            etag: nil,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            validateStatus: false
        )
    }

    private func executeFetch(
        url: URL,
        method: String,
        headers: [String: String],
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        validateStatus: Bool
    ) async throws(RackError) -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeoutTier.requestTimeout
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let config = makeSessionConfiguration(timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let rawResponse: URLResponse
        do {
            (data, rawResponse) = try await session.data(for: request)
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
        let statusCode = httpResponse.statusCode

        if statusCode == 304 {
            return HTTPResponse(
                statusCode: 304,
                headers: responseHeaders,
                etag: responseETag ?? etag,
                body: Data()
            )
        }

        if validateStatus, let statusError = Self.validateHTTPStatus(statusCode, headers: responseHeaders, url: url) {
            throw statusError
        }

        return HTTPResponse(
            statusCode: statusCode,
            headers: responseHeaders,
            etag: responseETag,
            body: data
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
        let destStatus = UnsafeDarwinBridge.inspectPath(destinationURL.path)
        if destStatus.exists, destStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: destinationURL.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: destinationURL.path, target: target)
        }

        if let minimumRequiredBytes, minimumRequiredBytes > 0 {
            try verifyDiskSpace(for: destinationURL, requiredBytes: minimumRequiredBytes)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutTier.requestTimeout
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        let config = makeSessionConfiguration(timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        let bridge = DownloadTaskBridge(
            sourceURL: url,
            destinationURL: destinationURL,
            diskSpaceChecker: diskSpaceChecker,
            redirectValidator: redirectValidator,
            onProgress: onProgress
        )
        let session = URLSession(configuration: config, delegate: bridge, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let task = session.downloadTask(with: request)
                    bridge.start(task: task, continuation: continuation)
                }
            } onCancel: {
                bridge.cancel()
                session.invalidateAndCancel()
            }
        } catch let rackError as RackError {
            throw rackError
        } catch {
            throw .networkError(detail: CredentialRedactor.redact(error.localizedDescription))
        }
    }

    // MARK: - Helpers

    internal static func defaultAvailableDiskSpace(at directoryURL: URL) throws -> Int64 {
        let probeURL = nearestExistingDirectory(from: directoryURL)
        let values = try probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let capacity = values.volumeAvailableCapacityForImportantUsage else {
            throw RackError.ioError(
                path: probeURL.path,
                detail: "Unable to determine available volume capacity."
            )
        }
        return capacity
    }

    fileprivate static func sharesVolume(_ urlA: URL, _ urlB: URL) -> Bool {
        let existingA = nearestExistingDirectory(from: urlA)
        let existingB = nearestExistingDirectory(from: urlB)
        guard
            let idA = try? existingA.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
            let idB = try? existingB.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        else {
            return false
        }
        return idA.isEqual(idB)
    }

    fileprivate static func nearestExistingDirectory(from url: URL) -> URL {
        var current = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return current
    }

    private func verifyDiskSpace(for destinationURL: URL, requiredBytes: Int64) throws(RackError) {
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

    fileprivate static func extractHeaders(from response: HTTPURLResponse) -> [String: String] {
        var result: [String: String] = [:]
        for (rawKey, rawValue) in response.allHeaderFields {
            let key = String(describing: rawKey)
            let value = String(describing: rawValue)
            result[key] = value
        }
        return result
    }

    fileprivate static func headerValue(_ name: String, in headers: [String: String]) -> String? {
        if let direct = headers[name] {
            return direct
        }
        let target = name.lowercased()
        return headers.first { $0.key.lowercased() == target }?.value
    }

    fileprivate static func validateHTTPStatus(
        _ statusCode: Int,
        headers: [String: String],
        url: URL
    ) -> RackError? {
        if statusCode == 429
            || (statusCode == 403 && headerValue("X-RateLimit-Remaining", in: headers) == "0")
        {
            let retryAfter = headerValue("Retry-After", in: headers).flatMap {
                Int($0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let source = url.host ?? CredentialRedactor.redact(url.absoluteString)
            return .rateLimited(source: source, retryAfter: retryAfter)
        }
        guard (200..<300).contains(statusCode) else {
            return .networkError(
                detail: "HTTP \(statusCode) for \(CredentialRedactor.redact(url.absoluteString))."
            )
        }
        return nil
    }

    private static func parseHTTPProxyEndpoint(_ raw: String?) -> (host: String, port: Int)? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
            return nil
        }
        let scheme = components.scheme?.lowercased()
        guard scheme == "http" || scheme == "https" else {
            return nil
        }
        guard let host = components.host, !host.isEmpty else {
            return nil
        }
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else {
            return nil
        }
        return (host: host, port: port)
    }
}

// MARK: - Streaming Download Delegate Bridge

private final class DownloadTaskBridge: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var task: URLSessionDownloadTask?
        var continuation: CheckedContinuation<HTTPDownloadResult, any Error>?
        var didCheckExpectedDiskSpace = false
        var bytesWritten: Int64 = 0
        var cancelled = false
        var isPublishing = false
    }

    private let sourceURL: URL
    private let destinationURL: URL
    private let diskSpaceChecker: EphemeralHTTPFetcher.DiskSpaceChecker
    private let redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?
    private let onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        sourceURL: URL,
        destinationURL: URL,
        diskSpaceChecker: @escaping EphemeralHTTPFetcher.DiskSpaceChecker,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)? = nil,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) {
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.diskSpaceChecker = diskSpaceChecker
        self.redirectValidator = redirectValidator
        self.onProgress = onProgress
        super.init()
    }

    func start(
        task: URLSessionDownloadTask,
        continuation: CheckedContinuation<HTTPDownloadResult, any Error>
    ) {
        let shouldCancelImmediately: Bool = state.withLock { locked in
            if locked.cancelled {
                return true
            }
            locked.task = task
            locked.continuation = continuation
            return false
        }

        if shouldCancelImmediately {
            task.cancel()
            continuation.resume(throwing: RackError.networkError(detail: "Download was cancelled."))
        } else {
            task.resume()
        }
    }

    func cancel() {
        let (task, continuation): (URLSessionDownloadTask?, CheckedContinuation<HTTPDownloadResult, any Error>?) =
            state.withLock { locked in
                locked.cancelled = true
                if locked.isPublishing {
                    // Publication is actively committing to disk; let didFinishDownloadingTo settle cleanly.
                    return (nil, nil)
                }
                let activeTask = locked.task
                let pending = locked.continuation
                locked.task = nil
                locked.continuation = nil
                return (activeTask, pending)
            }
        task?.cancel()
        continuation?.resume(throwing: RackError.networkError(detail: "Download was cancelled."))
    }

    private func finish(with result: Result<HTTPDownloadResult, any Error>) {
        let continuation: CheckedContinuation<HTTPDownloadResult, any Error>? = state.withLock { locked in
            let pending = locked.continuation
            locked.continuation = nil
            locked.task = nil
            locked.isPublishing = false
            return pending
        }
        continuation?.resume(with: result)
    }

    // MARK: - URLSessionTaskDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let redirectValidator else {
            completionHandler(request)
            return
        }
        guard let targetURL = request.url else {
            finish(with: .failure(RackError.networkError(detail: "HTTP redirect did not include a target URL.")))
            task.cancel()
            completionHandler(nil)
            return
        }
        do {
            try redirectValidator(targetURL)
            completionHandler(request)
        } catch {
            finish(with: .failure(error))
            task.cancel()
            completionHandler(nil)
        }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let shouldCheckSpace: Bool = state.withLock { locked in
            locked.bytesWritten = totalBytesWritten
            if totalBytesExpectedToWrite > 0, !locked.didCheckExpectedDiskSpace {
                locked.didCheckExpectedDiskSpace = true
                return true
            }
            return false
        }

        if shouldCheckSpace {
            let parentDir = destinationURL.deletingLastPathComponent()
            let requiredAdditional: Int64 =
                if EphemeralHTTPFetcher.sharesVolume(FileManager.default.temporaryDirectory, parentDir) {
                    max(0, totalBytesExpectedToWrite - totalBytesWritten)
                } else {
                    totalBytesExpectedToWrite
                }
            do {
                let available = try diskSpaceChecker(parentDir)
                if available < requiredAdditional {
                    downloadTask.cancel()
                    finish(
                        with: .failure(
                            RackError.ioError(
                                path: destinationURL.path,
                                detail:
                                    "Insufficient disk space: required \(requiredAdditional) additional bytes, available \(available) bytes."
                            )
                        )
                    )
                    return
                }
            } catch let rackError as RackError {
                downloadTask.cancel()
                finish(with: .failure(rackError))
                return
            } catch {
                downloadTask.cancel()
                finish(with: .failure(RackError.ioError(path: parentDir.path, detail: error.localizedDescription)))
                return
            }
        }

        let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        onProgress?(HTTPDownloadProgress(bytesWritten: totalBytesWritten, totalBytesExpected: expected))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let canPublish: Bool = state.withLock { locked in
            if locked.cancelled || locked.continuation == nil {
                return false
            }
            locked.isPublishing = true
            return true
        }
        guard canPublish else { return }

        guard let httpResponse = downloadTask.response as? HTTPURLResponse else {
            finish(
                with: .failure(
                    RackError.networkError(
                        detail: "Received non-HTTP response for \(CredentialRedactor.redact(sourceURL.absoluteString))."
                    )
                )
            )
            return
        }

        let headers = EphemeralHTTPFetcher.extractHeaders(from: httpResponse)
        if let statusError = EphemeralHTTPFetcher.validateHTTPStatus(
            httpResponse.statusCode,
            headers: headers,
            url: sourceURL
        ) {
            finish(with: .failure(statusError))
            return
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

            let existingStatus = UnsafeDarwinBridge.inspectPath(destinationURL.path)
            if existingStatus.exists, existingStatus.isSymlink {
                let target =
                    (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: destinationURL.path)) ?? "<unknown>"
                throw RackError.configSymlinkDetected(path: destinationURL.path, target: target)
            }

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

            if existingStatus.exists {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: stagedURL)
            } else {
                try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? state.withLock { $0.bytesWritten }
            let etag = EphemeralHTTPFetcher.headerValue("ETag", in: headers)

            finish(
                with: .success(
                    HTTPDownloadResult(
                        fileURL: destinationURL,
                        statusCode: httpResponse.statusCode,
                        etag: etag,
                        bytesWritten: fileSize
                    )
                )
            )
        } catch let rackError as RackError {
            finish(with: .failure(rackError))
        } catch {
            finish(with: .failure(RackError.ioError(path: destinationURL.path, detail: error.localizedDescription)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            let detail = CredentialRedactor.redact(error.localizedDescription)
            finish(with: .failure(RackError.networkError(detail: detail)))
        } else {
            finish(with: .failure(RackError.networkError(detail: "Download completed without file output.")))
        }
    }
}
