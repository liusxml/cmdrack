import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import RackCore

@Suite("BrewRubySourceLoader")
struct BrewRubySourceLoaderTests {
    private final class StubFetcher: HTTPFetching, Sendable {
        let statusCode: Int
        let body: Data
        private let requestedURLs = Mutex<[URL]>([])

        init(statusCode: Int = 200, body: Data = Data()) {
            self.statusCode = statusCode
            self.body = body
        }

        var capturedURLs: [URL] { requestedURLs.withLock { $0 } }

        func fetch(
            url: URL,
            method: String,
            headers: [String: String],
            etag: String?,
            timeoutTier: HTTPTimeoutTier,
            proxyConfig: ProxyConfig?
        ) async throws(RackError) -> HTTPResponse {
            requestedURLs.withLock { $0.append(url) }
            return HTTPResponse(statusCode: statusCode, headers: [:], body: body)
        }

        func probe(
            url: URL,
            method: String,
            headers: [String: String],
            timeoutTier: HTTPTimeoutTier,
            proxyConfig: ProxyConfig?
        ) async throws(RackError) -> HTTPResponse {
            HTTPResponse(statusCode: statusCode, headers: [:], body: Data())
        }

        func download(
            url: URL,
            to destinationURL: URL,
            headers: [String: String],
            minimumRequiredBytes: Int64?,
            timeoutTier: HTTPTimeoutTier,
            proxyConfig: ProxyConfig?,
            onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
        ) async throws(RackError) -> HTTPDownloadResult {
            HTTPDownloadResult(fileURL: destinationURL, statusCode: statusCode, etag: nil, bytesWritten: 0)
        }
    }

    private func makeWorkspace(_ prefix: String) throws -> (URL, AppPaths) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-ruby-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, AppPaths.isolated(root: root))
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { byte in
            let s = String(byte, radix: 16, uppercase: false)
            return s.count == 1 ? "0" + s : s
        }.joined()
    }

    @Test("Builds deterministic CoreTap lib*, regular Formula, Cask, and third-party GitHub Raw URLs")
    func relativePathsAndRemoteURLs() {
        #expect(BrewRubySourceLoader.relativeSourcePath(kind: .formula, token: "jq") == "Formula/j/jq.rb")
        #expect(BrewRubySourceLoader.relativeSourcePath(kind: .formula, token: "libpng") == "Formula/lib/libpng.rb")
        #expect(BrewRubySourceLoader.relativeSourcePath(kind: .cask, token: "ghostty") == "Casks/g/ghostty.rb")
        #expect(
            BrewRubySourceLoader.relativeSourcePath(
                kind: .formula, token: "jq", explicitPath: "Formula/j/jq.rb"
            ) == "Formula/j/jq.rb"
        )
        #expect(
            BrewRubySourceLoader.relativeSourcePath(
                kind: .formula, token: "jq", explicitPath: "../escape.rb"
            ) == "Formula/j/jq.rb"
        )

        let head = "0123456789abcdef0123456789abcdef01234567"
        let libURL = BrewRubySourceLoader.remoteRawURL(
            kind: .formula, token: "libyaml", tap: "homebrew/core", tapGitHead: head
        )
        #expect(
            libURL?.absoluteString
                == "https://raw.githubusercontent.com/Homebrew/homebrew-core/\(head)/Formula/lib/libyaml.rb"
        )

        let caskURL = BrewRubySourceLoader.remoteRawURL(
            kind: .cask, token: "ghostty", tap: "homebrew/cask", tapGitHead: "invalid-ref"
        )
        #expect(
            caskURL?.absoluteString
                == "https://raw.githubusercontent.com/Homebrew/homebrew-cask/HEAD/Casks/g/ghostty.rb"
        )

        let thirdPartyURL = BrewRubySourceLoader.remoteRawURL(
            kind: .formula, token: "myowner/mytool/cli", tap: "myowner/mytool", tapGitHead: nil
        )
        #expect(
            thirdPartyURL?.absoluteString
                == "https://raw.githubusercontent.com/myowner/homebrew-mytool/HEAD/Formula/c/cli.rb"
        )
        #expect(
            BrewRubySourceLoader.remoteRawURL(kind: .formula, token: "x", tap: "bad..tap/name") == nil
        )
    }

    @Test("Downloads GitHub Raw source and enforces SHA-256 verification and tampered rejection")
    func remoteFetchAndSHA256Verification() async throws {
        let (root, paths) = try makeWorkspace("remote")
        defer { try? FileManager.default.removeItem(at: root) }

        let rubyBytes = Data("class Libfoo < Formula\n  desc \"Sample\"\nend\n".utf8)
        let goodDigest = sha256Hex(rubyBytes)
        let head = "abcdef0123456789abcdef0123456789abcdef01"
        let id = BrewPackageID.canonical(kind: .formula, token: "libfoo", tap: "homebrew/core")
        let detail = BrewCatalogDetailRecord(
            id: id,
            tapGitHead: head,
            rubySourcePath: "Formula/lib/libfoo.rb",
            rubySourceSHA256: goodDigest
        )

        let fetcher = StubFetcher(statusCode: 200, body: rubyBytes)
        let loader = BrewRubySourceLoader(paths: paths, httpFetcher: fetcher)
        let doc = try await loader.loadSource(kind: .formula, token: "libfoo", detailOverride: detail)
        #expect(doc.origin == .githubRaw)
        #expect(doc.isDigestVerified == true)
        #expect(doc.sha256 == goodDigest)
        #expect(doc.content.contains("class Libfoo"))
        #expect(
            fetcher.capturedURLs.first?.absoluteString
                == "https://raw.githubusercontent.com/Homebrew/homebrew-core/\(head)/Formula/lib/libfoo.rb"
        )

        // Tampered payload MUST hard-fail with pkgSignatureInvalid.
        let tamperedDetail = BrewCatalogDetailRecord(
            id: id,
            tapGitHead: head,
            rubySourcePath: "Formula/lib/libfoo.rb",
            rubySourceSHA256: String(repeating: "f", count: 64)
        )
        do {
            _ = try await loader.loadSource(kind: .formula, token: "libfoo", detailOverride: tamperedDetail)
            Issue.record("Expected pkgSignatureInvalid on SHA-256 mismatch.")
        } catch .pkgSignatureInvalid {
            // Expected.
        }

        // Non-2xx status throws networkError.
        let notFoundLoader = BrewRubySourceLoader(paths: paths, httpFetcher: StubFetcher(statusCode: 404))
        do {
            _ = try await notFoundLoader.loadSource(kind: .formula, token: "libfoo", detailOverride: nil)
            Issue.record("Expected networkError on HTTP 404.")
        } catch .networkError {
            // Expected.
        }
    }

    @Test("Prefers local non-symlink tap checkout and marks missing digest as unverified")
    func localCheckoutAndCatalogLookup() async throws {
        let (root, paths) = try makeWorkspace("local")
        defer { try? FileManager.default.removeItem(at: root) }

        let tapFile = paths.homebrewPrefixURL
            .appendingPathComponent("Library/Taps/homebrew/homebrew-core/Formula/j/jq.rb", isDirectory: false)
        try FileManager.default.createDirectory(
            at: tapFile.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let content = Data("class Jq < Formula\nend\n".utf8)
        try content.write(to: tapFile)

        let fetcher = StubFetcher(statusCode: 500)
        let loader = BrewRubySourceLoader(paths: paths, httpFetcher: fetcher)
        let doc = try await loader.loadSource(kind: .formula, token: "jq")
        #expect(doc.origin == .localTap)
        #expect(doc.isDigestVerified == false)
        #expect(doc.sha256 == sha256Hex(content))
        #expect(fetcher.capturedURLs.isEmpty)

        // Verify symlinked local file is ignored and loader falls back to remote fetch.
        let symlinkTarget = root.appendingPathComponent("evil.rb")
        try Data("evil".utf8).write(to: symlinkTarget)
        try FileManager.default.removeItem(at: tapFile)
        try FileManager.default.createSymbolicLink(at: tapFile, withDestinationURL: symlinkTarget)
        #expect(loader.localCheckoutURL(kind: .formula, token: "jq", tap: "homebrew/core") == nil)
    }

    @Test("Computes Casks/font/font-<c> shard path, rejects ancestor symlinks, and fails closed on malformed SHA-256")
    func fontShardAncestorSymlinkAndMalformedDigest() async throws {
        let (root, paths) = try makeWorkspace("hardening")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(
            BrewRubySourceLoader.relativeSourcePath(kind: .cask, token: "font-jetbrains-mono")
                == "Casks/font/font-j/font-jetbrains-mono.rb"
        )
        let fontURL = BrewRubySourceLoader.remoteRawURL(
            kind: .cask, token: "font-jetbrains-mono", tap: "homebrew/cask", tapGitHead: nil
        )
        #expect(
            fontURL?.absoluteString
                == "https://raw.githubusercontent.com/Homebrew/homebrew-cask/HEAD/Casks/font/font-j/font-jetbrains-mono.rb"
        )

        // Ancestor symlink inside tap checkout MUST be rejected.
        let realShard = root.appendingPathComponent("real-shard", isDirectory: true)
        try FileManager.default.createDirectory(at: realShard, withIntermediateDirectories: true)
        try Data("class Jq < Formula; end\n".utf8).write(to: realShard.appendingPathComponent("jq.rb"))
        let formulaRoot = paths.homebrewPrefixURL.appendingPathComponent("Library/Taps/homebrew/homebrew-core/Formula")
        try FileManager.default.createDirectory(at: formulaRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: formulaRoot.appendingPathComponent("j").path,
            withDestinationPath: realShard.path
        )
        let loader = BrewRubySourceLoader(
            paths: paths, httpFetcher: StubFetcher(statusCode: 200, body: Data("ok".utf8))
        )
        #expect(loader.localCheckoutURL(kind: .formula, token: "jq", tap: "homebrew/core") == nil)

        // Non-empty malformed ruby_source_sha256 MUST fail closed with pkgSignatureInvalid.
        let id = BrewPackageID.canonical(kind: .cask, token: "font-jetbrains-mono", tap: "homebrew/cask")
        for badDigest in ["not-a-sha", "abcd", "   "] {
            let detail = BrewCatalogDetailRecord(id: id, rubySourceSHA256: badDigest)
            do {
                _ = try await loader.loadSource(kind: .cask, token: "font-jetbrains-mono", detailOverride: detail)
                Issue.record("Expected pkgSignatureInvalid for malformed digest '\(badDigest)'.")
            } catch .pkgSignatureInvalid {
                // Expected.
            }
        }
    }
}
