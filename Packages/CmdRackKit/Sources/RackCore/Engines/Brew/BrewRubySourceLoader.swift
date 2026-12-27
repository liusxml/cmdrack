import CryptoKit
public import Foundation

public enum BrewRubySourceOrigin: String, Codable, Sendable, Equatable {
    case localTap = "local_tap"
    case githubRaw = "github_raw"
}

public struct BrewRubySourceDocument: Sendable, Equatable {
    public let packageID: String
    public let token: String
    public let kind: PackageKind
    public let tap: String
    public let relativePath: String
    public let sourceURL: URL
    public let origin: BrewRubySourceOrigin
    public let content: String
    public let sha256: String
    public let expectedSHA256: String?
    public let isDigestVerified: Bool

    public init(
        packageID: String, token: String, kind: PackageKind, tap: String, relativePath: String,
        sourceURL: URL, origin: BrewRubySourceOrigin, content: String, sha256: String,
        expectedSHA256: String?, isDigestVerified: Bool
    ) {
        self.packageID = packageID
        self.token = token
        self.kind = kind
        self.tap = tap
        self.relativePath = relativePath
        self.sourceURL = sourceURL
        self.origin = origin
        self.content = content
        self.sha256 = sha256
        self.expectedSHA256 = expectedSHA256
        self.isDigestVerified = isDigestVerified
    }
}

/// Loads Homebrew Formula/Cask Ruby source definitions strictly from local tap checkouts
/// or pinned GitHub Raw URLs verified with SHA-256 — never invoking `brew dev-cmd` or
/// mutating `homebrew.devcmdrun`.
public struct BrewRubySourceLoader: Sendable {
    public let paths: AppPaths
    private let httpFetcher: any HTTPFetching
    private let catalogStore: CatalogStore?

    public init(
        paths: AppPaths = .live(),
        httpFetcher: any HTTPFetching = EphemeralHTTPFetcher(),
        catalogStore: CatalogStore? = nil
    ) {
        self.paths = paths
        self.httpFetcher = httpFetcher
        self.catalogStore = catalogStore
    }

    /// Computes the deterministic Homebrew tap-relative Ruby source path.
    /// Core Formulae live under `Formula/lib/<name>.rb` for `lib*` tokens and `Formula/<c>/<name>.rb` otherwise.
    public static func relativeSourcePath(
        kind: PackageKind,
        token: String,
        explicitPath: String? = nil
    ) -> String {
        if let explicitPath = sanitizeRelativePath(explicitPath) {
            return explicitPath
        }
        let lowered = normalizedShortToken(token)
        let shard = shardDirectory(kind: kind, loweredToken: lowered)
        let rootDir = kind == .cask ? "Casks" : "Formula"
        return "\(rootDir)/\(shard)/\(lowered).rb"
    }

    /// Builds the pinned GitHub Raw URL for official (`homebrew/core`, `homebrew/cask`) or
    /// third-party (`<user>/<repo>`) taps using `tap_git_head` when valid.
    public static func remoteRawURL(
        kind: PackageKind,
        token: String,
        tap: String,
        tapGitHead: String? = nil,
        explicitPath: String? = nil
    ) -> URL? {
        let normalizedTap = BrewPackageID.normalizeTap(tap, for: kind)
        let parts = normalizedTap.split(separator: "/").map(String.init)
        guard parts.count == 2,
            Self.isSafeRepoSegment(parts[0]),
            Self.isSafeRepoSegment(parts[1])
        else {
            return nil
        }

        let owner: String
        let repo: String
        if parts[0] == "homebrew" && (parts[1] == "core" || parts[1] == "cask") {
            owner = "Homebrew"
            repo = "homebrew-\(parts[1])"
        } else {
            owner = parts[0]
            repo = parts[1].hasPrefix("homebrew-") ? parts[1] : "homebrew-\(parts[1])"
        }

        let ref = validatedGitRef(tapGitHead) ?? "HEAD"
        let relPath = relativeSourcePath(kind: kind, token: token, explicitPath: explicitPath)
        guard isSafeRelativePath(relPath) else { return nil }

        var components = URLComponents()
        components.scheme = "https"
        components.host = "raw.githubusercontent.com"
        components.path = "/\(owner)/\(repo)/\(ref)/\(relPath)"
        return components.url
    }

    /// Checks for a non-symlink local Tap checkout file matching the package path.
    public func localCheckoutURL(
        kind: PackageKind,
        token: String,
        tap: String,
        explicitPath: String? = nil
    ) -> URL? {
        let normalizedTap = BrewPackageID.normalizeTap(tap, for: kind)
        let parts = normalizedTap.split(separator: "/").map(String.init)
        guard parts.count == 2,
            Self.isSafeRepoSegment(parts[0]),
            Self.isSafeRepoSegment(parts[1])
        else {
            return nil
        }

        let repoDirName = parts[1].hasPrefix("homebrew-") ? parts[1] : "homebrew-\(parts[1])"
        let tapRoot = paths.homebrewPrefixURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Taps", isDirectory: true)
            .appendingPathComponent(parts[0], isDirectory: true)
            .appendingPathComponent(repoDirName, isDirectory: true)

        let relPath = Self.relativeSourcePath(kind: kind, token: token, explicitPath: explicitPath)
        let rootDir = kind == .cask ? "Casks" : "Formula"
        let shortToken = Self.normalizedShortToken(token)
        let candidates = [
            tapRoot.appendingPathComponent(relPath, isDirectory: false),
            tapRoot.appendingPathComponent("\(rootDir)/\(shortToken).rb", isDirectory: false),
            tapRoot.appendingPathComponent("\(shortToken).rb", isDirectory: false),
        ]

        for candidate in candidates {
            let status = UnsafeDarwinBridge.inspectPath(candidate.path)
            if status.exists && !status.isSymlink {
                return candidate
            }
        }
        return nil
    }

    /// Loads Ruby source from local tap checkout (if present) or pinned GitHub Raw URL,
    /// strictly rejecting content whose SHA-256 digest does not match `brew_catalog_detail.ruby_source_sha256`.
    public func loadSource(
        kind: PackageKind, token: String, tap: String? = nil,
        detailOverride: BrewCatalogDetailRecord? = nil, proxyConfig: ProxyConfig? = nil
    ) async throws(RackError) -> BrewRubySourceDocument {
        let normalizedTap = BrewPackageID.normalizeTap(tap, for: kind)
        let canonicalID = BrewPackageID.canonical(kind: kind, token: token, tap: normalizedTap)
        let detail: BrewCatalogDetailRecord?
        if let detailOverride {
            detail = detailOverride
        } else if let catalogStore {
            detail = try catalogStore.brewCatalog.detail(forID: canonicalID)
        } else {
            detail = nil
        }
        let relPath = Self.relativeSourcePath(
            kind: kind,
            token: token,
            explicitPath: detail?.rubySourcePath
        )
        let expectedDigest = normalizedExpectedSHA256(detail?.rubySourceSHA256)

        if let localURL = localCheckoutURL(
            kind: kind,
            token: token,
            tap: normalizedTap,
            explicitPath: detail?.rubySourcePath
        ) {
            let data: Data
            do {
                data = try Data(contentsOf: localURL)
            } catch {
                throw .ioError(path: localURL.path, detail: error.localizedDescription)
            }
            return try buildVerifiedDocument(
                packageID: canonicalID, token: token, kind: kind, tap: normalizedTap,
                relativePath: relPath, sourceURL: localURL, origin: .localTap,
                data: data, expectedDigest: expectedDigest
            )
        }

        guard
            let remoteURL = Self.remoteRawURL(
                kind: kind,
                token: token,
                tap: normalizedTap,
                tapGitHead: detail?.tapGitHead,
                explicitPath: detail?.rubySourcePath
            )
        else {
            throw .networkError(detail: "Unable to construct safe GitHub Raw URL for '\(normalizedTap)/\(token)'.")
        }

        let response = try await httpFetcher.fetch(
            url: remoteURL,
            method: "GET",
            headers: [:],
            etag: nil,
            timeoutTier: .apiMetadata,
            proxyConfig: proxyConfig
        )
        guard (200..<300).contains(response.statusCode) else {
            throw .networkError(
                detail: "HTTP \(response.statusCode) while fetching Ruby source for '\(token)'."
            )
        }

        return try buildVerifiedDocument(
            packageID: canonicalID,
            token: token,
            kind: kind,
            tap: normalizedTap,
            relativePath: relPath,
            sourceURL: remoteURL,
            origin: .githubRaw,
            data: response.body,
            expectedDigest: expectedDigest
        )
    }

    // MARK: - Private Verification & Path Helpers

    private func buildVerifiedDocument(
        packageID: String,
        token: String,
        kind: PackageKind,
        tap: String,
        relativePath: String,
        sourceURL: URL,
        origin: BrewRubySourceOrigin,
        data: Data,
        expectedDigest: String?
    ) throws(RackError) -> BrewRubySourceDocument {
        let actualDigest = Self.sha256Hex(of: data)
        if let expectedDigest {
            guard actualDigest == expectedDigest else {
                throw .pkgSignatureInvalid(
                    detail:
                        "Ruby source SHA-256 mismatch for '\(token)' (expected \(expectedDigest), got \(actualDigest))."
                )
            }
        }

        let text = String(decoding: data, as: UTF8.self)
        return BrewRubySourceDocument(
            packageID: packageID,
            token: token,
            kind: kind,
            tap: tap,
            relativePath: relativePath,
            sourceURL: sourceURL,
            origin: origin,
            content: text,
            sha256: actualDigest,
            expectedSHA256: expectedDigest,
            isDigestVerified: expectedDigest != nil
        )
    }

    private func normalizedExpectedSHA256(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            trimmed.count == 64,
            trimmed.unicodeScalars.allSatisfy({
                ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x61 && $0.value <= 0x66)
            })
        else {
            return nil
        }
        return trimmed
    }

    private static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { byte in
            let hi = Int(byte >> 4)
            let lo = Int(byte & 0x0F)
            return String(hexDigits[hi]) + String(hexDigits[lo])
        }.joined()
    }

    private static let hexDigits: [Character] = Array("0123456789abcdef")

    private static func normalizedShortToken(_ token: String) -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let last = trimmed.split(separator: "/").last {
            return String(last)
        }
        return trimmed
    }

    private static func shardDirectory(kind: PackageKind, loweredToken: String) -> String {
        if kind == .formula && loweredToken.hasPrefix("lib") {
            return "lib"
        }
        if let first = loweredToken.first {
            return String(first)
        }
        return "_"
    }

    private static func validatedGitRef(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            trimmed.count >= 7 && trimmed.count <= 40,
            trimmed.unicodeScalars.allSatisfy({
                ($0.value >= 0x30 && $0.value <= 0x39)
                    || ($0.value >= 0x41 && $0.value <= 0x46)
                    || ($0.value >= 0x61 && $0.value <= 0x66)
            })
        else {
            return nil
        }
        return trimmed.lowercased()
    }

    private static func sanitizeRelativePath(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty,
            isSafeRelativePath(trimmed)
        else {
            return nil
        }
        return trimmed
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        return segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func isSafeRepoSegment(_ segment: String) -> Bool {
        guard !segment.isEmpty, segment != ".", !segment.contains("..") else { return false }
        return segment.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "-" || scalar == "_" || scalar == "."
        }
    }
}
