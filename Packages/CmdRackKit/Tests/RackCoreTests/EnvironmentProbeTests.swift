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
        @Sendable (URL, URL, (@Sendable (HTTPDownloadProgress) -> Void)?) throws(RackError)
        -> HTTPDownloadResult

    private let fetchCallsLock = OSAllocatedUnfairLock(initialState: [FetchCall]())
    private let downloadCountLock = OSAllocatedUnfairLock(initialState: 0)
    private let fetchHandler: FetchHandler
    private let downloadHandler: DownloadHandler

    init(
        fetchHandler: @escaping FetchHandler = { _ in HTTPResponse(statusCode: 200) },
        downloadHandler: @escaping DownloadHandler = { _, destination, onProgress in
            let payload = Data("mock-homebrew-pkg-bytes".utf8)
            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? payload.write(to: destination)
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

    func download(
        url: URL,
        to destinationURL: URL,
        headers: [String: String],
        minimumRequiredBytes: Int64?,
        timeoutTier: HTTPTimeoutTier,
        proxyConfig: ProxyConfig?,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)?
    ) async throws(RackError) -> HTTPDownloadResult {
        downloadCountLock.withLock { $0 += 1 }
        return try downloadHandler(url, destinationURL, onProgress)
    }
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

    @Test("probeNetwork uses probe timeout tier and publishes networkStatusChanged for online and offline states")
    func networkProbePublishesEvents() async throws {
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
        #expect(onlineResult.statusCode == 200)
        #expect(onlineResult.errorDetail == nil)
        #expect(onlineFetcher.fetchCalls.count == 1)
        #expect(onlineFetcher.fetchCalls[0].proxyConfig?.httpsProxy == "http://127.0.0.1:7890")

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
        #expect(offlineResult.statusCode == nil)
        let detail = try #require(offlineResult.errorDetail)
        #expect(!detail.contains("s3cr3t"))
        #expect(detail.contains("***:***"))

        var iterator = stream.makeAsyncIterator()
        let firstEvent = await iterator.next()
        let secondEvent = await iterator.next()
        #expect(firstEvent == .networkStatusChanged(isOnline: true, timestamp: fixedNow))
        #expect(secondEvent == .networkStatusChanged(isOnline: false, timestamp: fixedNow))
    }

    @Test("probeAll verifies Xcode CLT, Homebrew writability, and vfox across ready and degraded states")
    func probeAllCoversReadyReadOnlyAndMissingStates() async throws {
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

        // Missing components report `.cltNotInstalled`, `.brewNotInstalled`, `.vfoxNotInstalled`.
        let failingRunner = StubCommandRunner { spec throws(RackError) in
            throw .commandFailed(command: spec.executablePath, exitCode: 127, stderrSummary: "not found")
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
        #expect(missingReport.homebrew.error == .brewNotInstalled)
        #expect(!missingReport.vfox.isInstalled)
        #expect(missingReport.vfox.error == .vfoxNotInstalled)

        // Malformed version outputs are also rejected cleanly.
        #expect(EnvironmentProbeService.parseHomebrewVersion("not brew") == nil)
        #expect(EnvironmentProbeService.parseHomebrewVersion("   ") == nil)
        #expect(EnvironmentProbeService.parseVfoxVersion("vfox") == nil)
        #expect(EnvironmentProbeService.parseVfoxVersion("other 1.0") == nil)
    }

    // MARK: - Homebrew .pkg Allowlist & Signature Verification

    @Test("Homebrew installer URL allowlist enforces strict HTTPS and official hosts before download")
    func pkgURLAllowlistRejectsUntrustedSourcesImmediately() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-allowlist")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let fetcher = StubHTTPFetcher()
        let runner = StubCommandRunner { _ in CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: fetcher)

        // Allowed URLs pass validation.
        try EnvironmentProbeService.validateHomebrewInstallerURL(
            try #require(URL(string: "https://github.com/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg"))
        )
        try EnvironmentProbeService.validateHomebrewInstallerURL(
            try #require(
                URL(string: "https://objects.githubusercontent.com/github-production-release-asset/Homebrew-7.0.21.pkg")
            )
        )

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

    @Test("downloadAndVerifyHomebrewInstaller verifies SHA-256, pkgutil Team ID, and spctl notarization with progress")
    func downloadAndVerifySuccess() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-pkg-ok")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let payloadText = "signed-homebrew-7.0.21-pkg-binary"
        let expectedDigest = sha256Hex(of: payloadText)

        let fetcher = StubHTTPFetcher(downloadHandler: { _, destination, onProgress in
            let data = Data(payloadText.utf8)
            try? data.write(to: destination)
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

    @Test("downloadAndVerifyHomebrewInstaller deletes .pkg IMMEDIATELY on any SHA-256, pkgutil, or spctl failure")
    func downloadAndVerifyDeletesPkgOnEveryFailureMode() async throws {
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
            let fetcher = StubHTTPFetcher(downloadHandler: { _, destination, _ in
                let data = Data("tampered-\(scenario.rawValue)".utf8)
                try? data.write(to: destination)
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
            #expect(
                !FileManager.default.fileExists(atPath: downloadedFile.path),
                "Unverified .pkg MUST be deleted immediately for scenario \(scenario.rawValue)"
            )
        }
    }

    // MARK: - Managed Data Cleanup Orchestrator

    @Test(
        "cleanManagedData closes DBs, runs shell callback, removes ONLY CmdRack paths, and preserves user native files")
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

        let runner = StubCommandRunner { _ in CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: StubHTTPFetcher())

        // First test preservingBackups option.
        let preserveReport = try await service.cleanManagedData(
            databaseManager: dbManager,
            options: .preservingBackups,
            removeShellFencedBlock: nil
        )
        #expect(preserveReport.databasesClosed)
        #expect(!preserveReport.shellFencedBlockRemoved)
        #expect(!dbManager.isStateReady)
        #expect(!dbManager.isCatalogReady)
        #expect(FileManager.default.fileExists(atPath: paths.backupsDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.stateDBURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.plansDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.cachesDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.logsDirURL.path))
        #expect(!FileManager.default.fileExists(atPath: paths.managedShellDirURL.path))

        // Now run full cleanup with shell fenced-block callback.
        let callbackInvoked = OSAllocatedUnfairLock(initialState: false)
        let fullReport = try await service.cleanManagedData(
            databaseManager: nil,
            options: .all,
            removeShellFencedBlock: {
                callbackInvoked.withLock { $0 = true }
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

    @Test("cleanManagedData rejects symlinked managed directories without traversing targets")
    func cleanManagedDataRejectsSymlinkedManagedDir() async throws {
        let tempDir = try makeProbeTempDir(prefix: "probe-cleanup-symlink")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let sensitiveTarget = tempDir.appendingPathComponent("sensitive-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sensitiveTarget, withIntermediateDirectories: true)
        let sentinelFile = sensitiveTarget.appendingPathComponent("keep.txt")
        try "important".write(to: sentinelFile, atomically: true, encoding: .utf8)

        try FileManager.default.createDirectory(
            at: paths.cachesDirURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: paths.cachesDirURL, withDestinationURL: sensitiveTarget)

        let runner = StubCommandRunner { _ in CommandOutput(exitCode: 0, stdout: Data(), stderr: Data(), durationMS: 1)
        }
        let service = EnvironmentProbeService(paths: paths, commandRunner: runner, httpFetcher: StubHTTPFetcher())

        await #expect(
            throws: RackError.configSymlinkDetected(path: paths.cachesDirURL.path, target: sensitiveTarget.path)
        ) {
            _ = try await service.cleanManagedData()
        }
        #expect(FileManager.default.fileExists(atPath: sentinelFile.path))

        // Preserving backups on missing appSupportDir skips cleanly; symlinked appSupportDir throws.
        let cleanPaths = AppPaths.isolated(root: tempDir.appendingPathComponent("missing-appsupport"))
        let cleanService = EnvironmentProbeService(
            paths: cleanPaths, commandRunner: runner, httpFetcher: StubHTTPFetcher())
        let skippedReport = try await cleanService.cleanManagedData(options: .preservingBackups)
        #expect(skippedReport.skippedMissingPaths.contains(cleanPaths.appSupportDirURL.path))

        try FileManager.default.createDirectory(
            at: cleanPaths.appSupportDirURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: cleanPaths.appSupportDirURL, withDestinationURL: sensitiveTarget)
        await #expect(
            throws: RackError.configSymlinkDetected(
                path: cleanPaths.appSupportDirURL.path,
                target: sensitiveTarget.path
            )
        ) {
            _ = try await cleanService.cleanManagedData(options: .preservingBackups)
        }

        // Symlinked downloads directory blocks Homebrew .pkg download before fetching.
        let dlPaths = AppPaths.isolated(root: tempDir.appendingPathComponent("symlink-downloads"))
        try FileManager.default.createDirectory(
            at: dlPaths.downloadsDirURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: dlPaths.downloadsDirURL, withDestinationURL: sensitiveTarget)
        let dlService = EnvironmentProbeService(paths: dlPaths, commandRunner: runner, httpFetcher: StubHTTPFetcher())
        let validURL = try #require(
            URL(string: "https://github.com/Homebrew/brew/releases/download/7.0.21/Homebrew-7.0.21.pkg")
        )
        await #expect(
            throws: RackError.configSymlinkDetected(
                path: dlPaths.downloadsDirURL.path,
                target: sensitiveTarget.path
            )
        ) {
            _ = try await dlService.downloadAndVerifyHomebrewInstaller(from: validURL)
        }

        // computeSHA256Hex on non-existent file throws ioError.
        #expect(throws: RackError.self) {
            _ = try EnvironmentProbeService.computeSHA256Hex(
                of: tempDir.appendingPathComponent("does-not-exist.pkg")
            )
        }
    }
}
