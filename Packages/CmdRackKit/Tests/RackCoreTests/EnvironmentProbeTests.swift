import CryptoKit
import Foundation
import Testing
import os

@testable import RackCore

private func makeProbeTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private final class StubCommandRunner: CommandRunning, Sendable {
    typealias Handler = @Sendable (CommandSpec) throws(RackError) -> CommandOutput

    private let specsLock = OSAllocatedUnfairLock(initialState: [CommandSpec]())
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var recordedSpecs: [CommandSpec] {
        specsLock.withLock { $0 }
    }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        specsLock.withLock { $0.append(spec) }
        return try handler(spec)
    }
}

private final class StubHTTPFetcher: HTTPFetching, Sendable {
    struct FetchCall: Sendable {
        let url: URL
        let method: String
        let timeoutTier: HTTPTimeoutTier
        let proxyConfig: ProxyConfig?
    }

    typealias FetchHandler = @Sendable (FetchCall) throws(RackError) -> HTTPResponse
    typealias DownloadHandler =
        @Sendable (
            URL,
            URL,
            (@Sendable (URL) throws(RackError) -> Void)?,
            (@Sendable (HTTPDownloadProgress) -> Void)?
        ) throws(RackError) -> HTTPDownloadResult

    private let fetchCallsLock = OSAllocatedUnfairLock(initialState: [FetchCall]())
    private let downloadCountLock = OSAllocatedUnfairLock(initialState: 0)
    private let fetchHandler: FetchHandler
    private let downloadHandler: DownloadHandler

    init(
        fetchHandler: @escaping FetchHandler = { _ in HTTPResponse(statusCode: 200) },
        downloadHandler: @escaping DownloadHandler = { _, destination, _, onProgress throws(RackError) in
            let payload = Data("mock-homebrew-pkg-bytes".utf8)
            do {
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try payload.write(to: destination)
            } catch {
                throw .ioError(path: destination.path, detail: error.localizedDescription)
            }
            onProgress?(
                HTTPDownloadProgress(bytesWritten: Int64(payload.count), totalBytesExpected: Int64(payload.count)))
            return HTTPDownloadResult(fileURL: destination, statusCode: 200, bytesWritten: Int64(payload.count))
        }
    ) {
        self.fetchHandler = fetchHandler
        self.downloadHandler = downloadHandler
    }

    var fetchCalls: [FetchCall] {
        fetchCallsLock.withLock { $0 }
    }

    var downloadCount: Int {
        downloadCountLock.withLock { $0 }
    }

    func fetch(
        url: URL,
        method: String,
        headers: [String: String],
        etag: String?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        let call = FetchCall(url: url, method: method, timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        fetchCallsLock.withLock { $0.append(call) }
        return try fetchHandler(call)
    }

    func probe(
        url: URL,
        method: String,
        headers: [String: String],
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?
    ) async throws(RackError) -> HTTPResponse {
        let call = FetchCall(url: url, method: method, timeoutTier: timeoutTier, proxyConfig: proxyConfig)
        fetchCallsLock.withLock { $0.append(call) }
        return try fetchHandler(call)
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

    func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        redirectValidator: (@Sendable (URL) throws(RackError) -> Void)?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        downloadCountLock.withLock { $0 += 1 }
        return try downloadHandler(url, destinationURL, redirectValidator, onProgress)
    }
}

private final class ProbeMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let registry = OSAllocatedUnfairLock(initialState: [String: Handler]())

    static func register(pathPrefix: String, handler: @escaping Handler) {
        registry.withLock { $0[pathPrefix] = handler }
    }

    static func unregister(pathPrefix: String) {
        _ = registry.withLock { $0.removeValue(forKey: pathPrefix) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.registry.withLock { map -> Handler? in
            map.first { url.path.hasPrefix($0.key) }?.value
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (response, data) = try handler(request)
            if (300..<400).contains(response.statusCode),
                let location = response.value(forHTTPHeaderField: "Location"),
                let redirectURL = URL(string: location, relativeTo: url)?.absoluteURL
            {
                var redirectRequest = request
                redirectRequest.url = redirectURL
                client?.urlProtocol(self, wasRedirectedTo: redirectRequest, redirectResponse: response)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private let validPkgutilOutput = """
    Package "Homebrew-7.0.21.pkg":
       Status: signed by a developer certificate issued by Apple for distribution
       Notarization: trusted by the Apple notary service
       Signed with a trusted timestamp on: 2026-12-10 12:00:00 +0000
       Certificate Chain:
        1. Developer ID Installer: Patrick Linnane (927JGANW46)
           Expires: 2028-02-01 22:12:15 +0000
        2. Developer ID Certification Authority
        3. Apple Root CA
    """

private let validSpctlStderr = """
    Homebrew-7.0.21.pkg: accepted
    source=Notarized Developer ID
    origin=Developer ID Installer: Patrick Linnane (927JGANW46)
    """

private func sha256Hex(of text: String) -> String {
    let digest = SHA256.hash(data: Data(text.utf8))
    let chars = Array("0123456789abcdef")
    var output: [Character] = []
    for byte in digest {
        output.append(chars[Int(byte >> 4)])
        output.append(chars[Int(byte & 0x0F)])
    }
    return String(output)
}

@Suite("EnvironmentProbeService")
struct EnvironmentProbeTests {
    // MARK: - Stateless Probes

    @Test("probeNetwork distinguishes healthy 200, HTTP 503 online-unhealthy (#1), and offline transport errors")
    func networkProbePublishesEventsAndDistinguishesHTTP503() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-net")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let eventBus = RackEventBus()
        let stream = await eventBus.subscribe()
        let fixedNow = Date(timeIntervalSince1970: 1_765_550_000)

        let onlineFetcher = StubHTTPFetcher(fetchHandler: { call in
            #expect(call.method == "HEAD")
            #expect(call.timeoutTier == .probe)
            return HTTPResponse(statusCode: 200)
        })
        let runner = StubCommandRunner { _ in CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }

        let onlineService = EnvironmentProbeService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: onlineFetcher,
            eventBus: eventBus,
            nowProvider: { fixedNow }
        )

        let onlineResult = await onlineService.probeNetwork(
            proxyConfig: ProxyConfig(mode: .manual, httpsProxy: "http://127.0.0.1:7890")
        )
        #expect(onlineResult.isOnline)
        #expect(onlineResult.isServiceHealthy)
        #expect(onlineResult.statusCode == 200)
        #expect(onlineResult.errorDetail == nil)
        let firstCall = try #require(onlineFetcher.fetchCalls.first)
        #expect(firstCall.proxyConfig?.httpsProxy == "http://127.0.0.1:7890")

        // #1: Real EphemeralHTTPFetcher.probe returns HTTP 503 without throwing, yielding isOnline=true & isServiceHealthy=false.
        let pathPrefix = "/probe-503-\(UUID().uuidString.lowercased())"
        let probeURL = try #require(URL(string: "https://formulae.brew.sh\(pathPrefix)"))
        ProbeMockURLProtocol.register(pathPrefix: pathPrefix) { req in
            let url = req.url ?? probeURL
            let response = try #require(
                HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)
            )
            return (response, Data())
        }
        defer { ProbeMockURLProtocol.unregister(pathPrefix: pathPrefix) }

        let realFetcher = EphemeralHTTPFetcher(configurationMutator: { config in
            config.protocolClasses = [ProbeMockURLProtocol.self]
        })
        let degradedHTTPService = EnvironmentProbeService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: realFetcher,
            eventBus: eventBus,
            networkProbeURL: probeURL,
            nowProvider: { fixedNow }
        )
        let http503Result = await degradedHTTPService.probeNetwork()
        #expect(http503Result.isOnline)
        #expect(http503Result.statusCode == 503)
        #expect(!http503Result.isServiceHealthy)
        #expect(http503Result.errorDetail?.contains("503") == true)

        let offlineFetcher = StubHTTPFetcher(fetchHandler: { _ throws(RackError) in
            throw .networkError(detail: "Proxy auth failed for http://alice:s3cr3t@127.0.0.1:7890")
        })
        let offlineService = EnvironmentProbeService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: offlineFetcher,
            eventBus: eventBus,
            nowProvider: { fixedNow }
        )
        let offlineResult = await offlineService.probeNetwork()
        #expect(!offlineResult.isOnline)
        #expect(!offlineResult.isServiceHealthy)
        #expect(offlineResult.statusCode == nil)
        let detail = try #require(offlineResult.errorDetail)
        #expect(!detail.contains("s3cr3t"))
        #expect(detail.contains("***:***"))

        // #27: Finish bus before consuming stream so iteration terminates cleanly.
        await eventBus.finishAll()
        var events: [RackDomainEvent] = []
        for await event in stream {
            events.append(event)
        }
        #expect(
            events == [
                .networkStatusChanged(isOnline: true, timestamp: fixedNow),
                .networkStatusChanged(isOnline: true, timestamp: fixedNow),
                .networkStatusChanged(isOnline: false, timestamp: fixedNow),
            ]
        )
    }

    @Test("probeAll verifies ready, read-only, missing, and timeout/probeFailed states (#2)")
    func probeAllCoversReadyReadOnlyMissingAndProbeFailedStates() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-all")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        try FileManager.default.createDirectory(at: paths.homebrewPrefixURL, withIntermediateDirectories: true)

        let happyRunner = StubCommandRunner { spec throws(RackError) in
            switch spec.executablePath {
            case "/usr/bin/xcode-select":
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("/Library/Developer/CommandLineTools\n".utf8),
                    stderr: Data(),
                    durationMS: 2
                )
            case "/usr/bin/clang":
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("Apple clang version 21.0.0\nTarget: arm64-apple-darwin\n".utf8),
                    stderr: Data(),
                    durationMS: 3
                )
            case "/usr/bin/git":
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("git version 2.54.0 (Apple Git-157)\n".utf8),
                    stderr: Data(),
                    durationMS: 2
                )
            case paths.homebrewExecutableURL.path:
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("Homebrew 7.0.21\n".utf8),
                    stderr: Data(),
                    durationMS: 5
                )
            case paths.vfoxExecutableURL.path:
                return CommandOutput(
                    exitCode: 0,
                    stdout: Data("vfox version 1.1.1\n".utf8),
                    stderr: Data(),
                    durationMS: 4
                )
            default:
                throw .commandFailed(command: spec.executablePath, exitCode: 127, stderrSummary: "unexpected")
            }
        }

        // Uses real default directory writability check on isolated writable prefix.
        let readyService = EnvironmentProbeService(
            paths: paths,
            commandRunner: happyRunner,
            httpFetcher: StubHTTPFetcher()
        )
        let report = await readyService.probeAll()
        #expect(report.isReadyForCoreWorkflows)
        #expect(report.network.isOnline)
        #expect(report.xcodeCLT.isInstalled)
        #expect(report.xcodeCLT.developerDirectory == "/Library/Developer/CommandLineTools")
        #expect(report.xcodeCLT.clangVersion == "Apple clang version 21.0.0")
        #expect(report.xcodeCLT.gitVersion == "git version 2.54.0 (Apple Git-157)")
        #expect(report.homebrew.isReady)
        #expect(report.homebrew.isInstalled)
        #expect(report.homebrew.status == .ready)
        #expect(report.homebrew.version == "7.0.21")
        #expect(report.homebrew.isPrefixWritable)
        #expect(report.vfox.isInstalled)
        #expect(report.vfox.version == "1.1.1")

        // Non-writable prefix reports `.prefixNotWritable` cleanly with `.brewPrefixNotWritable`.
        let nonWritableService = EnvironmentProbeService(
            paths: paths,
            commandRunner: happyRunner,
            httpFetcher: StubHTTPFetcher(),
            writabilityChecker: { _ in false }
        )
        let nonWritableBrew = await nonWritableService.probeHomebrew()
        #expect(nonWritableBrew.isInstalled)
        #expect(!nonWritableBrew.isReady)
        #expect(nonWritableBrew.status == .prefixNotWritable)
        #expect(nonWritableBrew.version == "7.0.21")
        #expect(nonWritableBrew.error == .brewPrefixNotWritable(path: paths.homebrewPrefixURL.path))

        // Real filesystem check when prefix directory does not exist returns not writable.
        let missingPrefixPaths = AppPaths.isolated(root: tempDir.appendingPathComponent("missing-prefix"))
        let missingPrefixRunner = StubCommandRunner { spec throws(RackError) in
            if spec.executablePath == missingPrefixPaths.homebrewExecutableURL.path {
                return CommandOutput(exitCode: 0, stdout: Data("Homebrew 7.0.21\n".utf8), stderr: Data(), durationMS: 1)
            }
            if spec.executablePath == missingPrefixPaths.vfoxExecutableURL.path {
                return CommandOutput(exitCode: 0, stdout: Data("vfox 1.1.1\n".utf8), stderr: Data(), durationMS: 1)
            }
            throw .commandFailed(command: spec.executablePath, exitCode: 1, stderrSummary: "missing")
        }
        let missingPrefixService = EnvironmentProbeService(
            paths: missingPrefixPaths,
            commandRunner: missingPrefixRunner,
            httpFetcher: StubHTTPFetcher()
        )
        let missingPrefixBrew = await missingPrefixService.probeHomebrew()
        #expect(missingPrefixBrew.status == .prefixNotWritable)
        let shortVfox = await missingPrefixService.probeVfox()
        #expect(shortVfox.isInstalled)
        #expect(shortVfox.version == "1.1.1")

        // Confirmed missing binaries (exit 127 / ENOENT) report `.cltNotInstalled`, `.brewNotInstalled`, `.vfoxNotInstalled`.
        let failingRunner = StubCommandRunner { spec throws(RackError) in
            throw .commandFailed(
                command: spec.executablePath, exitCode: 127, stderrSummary: "No such file or directory")
        }
        let missingService = EnvironmentProbeService(
            paths: paths,
            commandRunner: failingRunner,
            httpFetcher: StubHTTPFetcher()
        )
        let missingReport = await missingService.probeAll()
        #expect(!missingReport.isReadyForCoreWorkflows)
        #expect(!missingReport.xcodeCLT.isInstalled)
        #expect(missingReport.xcodeCLT.error == .cltNotInstalled)
        #expect(missingReport.homebrew.status == .notInstalled)
        #expect(!missingReport.homebrew.isInstalled)
        #expect(missingReport.homebrew.error == .brewNotInstalled)
        #expect(!missingReport.vfox.isInstalled)
        #expect(missingReport.vfox.error == .vfoxNotInstalled)

        // #2: Timeouts (`exitCode == 124`) preserve the timeout RackError instead of misreporting missing tools!
        let timeoutRunner = StubCommandRunner { spec throws(RackError) in
            throw .commandFailed(
                command: spec.executablePath,
                exitCode: StructuredPipeRunner.timeoutExitCode,
                stderrSummary: "Command timed out after 10s."
            )
        }
        let timeoutService = EnvironmentProbeService(
            paths: paths,
            commandRunner: timeoutRunner,
            httpFetcher: StubHTTPFetcher()
        )
        let timeoutReport = await timeoutService.probeAll()
        #expect(!timeoutReport.xcodeCLT.isInstalled)
        #expect(timeoutReport.xcodeCLT.error?.code == "command_failed")
        #expect(timeoutReport.homebrew.status == .probeFailed)
        #expect(!timeoutReport.homebrew.isInstalled)
        #expect(!timeoutReport.homebrew.isReady)
        #expect(timeoutReport.homebrew.error?.code == "command_failed")
        #expect(!timeoutReport.vfox.isInstalled)
        #expect(timeoutReport.vfox.error?.code == "command_failed")

        // #2: Unexpected unparseable `--version` output on existing binary reports `.probeFailed` / `.commandFailed`.
        let garbledRunner = StubCommandRunner { _ in
            CommandOutput(exitCode: 0, stdout: Data("corrupted output\n".utf8), stderr: Data(), durationMS: 1)
        }
        let garbledService = EnvironmentProbeService(
            paths: paths,
            commandRunner: garbledRunner,
            httpFetcher: StubHTTPFetcher()
        )
        let garbledBrew = await garbledService.probeHomebrew()
        #expect(garbledBrew.status == .probeFailed)
        #expect(garbledBrew.error?.code == "command_failed")
        let garbledVfox = await garbledService.probeVfox()
        #expect(!garbledVfox.isInstalled)
        #expect(garbledVfox.error?.code == "command_failed")

        // Malformed version outputs are rejected cleanly.
        #expect(EnvironmentProbeService.parseHomebrewVersion("not brew") == nil)
        #expect(EnvironmentProbeService.parseHomebrewVersion("   ") == nil)
        #expect(EnvironmentProbeService.parseVfoxVersion("vfox") == nil)
        #expect(EnvironmentProbeService.parseVfoxVersion("other 1.0") == nil)
    }

    // MARK: - Homebrew .pkg Allowlist, Redirect Validation, Per-Call Dir & Signature Verification

    @Test("Homebrew installer URL allowlist enforces strict HTTPS:443 and official GitHub release hosts (#4)")
    func pkgURLAllowlistRejectsUntrustedSourcesImmediately() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-allowlist")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let fetcher = StubHTTPFetcher()
        let runner = StubCommandRunner { _ in CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: fetcher)

        // All official GitHub release delivery hosts pass validation over HTTPS:443.
        for allowed in [
            "https://github.com/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg",
            "https://objects.githubusercontent.com/github-production-release-asset/Homebrew-7.0.21.pkg",
            "https://release-assets.githubusercontent.com/github-production-release-asset/Homebrew-7.0.21.pkg",
            "https://github-releases.githubusercontent.com/12345/Homebrew-7.0.21.pkg",
        ] {
            try EnvironmentProbeService.validateHomebrewInstallerURL(try #require(URL(string: allowed)))
        }

        let rejectedURLs: [String] = [
            "http://github.com/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg",
            "https://evil.example.com/Homebrew-7.0.21.pkg",
            "https://github.com/OtherOrg/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg",
            "https://github.com/Homebrew/brew/releases/download/7.0.21/archive.tar.gz",
            "https://github.com/Homebrew/brew/releases/../evil/Homebrew-7.0.21.pkg",
            "https://github.com/Homebrew/brew/%2e%2e/evil/Homebrew-7.0.21.pkg",
            "https://user:pass@github.com/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg",
            "https://github.com:8443/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg",
            "https://objects.githubusercontent.com/",
        ]

        for rawURL in rejectedURLs {
            let url = try #require(URL(string: rawURL))
            await #expect(throws: RackError.self) {
                _ = try await service.downloadAndVerifyHomebrewInstaller(from: url)
            }
            do {
                try EnvironmentProbeService.validateHomebrewInstallerURL(url)
                Issue.record("Expected URL to be rejected: \(rawURL)")
            } catch let error {
                #expect(error.code == "pkg_signature_invalid")
            }
        }

        // Download must NEVER have been invoked for rejected URLs.
        #expect(fetcher.downloadCount == 0)
    }

    @Test("EphemeralHTTPFetcher validates redirects before following them (#4) and isolates per-call dirs (#3)")
    func downloadRedirectValidationAndPerCallDirectoryIsolation() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-redirect")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let payloadText = "redirected-homebrew-pkg"
        let expectedDigest = sha256Hex(of: payloadText)

        let token = UUID().uuidString.lowercased()
        let goodStartPath = "/Homebrew/brew/releases/download/good-\(token)/Homebrew-7.0.21.pkg"
        let goodCDNPath = "/asset-good-\(token)/Homebrew-7.0.21.pkg"
        let badStartPath = "/Homebrew/brew/releases/download/bad-\(token)/Homebrew-7.0.21.pkg"
        let evilTargetPath = "/evil-target-\(token)/Homebrew-7.0.21.pkg"
        let evilHitCount = OSAllocatedUnfairLock(initialState: 0)

        ProbeMockURLProtocol.register(pathPrefix: goodStartPath) { req in
            let reqURL = try #require(req.url)
            let response = try #require(
                HTTPURLResponse(
                    url: reqURL,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://release-assets.githubusercontent.com\(goodCDNPath)"]
                )
            )
            return (response, Data())
        }
        ProbeMockURLProtocol.register(pathPrefix: goodCDNPath) { req in
            let reqURL = try #require(req.url)
            let response = try #require(
                HTTPURLResponse(
                    url: reqURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )
            )
            return (response, Data(payloadText.utf8))
        }
        ProbeMockURLProtocol.register(pathPrefix: badStartPath) { req in
            let reqURL = try #require(req.url)
            let response = try #require(
                HTTPURLResponse(
                    url: reqURL,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://evil.example.com\(evilTargetPath)"]
                )
            )
            return (response, Data())
        }
        ProbeMockURLProtocol.register(pathPrefix: evilTargetPath) { req in
            evilHitCount.withLock { $0 += 1 }
            let reqURL = try #require(req.url)
            let response = try #require(
                HTTPURLResponse(url: reqURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            )
            return (response, Data("evil".utf8))
        }
        defer {
            ProbeMockURLProtocol.unregister(pathPrefix: goodStartPath)
            ProbeMockURLProtocol.unregister(pathPrefix: goodCDNPath)
            ProbeMockURLProtocol.unregister(pathPrefix: badStartPath)
            ProbeMockURLProtocol.unregister(pathPrefix: evilTargetPath)
        }

        let realFetcher = EphemeralHTTPFetcher(
            configurationMutator: { config in
                config.protocolClasses = [ProbeMockURLProtocol.self]
            },
            diskSpaceChecker: { _ in 1024 * 1024 * 1024 }
        )
        let runner = StubCommandRunner { spec throws(RackError) in
            if spec.executablePath == "/usr/sbin/pkgutil" {
                return CommandOutput(exitCode: 0, stdout: Data(validPkgutilOutput.utf8), stderr: Data(), durationMS: 2)
            }
            return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(validSpctlStderr.utf8), durationMS: 2)
        }
        let service = EnvironmentProbeService(
            paths: paths,
            commandRunner: runner,
            httpFetcher: realFetcher,
            minimumInstallerDiskSpaceBytes: 1024
        )

        // 1. Valid redirect to `release-assets.githubusercontent.com` succeeds inside private per-call 0o700 dir.
        let goodURL = try #require(URL(string: "https://github.com\(goodStartPath)"))
        let firstPkg = try await service.downloadAndVerifyHomebrewInstaller(
            from: goodURL, expectedSHA256: expectedDigest)
        let secondPkg = try await service.downloadAndVerifyHomebrewInstaller(
            from: goodURL, expectedSHA256: expectedDigest)

        // #3: Per-call directories are distinct and 0o700, so concurrent/repeated downloads never collide.
        let firstSessionDir = firstPkg.fileURL.deletingLastPathComponent()
        let secondSessionDir = secondPkg.fileURL.deletingLastPathComponent()
        #expect(firstSessionDir != secondSessionDir)
        #expect(UnsafeDarwinBridge.inspectPath(firstSessionDir.path).permissions == 0o700)
        #expect(UnsafeDarwinBridge.inspectPath(secondSessionDir.path).permissions == 0o700)
        #expect(FileManager.default.fileExists(atPath: firstPkg.fileURL.path))
        #expect(FileManager.default.fileExists(atPath: secondPkg.fileURL.path))

        // 2. Malicious redirect to `evil.example.com` is rejected BEFORE fetching evil target, and session dir is cleaned up!
        let badURL = try #require(URL(string: "https://github.com\(badStartPath)"))
        do {
            _ = try await service.downloadAndVerifyHomebrewInstaller(from: badURL)
            Issue.record("Expected untrusted redirect to fail")
        } catch let error {
            #expect(error.code == "pkg_signature_invalid")
        }
        #expect(evilHitCount.withLock { $0 } == 0)
        // Only the 2 verified session directories remain under downloadsDirURL; failed session dir was removed.
        let remainingDirs = try FileManager.default.contentsOfDirectory(atPath: paths.downloadsDirURL.path)
        #expect(remainingDirs.count == 2)
    }

    @Test("downloadAndVerifyHomebrewInstaller verifies SHA-256, pkgutil Team ID, and spctl notarization with progress")
    func downloadAndVerifySuccess() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-pkg-ok")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let payloadText = "signed-homebrew-7.0.21-pkg-binary"
        let expectedDigest = sha256Hex(of: payloadText)

        let fetcher = StubHTTPFetcher(downloadHandler: { _, destination, _, onProgress throws(RackError) in
            let data = Data(payloadText.utf8)
            do {
                try data.write(to: destination)
            } catch {
                throw .ioError(path: destination.path, detail: error.localizedDescription)
            }
            onProgress?(HTTPDownloadProgress(bytesWritten: 10, totalBytesExpected: Int64(data.count)))
            onProgress?(HTTPDownloadProgress(bytesWritten: Int64(data.count), totalBytesExpected: Int64(data.count)))
            return HTTPDownloadResult(fileURL: destination, statusCode: 200, bytesWritten: Int64(data.count))
        })

        let runner = StubCommandRunner { spec throws(RackError) in
            switch spec.executablePath {
            case "/usr/sbin/pkgutil":
                #expect(spec.arguments.first == "--check-signature")
                return CommandOutput(exitCode: 0, stdout: Data(validPkgutilOutput.utf8), stderr: Data(), durationMS: 8)
            case "/usr/sbin/spctl":
                #expect(spec.arguments.prefix(4) == ["-a", "-vv", "--type", "install"])
                return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(validSpctlStderr.utf8), durationMS: 9)
            default:
                throw .commandFailed(command: spec.executablePath, exitCode: 1, stderrSummary: "unexpected")
            }
        }

        let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: fetcher)
        let progressSamples = OSAllocatedUnfairLock(initialState: [HTTPDownloadProgress]())
        let url = try #require(
            URL(string: "https://github.com/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg")
        )

        let verified = try await service.downloadAndVerifyHomebrewInstaller(
            from: url,
            expectedSHA256: expectedDigest.uppercased(),
            onProgress: { progress in
                progressSamples.withLock { $0.append(progress) }
            }
        )

        #expect(verified.teamID == "927JGANW46")
        #expect(verified.sha256 == expectedDigest)
        #expect(verified.fileURL.lastPathComponent == "Homebrew-7.0.21.pkg")
        #expect(FileManager.default.fileExists(atPath: verified.fileURL.path))
        #expect(progressSamples.withLock { $0.count } == 2)
    }

    @Test("downloadAndVerifyHomebrewInstaller deletes per-call dir on failure and surfaces cleanup errors (#5, #6)")
    func downloadAndVerifyDeletesPkgOnEveryFailureModeAndSurfacesCleanupErrors() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-pkg-fail")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let url = try #require(
            URL(string: "https://objects.githubusercontent.com/github-production-release-asset/asset-123")
        )

        enum FailureScenario: String, CaseIterable {
            case sha256Mismatch
            case sha256Malformed
            case pkgutilExitFailure
            case pkgutilWrongTeamID
            case pkgutilMissingTeamID
            case pkgutilUnsigned
            case pkgutilMissingRootCA
            case spctlExitFailure
            case spctlRejected
            case spctlNotNotarized
            case spctlOriginWrongTeamID
        }

        for scenario in FailureScenario.allCases {
            let capturedURL = OSAllocatedUnfairLock<URL?>(initialState: nil)
            let fetcher = StubHTTPFetcher(downloadHandler: { _, destination, _, _ throws(RackError) in
                let data = Data("tampered-\(scenario.rawValue)".utf8)
                // #30: Propagate fixture write error instead of swallowing with try?.
                do {
                    try data.write(to: destination)
                } catch {
                    throw .ioError(path: destination.path, detail: error.localizedDescription)
                }
                capturedURL.withLock { $0 = destination }
                return HTTPDownloadResult(fileURL: destination, statusCode: 200, bytesWritten: Int64(data.count))
            })

            let runner = StubCommandRunner { spec throws(RackError) in
                if spec.executablePath == "/usr/sbin/pkgutil" {
                    switch scenario {
                    case .pkgutilExitFailure:
                        throw .commandFailed(command: "pkgutil", exitCode: 1, stderrSummary: "bad pkg")
                    case .pkgutilWrongTeamID:
                        let wrongTeam = validPkgutilOutput.replacingOccurrences(of: "927JGANW46", with: "EVIL123456")
                        return CommandOutput(exitCode: 0, stdout: Data(wrongTeam.utf8), stderr: Data(), durationMS: 1)
                    case .pkgutilMissingTeamID:
                        let missingTeam = """
                            Status: signed by a developer certificate issued by Apple for distribution
                            Certificate Chain:
                             1. Developer ID Application: Unrelated Cert
                             2. Developer ID Certification Authority
                             3. Apple Root CA
                            """
                        return CommandOutput(exitCode: 0, stdout: Data(missingTeam.utf8), stderr: Data(), durationMS: 1)
                    case .pkgutilUnsigned:
                        return CommandOutput(
                            exitCode: 0,
                            stdout: Data("Status: package is not signed\n".utf8),
                            stderr: Data(),
                            durationMS: 1
                        )
                    case .pkgutilMissingRootCA:
                        let missingCA = """
                            Status: signed by a developer certificate issued by Apple for distribution
                            1. Developer ID Installer: Patrick Linnane (927JGANW46)
                            """
                        return CommandOutput(exitCode: 0, stdout: Data(missingCA.utf8), stderr: Data(), durationMS: 1)
                    default:
                        return CommandOutput(
                            exitCode: 0,
                            stdout: Data(validPkgutilOutput.utf8),
                            stderr: Data(),
                            durationMS: 1
                        )
                    }
                } else {
                    switch scenario {
                    case .spctlExitFailure:
                        throw .commandFailed(command: "spctl", exitCode: 3, stderrSummary: "rejected")
                    case .spctlRejected:
                        return CommandOutput(
                            exitCode: 0,
                            stdout: Data(),
                            stderr: Data("pkg: rejected\nsource=Notarized Developer ID\n".utf8),
                            durationMS: 1
                        )
                    case .spctlNotNotarized:
                        return CommandOutput(
                            exitCode: 0,
                            stdout: Data(),
                            stderr: Data("pkg: accepted\nsource=Developer ID\n".utf8),
                            durationMS: 1
                        )
                    case .spctlOriginWrongTeamID:
                        let badOrigin = """
                            pkg: accepted
                            source=Notarized Developer ID
                            origin=Developer ID Installer: Attacker (ZZZZZ99999)
                            """
                        return CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(badOrigin.utf8), durationMS: 1)
                    default:
                        return CommandOutput(
                            exitCode: 0,
                            stdout: Data(),
                            stderr: Data(validSpctlStderr.utf8),
                            durationMS: 1
                        )
                    }
                }
            }

            let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: fetcher)
            let expectedHash: String? =
                switch scenario {
                case .sha256Mismatch:
                    String(repeating: "0", count: 64)
                case .sha256Malformed:
                    "not-a-sha256"
                default:
                    nil
                }

            do {
                _ = try await service.downloadAndVerifyHomebrewInstaller(from: url, expectedSHA256: expectedHash)
                Issue.record("Expected verification failure for scenario \(scenario.rawValue)")
            } catch let error {
                #expect(error.code == "pkg_signature_invalid", "Wrong error for \(scenario.rawValue): \(error)")
            }

            let downloadedFile = try #require(capturedURL.withLock { $0 })
            let sessionDir = downloadedFile.deletingLastPathComponent()
            #expect(
                !FileManager.default.fileExists(atPath: sessionDir.path),
                "Unverified per-call .pkg dir MUST be deleted immediately for scenario \(scenario.rawValue)"
            )
        }

        // #6: Cleanup failure surfaces BOTH the original failure and the cleanup failure error!
        let cleanupFailService = EnvironmentProbeService(
            paths: paths,
            commandRunner: StubCommandRunner { _ throws(RackError) in
                throw .commandFailed(command: "pkgutil", exitCode: 1, stderrSummary: "bad sig")
            },
            httpFetcher: StubHTTPFetcher(),
            itemRemover: { _ in
                throw NSError(
                    domain: NSCocoaErrorDomain, code: 513, userInfo: [NSLocalizedDescriptionKey: "EPERM remove"])
            }
        )
        do {
            _ = try await cleanupFailService.downloadAndVerifyHomebrewInstaller(from: url)
            Issue.record("Expected combined verification + cleanup error")
        } catch let error {
            #expect(error.code == "pkg_signature_invalid")
            let desc = error.errorDescription ?? ""
            #expect(desc.contains("pkgutil"))
            #expect(desc.contains("EPERM remove"))
        }

        // #5 + #6: Download failure followed by cleanup failure surfaces both in `.ioError`.
        let downloadAndCleanupFailService = EnvironmentProbeService(
            paths: paths,
            commandRunner: StubCommandRunner { _ in
                CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
            },
            httpFetcher: StubHTTPFetcher(downloadHandler: { _, _, _, _ throws(RackError) in
                throw .networkError(detail: "connection reset")
            }),
            itemRemover: { _ in
                throw NSError(domain: NSCocoaErrorDomain, code: 513, userInfo: [NSLocalizedDescriptionKey: "busy dir"])
            }
        )
        do {
            _ = try await downloadAndCleanupFailService.downloadAndVerifyHomebrewInstaller(from: url)
            Issue.record("Expected combined download + cleanup error")
        } catch let error {
            #expect(error.code == "io_error")
            let desc = error.errorDescription ?? ""
            #expect(desc.contains("connection reset"))
            #expect(desc.contains("busy dir"))
        }
    }

    // MARK: - Managed Data Cleanup Orchestrator

    @Test(
        "cleanManagedData preserves backups by (deviceID, inode) (#11), propagates Bool (#7), and keeps user native files"
    )
    func cleanManagedDataPreservesNativeUserFiles() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-cleanup")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)

        // Seed CmdRack-managed paths.
        try FileManager.default.createDirectory(at: paths.plansDirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.backupsDirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.downloadsDirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.logsDirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.managedShellDirURL, withIntermediateDirectories: true)

        try "{}".write(to: paths.plansDirURL.appendingPathComponent("plan.json"), atomically: true, encoding: .utf8)
        try "backup".write(
            to: paths.backupsDirURL.appendingPathComponent("brew.env"), atomically: true, encoding: .utf8)
        try "pkg".write(
            to: paths.downloadsDirURL.appendingPathComponent("Homebrew-7.0.21.pkg"),
            atomically: true,
            encoding: .utf8
        )
        try "{}\n".write(to: paths.mcpLogFileURL, atomically: true, encoding: .utf8)
        try "# managed shell\n".write(to: paths.managedShellFileURL, atomically: true, encoding: .utf8)

        // Seed native user files that MUST remain untouched.
        let nativeZshrcContent = "# User custom zshrc\nexport EDITOR=vim\n"
        try nativeZshrcContent.write(to: paths.targetZshrcURL, atomically: true, encoding: .utf8)

        let nativeBrewEnvContent = "HOMEBREW_NO_ENV_HINTS=1\n"
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewEnvURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try nativeBrewEnvContent.write(to: paths.authoritativeBrewEnvURL, atomically: true, encoding: .utf8)

        let nativeVfoxContent = "path:\n  mode: baseline\n"
        try FileManager.default.createDirectory(at: paths.vfoxConfigRootDirURL, withIntermediateDirectories: true)
        try nativeVfoxContent.write(to: paths.vfoxConfigFileURL, atomically: true, encoding: .utf8)

        let backupBefore = try UnsafeDarwinBridge.inspectPathStrict(paths.backupsDirURL.path)
        #expect(backupBefore.deviceID != nil && backupBefore.inode != nil)

        let runner = StubCommandRunner { _ in CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: StubHTTPFetcher())

        // #7 + #11: Test preservingBackups + callback returning `false` (no fenced block found in `.zshrc`).
        let preserveReport = try await service.cleanManagedData(
            databaseManager: dbManager,
            options: .preservingBackups,
            removeShellFencedBlock: { false }
        )
        #expect(preserveReport.databasesClosed)
        #expect(!preserveReport.shellFencedBlockRemoved)
        #expect(!dbManager.isStateReady)
        #expect(!dbManager.isCatalogReady)
        #expect(FileManager.default.fileExists(atPath: paths.backupsDirURL.path))
        let backupAfter = try UnsafeDarwinBridge.inspectPathStrict(paths.backupsDirURL.path)
        #expect(backupAfter.deviceID == backupBefore.deviceID && backupAfter.inode == backupBefore.inode)
        #expect(!FileManager.default.fileExists(atPath: paths.stateDBURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.plansDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.cachesDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.logsDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.managedShellDirURL.path))

        // Full cleanup with shell fenced-block callback returning `true`.
        let callbackInvoked = OSAllocatedUnfairLock(initialState: false)
        let fullReport = try await service.cleanManagedData(
            databaseManager: nil,
            options: .all,
            removeShellFencedBlock: {
                callbackInvoked.withLock { $0 = true }
                return true
            }
        )

        #expect(callbackInvoked.withLock { $0 })
        #expect(fullReport.shellFencedBlockRemoved)
        #expect(!fullReport.databasesClosed)
        #expect(!FileManager.default.fileExists(atPath: paths.appSupportDirURL.path))
        #expect(fullReport.removedPaths == [paths.appSupportDirURL.path])
        #expect(fullReport.skippedMissingPaths.count == 3)

        // Native user files are 100% preserved byte-for-byte!
        #expect(try String(contentsOf: paths.targetZshrcURL, encoding: .utf8) == nativeZshrcContent)
        #expect(try String(contentsOf: paths.authoritativeBrewEnvURL, encoding: .utf8) == nativeBrewEnvContent)
        #expect(try String(contentsOf: paths.vfoxConfigFileURL, encoding: .utf8) == nativeVfoxContent)
    }

    @Test(
        "cleanManagedData preflights ancestor symlinks (#8, #9), propagates EACCES (#10), and reports partial failures")
    func cleanManagedDataPreflightAncestorsStrictLstatAndPartialProgress() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-cleanup-hardening")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }

        // Close cachesDirURL and replace it with a symlink while appSupportDirURL & DBs are live!
        try FileManager.default.removeItem(at: paths.cachesDirURL)
        let sensitiveTarget = tempDir.appendingPathComponent("sensitive-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sensitiveTarget, withIntermediateDirectories: true)
        let sentinelFile = sensitiveTarget.appendingPathComponent("keep.txt")
        try "important".write(to: sentinelFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: paths.cachesDirURL, withDestinationURL: sensitiveTarget)

        let callbackRan = OSAllocatedUnfairLock(initialState: false)
        let runner = StubCommandRunner { _ in CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: StubHTTPFetcher())

        // #8: Preflight rejects symlinked cachesDirURL BEFORE closing DBs, running shell callback, or removing appSupportDirURL!
        await #expect(
            throws: RackError.configSymlinkDetected(path: paths.cachesDirURL.path, target: sensitiveTarget.path)
        ) {
            _ = try await service.cleanManagedData(
                databaseManager: dbManager,
                removeShellFencedBlock: {
                    callbackRan.withLock { $0 = true }
                    return true
                }
            )
        }
        #expect(dbManager.isStateReady)
        #expect(!callbackRan.withLock { $0 })
        #expect(FileManager.default.fileExists(atPath: paths.appSupportDirURL.path))
        #expect(FileManager.default.fileExists(atPath: sentinelFile.path))

        // #9: Symlinked ANCESTOR directory (`~/Library/Caches` -> external dir) is caught BEFORE deletion or download!
        let ancestorRoot = tempDir.appendingPathComponent("ancestor-symlink-home", isDirectory: true)
        let ancestorPaths = AppPaths.isolated(root: ancestorRoot)
        let cachesParent = ancestorPaths.cachesDirURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: cachesParent.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let externalCaches = tempDir.appendingPathComponent("external-caches", isDirectory: true)
        let innerCmdRack = externalCaches.appendingPathComponent("CmdRack", isDirectory: true)
        try FileManager.default.createDirectory(at: innerCmdRack, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cachesParent, withDestinationURL: externalCaches)

        let ancestorService = EnvironmentProbeService(
            paths: ancestorPaths,
            commandRunner: runner,
            httpFetcher: StubHTTPFetcher()
        )
        await #expect(
            throws: RackError.configSymlinkDetected(path: cachesParent.path, target: externalCaches.path)
        ) {
            _ = try await ancestorService.cleanManagedData()
        }
        #expect(FileManager.default.fileExists(atPath: innerCmdRack.path))

        // Symlinked ancestor also blocks Homebrew `.pkg` download before touching the filesystem!
        let validURL = try #require(
            URL(string: "https://github.com/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg")
        )
        await #expect(
            throws: RackError.configSymlinkDetected(path: cachesParent.path, target: externalCaches.path)
        ) {
            _ = try await ancestorService.downloadAndVerifyHomebrewInstaller(from: validURL)
        }

        // #10: Inaccessible directory (`0o000` parent causing `EACCES` on `lstat`) throws `.ioError` instead of skipping!
        let eaccesRoot = tempDir.appendingPathComponent("eacces-home", isDirectory: true)
        let eaccesPaths = AppPaths.isolated(root: eaccesRoot)
        let lockedParent = eaccesPaths.logsDirURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: eaccesPaths.logsDirURL, withIntermediateDirectories: true)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o000, atPath: lockedParent.path)
        defer { _ = UnsafeDarwinBridge.setPermissions(0o755, atPath: lockedParent.path) }

        #expect(throws: RackError.self) {
            _ = try UnsafeDarwinBridge.inspectPathStrict(eaccesPaths.logsDirURL.path)
        }
        let eaccesService = EnvironmentProbeService(
            paths: eaccesPaths,
            commandRunner: runner,
            httpFetcher: StubHTTPFetcher()
        )
        do {
            _ = try await eaccesService.cleanManagedData()
            Issue.record("Expected EACCES during strict preflight to throw .ioError")
        } catch let error {
            #expect(error.code == "io_error")
        }

        // #8: Mid-way removal failure after DB close + shell removal + 1 deleted dir reports partial progress!
        let partialRoot = tempDir.appendingPathComponent("partial-fail-home", isDirectory: true)
        let partialPaths = AppPaths.isolated(root: partialRoot)
        let partialDB = try DatabaseManager(paths: partialPaths, readonly: false)
        try FileManager.default.createDirectory(at: partialPaths.logsDirURL, withIntermediateDirectories: true)
        let partialService = EnvironmentProbeService(
            paths: partialPaths,
            commandRunner: runner,
            httpFetcher: StubHTTPFetcher(),
            itemRemover: { url in
                if url == partialPaths.cachesDirURL {
                    throw NSError(
                        domain: NSCocoaErrorDomain, code: 513, userInfo: [NSLocalizedDescriptionKey: "locked cache"])
                }
                try FileManager.default.removeItem(at: url)
            }
        )
        do {
            _ = try await partialService.cleanManagedData(
                databaseManager: partialDB,
                removeShellFencedBlock: { true }
            )
            Issue.record("Expected mid-way removal error with partial progress")
        } catch let error {
            #expect(error.code == "io_error")
            let desc = error.errorDescription ?? ""
            #expect(desc.contains("databasesClosed=true"))
            #expect(desc.contains("shellFencedBlockRemoved=true"))
            #expect(desc.contains("removedCount=1"))
            #expect(desc.contains("locked cache"))
        }

        // Preserving backups on missing appSupportDir skips cleanly; computeSHA256Hex on missing file throws ioError.
        let cleanPaths = AppPaths.isolated(root: tempDir.appendingPathComponent("missing-appsupport"))
        let cleanService = EnvironmentProbeService(
            paths: cleanPaths, commandRunner: runner, httpFetcher: StubHTTPFetcher())
        let skippedReport = try await cleanService.cleanManagedData(options: .preservingBackups)
        #expect(skippedReport.skippedMissingPaths.contains(cleanPaths.appSupportDirURL.path))

        #expect(throws: RackError.self) {
            _ = try EnvironmentProbeService.computeSHA256Hex(
                of: tempDir.appendingPathComponent("does-not-exist.pkg")
            )
        }
    }
}
