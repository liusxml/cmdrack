public import Foundation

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
        EphemeralHTTPFetcher.headerValue(name, in: headers)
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
        guard let totalBytesExpected, totalBytesExpected > 0 else { return nil }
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

    func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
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

    func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        etag: String?,
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult
}

extension HTTPFetching {
    // Default witnesses carry NO default arguments so Swift never statically shadows dynamic dispatch
    // through `any HTTPFetching` when callers omit optional parameters.

    public func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        body: Data?,
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        _ = body
        return try await fetch(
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
        method: String,
        headers: [String: String],
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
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
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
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
        var mergedHeaders = headers
        if let etag, !etag.isEmpty, EphemeralHTTPFetcher.headerValue("If-None-Match", in: mergedHeaders) == nil {
            mergedHeaders["If-None-Match"] = etag
        }
        return try await download(
            url: url,
            to: destinationURL,
            headers: mergedHeaders,
            minimumRequiredBytes: minimumRequiredBytes,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            redirectValidator: redirectValidator,
            onProgress: onProgress
        )
    }

    // Convenience default-argument helpers (distinct arities forwarding explicitly to protocol witnesses).

    public func fetch(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        etag: String? = nil,
        timeoutTier: HTTPTimeoutTier = .apiMetadata
    ) async throws(RackError) -> HTTPResponse {
        try await fetch(
            url: url,
            method: method,
            headers: headers,
            body: body,
            etag: etag,
            timeoutTier: timeoutTier,
            proxyConfig: nil
        )
    }

    public func fetch(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeoutTier: HTTPTimeoutTier = .apiMetadata,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        try await fetch(
            url: url,
            method: method,
            headers: headers,
            body: body,
            etag: nil,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig
        )
    }

    public func probe(
        url: URL,
        method: String = "HEAD",
        headers: [String: String] = [:],
        timeoutTier: HTTPTimeoutTier = .probe
    ) async throws(RackError) -> HTTPResponse {
        try await probe(
            url: url,
            method: method,
            headers: headers,
            timeoutTier: timeoutTier,
            proxyConfig: nil
        )
    }

    public func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String] = [:],
        etag: String? = nil,
        minimumRequiredBytes: Int64? = nil,
        timeoutTier: HTTPTimeoutTier = .largeDownload,
        proxyConfig: ProxyConfig? = nil,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)? = nil
    ) async throws(RackError) -> HTTPDownloadResult {
        try await download(
            url: url,
            to: destinationURL,
            headers: headers,
            etag: etag,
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
        headers: [String: String] = [:],
        etag: String? = nil,
        minimumRequiredBytes: Int64? = nil,
        timeoutTier: HTTPTimeoutTier = .largeDownload,
        proxyConfig: ProxyConfig? = nil,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        try await download(
            url: url,
            to: destinationURL,
            headers: headers,
            etag: etag,
            minimumRequiredBytes: minimumRequiredBytes,
            timeoutTier: timeoutTier,
            proxyConfig: proxyConfig,
            redirectValidator: redirectValidator,
            onProgress: nil
        )
    }
}
