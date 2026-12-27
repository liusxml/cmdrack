public import Foundation

// MARK: - EnvironmentProbeService

/// Headless, stateless environment probe, Homebrew `.pkg` supply-chain verifier,
/// and managed-data cleanup orchestrator with zero `AppKit` or `SwiftUI` dependencies.
public struct EnvironmentProbeService: Sendable {
    /// Official Apple Developer ID Installer Team ID for signed & notarized Homebrew `.pkg` releases
    /// (`Developer ID Installer: Patrick Linnane (927JGANW46)`).
    public static let defaultHomebrewTeamIDs: Set<String> = ["927JGANW46"]
    public static let defaultNetworkProbeURL = URL(string: "https://formulae.brew.sh/api/")!
    public static let defaultMinimumInstallerDiskSpaceBytes: Int64 = 150 * 1024 * 1024
    public static let probeCommandTimeout: Duration = .seconds(10)
    public static let signatureCommandTimeout: Duration = .seconds(30)

    internal static let allowedGitHubHost = "github.com"
    internal static let allowedReleaseDeliveryHosts: Set<String> = [
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]
    internal static let hexLookup: [Character] = Array("0123456789abcdef")

    public let paths: AppPaths
    public let allowedHomebrewTeamIDs: Set<String>
    public let networkProbeURL: URL
    public let minimumInstallerDiskSpaceBytes: Int64

    internal let commandRunner: any CommandRunning
    internal let httpFetcher: any HTTPFetching
    internal let eventBus: RackEventBus?
    internal let catalogStore: CatalogStore?
    internal let writabilityChecker: @Sendable (URL) -> Bool
    internal let itemRemover: @Sendable (URL) throws -> Void
    internal let nowProvider: @Sendable () -> Date

    public init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        httpFetcher: any HTTPFetching,
        eventBus: RackEventBus? = nil,
        catalogStore: CatalogStore? = nil,
        allowedHomebrewTeamIDs: Set<String> = EnvironmentProbeService.defaultHomebrewTeamIDs,
        networkProbeURL: URL = EnvironmentProbeService.defaultNetworkProbeURL,
        minimumInstallerDiskSpaceBytes: Int64 = EnvironmentProbeService.defaultMinimumInstallerDiskSpaceBytes,
        writabilityChecker: (@Sendable (URL) -> Bool)? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(
            paths: paths,
            commandRunner: commandRunner,
            httpFetcher: httpFetcher,
            eventBus: eventBus,
            catalogStore: catalogStore,
            allowedHomebrewTeamIDs: allowedHomebrewTeamIDs,
            networkProbeURL: networkProbeURL,
            minimumInstallerDiskSpaceBytes: minimumInstallerDiskSpaceBytes,
            writabilityChecker: writabilityChecker,
            itemRemover: { url in try FileManager.default.removeItem(at: url) },
            nowProvider: nowProvider
        )
    }

    internal init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        httpFetcher: any HTTPFetching,
        eventBus: RackEventBus? = nil,
        catalogStore: CatalogStore? = nil,
        allowedHomebrewTeamIDs: Set<String> = EnvironmentProbeService.defaultHomebrewTeamIDs,
        networkProbeURL: URL = EnvironmentProbeService.defaultNetworkProbeURL,
        minimumInstallerDiskSpaceBytes: Int64 = EnvironmentProbeService.defaultMinimumInstallerDiskSpaceBytes,
        writabilityChecker: (@Sendable (URL) -> Bool)? = nil,
        itemRemover: @escaping @Sendable (URL) throws -> Void,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.commandRunner = commandRunner
        self.httpFetcher = httpFetcher
        self.eventBus = eventBus
        self.catalogStore = catalogStore
        self.allowedHomebrewTeamIDs = allowedHomebrewTeamIDs
        self.networkProbeURL = networkProbeURL
        self.minimumInstallerDiskSpaceBytes = minimumInstallerDiskSpaceBytes
        self.writabilityChecker = writabilityChecker ?? Self.defaultIsDirectoryWritable(_:)
        self.itemRemover = itemRemover
        self.nowProvider = nowProvider
    }

    // MARK: - Stateless Environment Probes

    /// Probes official endpoint reachability using `HTTPTimeoutTier.probe` (`5 s`) and broadcasts
    /// `.networkStatusChanged` when `eventBus` is configured.
    ///
    /// Distinguishes HTTP error responses (`isOnline == true`, `isServiceHealthy == false`, preserving
    /// `statusCode` and setting `errorDetail` for `>= 400`) from transport/connection failures
    /// (`isOnline == false`, `statusCode == nil`).
    public func probeNetwork(proxyConfig: ProxyConfig? = nil) async -> NetworkProbeResult {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let probedAt: Date
        let result: NetworkProbeResult

        do {
            let response = try await httpFetcher.probe(
                url: networkProbeURL,
                method: "HEAD",
                headers: [:],
                timeoutTier: .probe,
                proxyConfig: proxyConfig
            )
            probedAt = nowProvider()
            let latencyMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
            let errorDetail: String? =
                if response.statusCode >= 400 {
                    "HTTP \(response.statusCode) for \(CredentialRedactor.redact(networkProbeURL.absoluteString))."
                } else {
                    nil
                }
            result = NetworkProbeResult(
                probeURL: networkProbeURL,
                isOnline: true,
                statusCode: response.statusCode,
                latencyMS: latencyMS,
                errorDetail: errorDetail,
                probedAt: probedAt
            )
        } catch {
            probedAt = nowProvider()
            let latencyMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
            let detail = CredentialRedactor.redact(error.errorDescription ?? error.code)
            result = NetworkProbeResult(
                probeURL: networkProbeURL,
                isOnline: false,
                statusCode: nil,
                latencyMS: latencyMS,
                errorDetail: detail,
                probedAt: probedAt
            )
        }

        await eventBus?.publish(.networkStatusChanged(isOnline: result.isOnline, timestamp: probedAt))
        return result
    }

    /// Verifies Xcode Command Line Tools non-interactively via `xcode-select -p`, `clang --version`,
    /// and `git --version`, preserving timeout or unexpected execution errors instead of misreporting
    /// them as `.cltNotInstalled`.
    public func probeXcodeCLT() async -> XcodeCLTProbeResult {
        let selectSpec = CommandSpec(
            executablePath: "/usr/bin/xcode-select",
            arguments: ["-p"],
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.probeCommandTimeout
        )
        let clangSpec = CommandSpec(
            executablePath: "/usr/bin/clang",
            arguments: ["--version"],
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.probeCommandTimeout
        )
        let gitSpec = CommandSpec(
            executablePath: "/usr/bin/git",
            arguments: ["--version"],
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.probeCommandTimeout
        )

        var developerDir: String?
        var clangVersion: String?
        var gitVersion: String?
        var unexpectedProbeError: RackError?
        var confirmedMissing = false

        do {
            let output = try await commandRunner.run(selectSpec)
            let trimmed = output.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                confirmedMissing = true
            } else {
                developerDir = trimmed
            }
        } catch {
            if Self.isTimeoutError(error) {
                unexpectedProbeError = error
            } else {
                confirmedMissing = true
            }
        }

        do {
            let output = try await commandRunner.run(clangSpec)
            clangVersion = Self.firstNonEmptyLine(of: output.stdoutString)
            if clangVersion == nil, unexpectedProbeError == nil {
                unexpectedProbeError = .commandFailed(
                    command: "/usr/bin/clang --version",
                    exitCode: output.exitCode,
                    stderrSummary: "Unexpected empty clang --version output."
                )
            }
        } catch {
            if Self.isConfirmedCLTAbsenceError(executablePath: clangSpec.executablePath, error: error) {
                confirmedMissing = true
            } else if unexpectedProbeError == nil {
                unexpectedProbeError = error
            }
        }

        do {
            let output = try await commandRunner.run(gitSpec)
            gitVersion = Self.firstNonEmptyLine(of: output.stdoutString)
            if gitVersion == nil, unexpectedProbeError == nil {
                unexpectedProbeError = .commandFailed(
                    command: "/usr/bin/git --version",
                    exitCode: output.exitCode,
                    stderrSummary: "Unexpected empty git --version output."
                )
            }
        } catch {
            if Self.isConfirmedCLTAbsenceError(executablePath: gitSpec.executablePath, error: error) {
                confirmedMissing = true
            } else if unexpectedProbeError == nil {
                unexpectedProbeError = error
            }
        }

        let isInstalled = developerDir != nil && clangVersion != nil && gitVersion != nil
        let reportedError: RackError? =
            if isInstalled {
                nil
            } else if let unexpectedProbeError, !confirmedMissing {
                unexpectedProbeError
            } else {
                .cltNotInstalled
            }

        return XcodeCLTProbeResult(
            isInstalled: isInstalled,
            developerDirectory: developerDir,
            clangVersion: clangVersion,
            gitVersion: gitVersion,
            error: reportedError
        )
    }

    /// Probes Homebrew (`paths.homebrewExecutableURL --version`) and checks current-user writability
    /// of `paths.homebrewPrefixURL`, cleanly distinguishing `.ready`, `.prefixNotWritable`,
    /// `.notInstalled`, and `.probeFailed` (timeouts or unexpected execution failures).
    public func probeHomebrew() async -> HomebrewProbeResult {
        let executablePath = paths.homebrewExecutableURL.path
        let prefixPath = paths.homebrewPrefixURL.path
        let cacheKey = "homebrew_version:\(executablePath)"
        let fingerprint = Self.binaryFingerprint(atPath: executablePath)
        let version: String
        if let fingerprint, let cached = cachedVersion(forKey: cacheKey, fingerprint: fingerprint) {
            version = cached
        } else {
            let spec = CommandSpec(
                executablePath: executablePath,
                arguments: ["--version"],
                workingDirectory: paths.homeDirectoryURL.path,
                timeout: Self.probeCommandTimeout
            )
            let output: CommandOutput
            do {
                output = try await commandRunner.run(spec)
            } catch {
                if Self.isConfirmedMissingBinary(executablePath: executablePath, error: error) {
                    return HomebrewProbeResult(
                        status: .notInstalled,
                        executablePath: executablePath,
                        prefixPath: prefixPath,
                        version: nil,
                        isPrefixWritable: false,
                        error: .brewNotInstalled
                    )
                }
                return HomebrewProbeResult(
                    status: .probeFailed,
                    executablePath: executablePath,
                    prefixPath: prefixPath,
                    version: nil,
                    isPrefixWritable: false,
                    error: error
                )
            }
            guard let parsed = Self.parseHomebrewVersion(output.stdoutString) else {
                return HomebrewProbeResult(
                    status: .probeFailed,
                    executablePath: executablePath,
                    prefixPath: prefixPath,
                    version: nil,
                    isPrefixWritable: false,
                    error: .commandFailed(
                        command: "\(executablePath) --version",
                        exitCode: output.exitCode,
                        stderrSummary: "Unexpected Homebrew --version output."
                    )
                )
            }
            version = parsed
            if let fingerprint {
                storeVersion(version, forKey: cacheKey, fingerprint: fingerprint)
            }
        }

        let isWritable = writabilityChecker(paths.homebrewPrefixURL)
        if !isWritable {
            return HomebrewProbeResult(
                status: .prefixNotWritable,
                executablePath: executablePath,
                prefixPath: prefixPath,
                version: version,
                isPrefixWritable: false,
                error: .brewPrefixNotWritable(path: prefixPath)
            )
        }

        return HomebrewProbeResult(
            status: .ready,
            executablePath: executablePath,
            prefixPath: prefixPath,
            version: version,
            isPrefixWritable: true,
            error: nil
        )
    }

    /// Probes `vfox` (`paths.vfoxExecutableURL --version`), distinguishing confirmed absence
    /// (`.vfoxNotInstalled`) from timeouts or unexpected probe execution errors.
    public func probeVfox() async -> VfoxProbeResult {
        let executablePath = paths.vfoxExecutableURL.path
        let cacheKey = "vfox_version:\(executablePath)"
        let fingerprint = Self.binaryFingerprint(atPath: executablePath)
        if let fingerprint, let cached = cachedVersion(forKey: cacheKey, fingerprint: fingerprint) {
            return VfoxProbeResult(
                isInstalled: true,
                executablePath: executablePath,
                version: cached,
                error: nil
            )
        }
        let spec = CommandSpec(
            executablePath: executablePath,
            arguments: ["--version"],
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.probeCommandTimeout
        )

        let output: CommandOutput
        do {
            output = try await commandRunner.run(spec)
        } catch {
            let reportedError: RackError =
                Self.isConfirmedMissingBinary(executablePath: executablePath, error: error)
                ? .vfoxNotInstalled
                : error
            return VfoxProbeResult(
                isInstalled: false,
                executablePath: executablePath,
                version: nil,
                error: reportedError
            )
        }

        guard let version = Self.parseVfoxVersion(output.stdoutString) else {
            return VfoxProbeResult(
                isInstalled: false,
                executablePath: executablePath,
                version: nil,
                error: .commandFailed(
                    command: "\(executablePath) --version",
                    exitCode: output.exitCode,
                    stderrSummary: "Unexpected vfox --version output."
                )
            )
        }

        if let fingerprint {
            storeVersion(version, forKey: cacheKey, fingerprint: fingerprint)
        }

        return VfoxProbeResult(
            isInstalled: true,
            executablePath: executablePath,
            version: version,
            error: nil
        )
    }

    /// Runs all four stateless environment probes concurrently and aggregates the report.
    public func probeAll(proxyConfig: ProxyConfig? = nil) async -> EnvironmentProbeReport {
        async let network = probeNetwork(proxyConfig: proxyConfig)
        async let clt = probeXcodeCLT()
        async let homebrew = probeHomebrew()
        async let vfox = probeVfox()

        return await EnvironmentProbeReport(
            network: network,
            xcodeCLT: clt,
            homebrew: homebrew,
            vfox: vfox,
            probedAt: nowProvider()
        )
    }

}
