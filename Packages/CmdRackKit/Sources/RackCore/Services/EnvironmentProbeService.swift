import CryptoKit
public import Foundation

// MARK: - Probe Result Models

public struct NetworkProbeResult: Codable, Sendable, Equatable {
    public let probeURL: URL
    public let isOnline: Bool
    public let statusCode: Int?
    public let latencyMS: Int
    public let errorDetail: String?
    public let probedAt: Date

    public init(
        probeURL: URL,
        isOnline: Bool,
        statusCode: Int? = nil,
        latencyMS: Int,
        errorDetail: String? = nil,
        probedAt: Date = Date()
    ) {
        self.probeURL = probeURL
        self.isOnline = isOnline
        self.statusCode = statusCode
        self.latencyMS = latencyMS
        self.errorDetail = errorDetail
        self.probedAt = probedAt
    }

    /// Returns `true` when the endpoint responded over HTTP with a non-error (`2xx`/`3xx`) status code.
    public var isServiceHealthy: Bool {
        isOnline && (statusCode.map { (200..<400).contains($0) } ?? false)
    }
}

public struct XcodeCLTProbeResult: Sendable, Equatable {
    public let isInstalled: Bool
    public let developerDirectory: String?
    public let clangVersion: String?
    public let gitVersion: String?
    public let error: RackError?

    public init(
        isInstalled: Bool,
        developerDirectory: String? = nil,
        clangVersion: String? = nil,
        gitVersion: String? = nil,
        error: RackError? = nil
    ) {
        self.isInstalled = isInstalled
        self.developerDirectory = developerDirectory
        self.clangVersion = clangVersion
        self.gitVersion = gitVersion
        self.error = error
    }
}

public enum HomebrewProbeStatus: String, Codable, Sendable, Equatable {
    case ready
    case prefixNotWritable = "prefix_not_writable"
    case notInstalled = "not_installed"
    case probeFailed = "probe_failed"
}

public struct HomebrewProbeResult: Sendable, Equatable {
    public let status: HomebrewProbeStatus
    public let executablePath: String
    public let prefixPath: String
    public let version: String?
    public let isPrefixWritable: Bool
    public let error: RackError?

    public init(
        status: HomebrewProbeStatus,
        executablePath: String,
        prefixPath: String,
        version: String? = nil,
        isPrefixWritable: Bool,
        error: RackError? = nil
    ) {
        self.status = status
        self.executablePath = executablePath
        self.prefixPath = prefixPath
        self.version = version
        self.isPrefixWritable = isPrefixWritable
        self.error = error
    }

    public var isInstalled: Bool {
        status == .ready || status == .prefixNotWritable
    }

    public var isReady: Bool {
        status == .ready
    }
}

public struct VfoxProbeResult: Sendable, Equatable {
    public let isInstalled: Bool
    public let executablePath: String
    public let version: String?
    public let error: RackError?

    public init(
        isInstalled: Bool,
        executablePath: String,
        version: String? = nil,
        error: RackError? = nil
    ) {
        self.isInstalled = isInstalled
        self.executablePath = executablePath
        self.version = version
        self.error = error
    }
}

public struct EnvironmentProbeReport: Sendable, Equatable {
    public let network: NetworkProbeResult
    public let xcodeCLT: XcodeCLTProbeResult
    public let homebrew: HomebrewProbeResult
    public let vfox: VfoxProbeResult
    public let probedAt: Date

    public init(
        network: NetworkProbeResult,
        xcodeCLT: XcodeCLTProbeResult,
        homebrew: HomebrewProbeResult,
        vfox: VfoxProbeResult,
        probedAt: Date = Date()
    ) {
        self.network = network
        self.xcodeCLT = xcodeCLT
        self.homebrew = homebrew
        self.vfox = vfox
        self.probedAt = probedAt
    }

    public var isReadyForCoreWorkflows: Bool {
        xcodeCLT.isInstalled && homebrew.isReady && vfox.isInstalled
    }
}

public struct VerifiedInstallerPackage: Sendable, Equatable {
    public let fileURL: URL
    public let teamID: String
    public let sha256: String
    public let bytesWritten: Int64

    public init(fileURL: URL, teamID: String, sha256: String, bytesWritten: Int64) {
        self.fileURL = fileURL
        self.teamID = teamID
        self.sha256 = sha256
        self.bytesWritten = bytesWritten
    }
}

public struct ManagedDataCleanupOptions: Sendable, Equatable {
    public let preserveBackups: Bool

    public init(preserveBackups: Bool = false) {
        self.preserveBackups = preserveBackups
    }

    public static let all = ManagedDataCleanupOptions(preserveBackups: false)
    public static let preservingBackups = ManagedDataCleanupOptions(preserveBackups: true)
}

public struct ManagedDataCleanupReport: Sendable, Equatable {
    public let removedPaths: [String]
    public let skippedMissingPaths: [String]
    public let shellFencedBlockRemoved: Bool
    public let databasesClosed: Bool

    public init(
        removedPaths: [String],
        skippedMissingPaths: [String],
        shellFencedBlockRemoved: Bool,
        databasesClosed: Bool
    ) {
        self.removedPaths = removedPaths
        self.skippedMissingPaths = skippedMissingPaths
        self.shellFencedBlockRemoved = shellFencedBlockRemoved
        self.databasesClosed = databasesClosed
    }
}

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

    private static let allowedGitHubHost = "github.com"
    private static let allowedReleaseDeliveryHosts: Set<String> = [
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
    ]
    private static let hexLookup: [Character] = Array("0123456789abcdef")

    public let paths: AppPaths
    public let allowedHomebrewTeamIDs: Set<String>
    public let networkProbeURL: URL
    public let minimumInstallerDiskSpaceBytes: Int64

    private let commandRunner: any CommandRunning
    private let httpFetcher: any HTTPFetching
    private let eventBus: RackEventBus?
    private let writabilityChecker: @Sendable (URL) -> Bool
    private let itemRemover: @Sendable (URL) throws -> Void
    private let nowProvider: @Sendable () -> Date

    public init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        httpFetcher: any HTTPFetching,
        eventBus: RackEventBus? = nil,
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

        guard let version = Self.parseHomebrewVersion(output.stdoutString) else {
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

    // MARK: - Homebrew .pkg Supply-Chain Download & Verification

    /// Validates that `url` uses HTTPS:443 on Homebrew's strict download host allowlist
    /// (`github.com` under `/Homebrew/brew/...*.pkg`, `objects.githubusercontent.com`,
    /// `release-assets.githubusercontent.com`, or `github-releases.githubusercontent.com`).
    public static func validateHomebrewInstallerURL(_ url: URL) throws(RackError) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" else {
            throw .pkgSignatureInvalid(
                detail: "Homebrew installer download must use HTTPS (got '\(url.scheme ?? "none")')."
            )
        }

        if url.user != nil || url.password != nil {
            throw .pkgSignatureInvalid(
                detail: "Homebrew installer URL must not embed credentials."
            )
        }

        if let port = url.port, port != 443 {
            throw .pkgSignatureInvalid(
                detail: "Homebrew installer URL must use standard HTTPS port 443 (got \(port))."
            )
        }

        guard let host = url.host?.lowercased(), !host.isEmpty else {
            throw .pkgSignatureInvalid(detail: "Homebrew installer URL is missing a host.")
        }

        let loweredRawPath = url.absoluteString.lowercased()
        if url.pathComponents.contains("..") || loweredRawPath.contains("%2e%2e") {
            throw .pkgSignatureInvalid(detail: "Homebrew installer URL contains forbidden path traversal.")
        }

        if host == allowedGitHubHost {
            let components = url.pathComponents
            guard components.count >= 4,
                components[0] == "/",
                components[1].lowercased() == "homebrew",
                components[2].lowercased() == "brew",
                url.lastPathComponent.lowercased().hasSuffix(".pkg")
            else {
                throw .pkgSignatureInvalid(
                    detail: "GitHub installer URL must reside under /Homebrew/brew/ and point to a .pkg asset."
                )
            }
        } else if allowedReleaseDeliveryHosts.contains(host) {
            guard url.path.count > 1 else {
                throw .pkgSignatureInvalid(
                    detail: "Homebrew release object URL is missing a valid asset path."
                )
            }
        } else {
            throw .pkgSignatureInvalid(
                detail: "Untrusted Homebrew installer host '\(host)'."
            )
        }
    }

    /// Streams a Homebrew `.pkg` installer into a private per-call `0o700` subdirectory under
    /// `paths.downloadsDirURL`, validates every HTTP redirect against the strict allowlist before
    /// following it, and verifies `CryptoKit.SHA256`, `pkgutil --check-signature`, and
    /// `spctl -a -vv --type install`.
    ///
    /// On ANY download or verification failure, removes the private per-call directory and surfaces
    /// both the original error and any cleanup error if removal fails.
    public func downloadAndVerifyHomebrewInstaller(
        from downloadURL: URL,
        expectedSHA256: String? = nil,
        proxyConfig: ProxyConfig? = nil,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)? = nil
    ) async throws(RackError) -> VerifiedInstallerPackage {
        try Self.validateHomebrewInstallerURL(downloadURL)
        try ensureSecureDownloadsDirectory()

        let sessionDirURL = paths.downloadsDirURL.appendingPathComponent(
            UUID().uuidString.lowercased(),
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(at: sessionDirURL, withIntermediateDirectories: false)
        } catch {
            throw .ioError(path: sessionDirURL.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: sessionDirURL.path)

        let destinationURL = sessionDirURL.appendingPathComponent(
            Self.safeInstallerFilename(from: downloadURL),
            isDirectory: false
        )

        do {
            let downloadResult = try await httpFetcher.download(
                url: downloadURL,
                to: destinationURL,
                headers: [:],
                minimumRequiredBytes: minimumInstallerDiskSpaceBytes,
                timeoutTier: .largeDownload,
                proxyConfig: proxyConfig,
                redirectValidator: { redirectURL throws(RackError) in
                    try Self.validateHomebrewInstallerURL(redirectURL)
                },
                onProgress: onProgress
            )

            let (teamID, sha256) = try await verifyDownloadedHomebrewInstaller(
                at: downloadResult.fileURL,
                expectedSHA256: expectedSHA256
            )
            return VerifiedInstallerPackage(
                fileURL: downloadResult.fileURL,
                teamID: teamID,
                sha256: sha256,
                bytesWritten: downloadResult.bytesWritten
            )
        } catch {
            try cleanupFailedInstallerDirectory(sessionDirURL, originalError: error)
            throw error
        }
    }

    /// Computes the lowercase hex SHA-256 digest of a file using streaming `FileHandle` chunks
    /// and `CryptoKit.SHA256` with zero `unsafe` pointers.
    public static func computeSHA256Hex(of fileURL: URL) throws(RackError) -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }

        let digest = hasher.finalize()
        return hexString(from: digest)
    }

    // MARK: - Managed Data Cleanup Orchestrator

    /// Cleanly removes ONLY CmdRack-managed paths (`appSupportDirURL`, `cachesDirURL`, `logsDirURL`,
    /// `managedShellDirURL`) after preflighting every managed path & ancestor symlink BEFORE closing
    /// database connections or mutating files.
    ///
    /// Never modifies or removes user native `~/.zshrc` outside the injected callback,
    /// `paths.authoritativeBrewEnvURL`, `paths.vfoxConfigRootDirURL`, or `paths.homebrewPrefixURL`.
    @discardableResult
    public func cleanManagedData(
        databaseManager: DatabaseManager? = nil,
        options: ManagedDataCleanupOptions = .all,
        removeShellFencedBlock: (@Sendable () async throws(RackError) -> Bool)? = nil
    ) async throws(RackError) -> ManagedDataCleanupReport {
        // 1. Preflight ALL managed roots (and backup dir identity when preserving backups)
        // BEFORE closing databases, mutating shell config, or deleting any files.
        let managedRoots = [
            paths.appSupportDirURL,
            paths.cachesDirURL,
            paths.logsDirURL,
            paths.managedShellDirURL,
        ]
        var appSupportExists = false
        for root in managedRoots {
            let status = try validateManagedPathAncestors(for: root)
            if root == paths.appSupportDirURL {
                appSupportExists = status.exists
            }
        }

        var preservedBackupIdentity: FileIdentity?
        if options.preserveBackups && appSupportExists {
            let backupStatus = try validateManagedPathAncestors(for: paths.backupsDirURL)
            if backupStatus.exists, let deviceID = backupStatus.deviceID, let inode = backupStatus.inode {
                preservedBackupIdentity = FileIdentity(deviceID: deviceID, inode: inode)
            }
        }

        // 2. Close databases and invoke optional shell fenced-block removal.
        var databasesClosed = false
        if let databaseManager {
            try databaseManager.closeAll()
            databasesClosed = true
        }

        var shellFencedBlockRemoved = false
        if let removeShellFencedBlock {
            do {
                shellFencedBlockRemoved = try await removeShellFencedBlock()
            } catch {
                if databasesClosed {
                    throw .ioError(
                        path: paths.targetZshrcURL.path,
                        detail:
                            "Cleanup halted after closing databases (databasesClosed=true, shellFencedBlockRemoved=false, removedCount=0): \(error.errorDescription ?? error.code)"
                    )
                }
                throw error
            }
        }

        // 3. Remove managed directories with point-of-use validation and partial-progress reporting.
        var removedPaths: [String] = []
        var skippedMissingPaths: [String] = []

        do {
            if options.preserveBackups {
                try cleanDirectoryPreservingIdentity(
                    directoryURL: paths.appSupportDirURL,
                    preservedIdentity: preservedBackupIdentity,
                    removedPaths: &removedPaths,
                    skippedMissingPaths: &skippedMissingPaths
                )
            } else {
                try removeManagedDirectory(
                    paths.appSupportDirURL,
                    removedPaths: &removedPaths,
                    skippedMissingPaths: &skippedMissingPaths
                )
            }

            for managedDir in [paths.cachesDirURL, paths.logsDirURL, paths.managedShellDirURL] {
                try removeManagedDirectory(
                    managedDir,
                    removedPaths: &removedPaths,
                    skippedMissingPaths: &skippedMissingPaths
                )
            }
        } catch {
            if databasesClosed || shellFencedBlockRemoved || !removedPaths.isEmpty {
                let reason = CredentialRedactor.redact(error.errorDescription ?? error.code)
                let removedSummary = removedPaths.joined(separator: ", ")
                throw .ioError(
                    path: paths.appSupportDirURL.path,
                    detail:
                        "Cleanup failed after partial progress (databasesClosed=\(databasesClosed), shellFencedBlockRemoved=\(shellFencedBlockRemoved), removedCount=\(removedPaths.count), removed=[\(removedSummary)]): \(reason)"
                )
            }
            throw error
        }

        return ManagedDataCleanupReport(
            removedPaths: removedPaths,
            skippedMissingPaths: skippedMissingPaths,
            shellFencedBlockRemoved: shellFencedBlockRemoved,
            databasesClosed: databasesClosed
        )
    }

    // MARK: - Signature Verification Helpers

    private func verifyDownloadedHomebrewInstaller(
        at pkgURL: URL,
        expectedSHA256: String?
    ) async throws(RackError) -> (teamID: String, sha256: String) {
        let fileStatus = try UnsafeDarwinBridge.inspectPathStrict(pkgURL.path)
        guard fileStatus.exists, !fileStatus.isSymlink else {
            throw .pkgSignatureInvalid(
                detail: "Downloaded installer is missing or is a symbolic link."
            )
        }

        let actualSHA256: String
        do {
            actualSHA256 = try Self.computeSHA256Hex(of: pkgURL)
        } catch {
            throw .pkgSignatureInvalid(
                detail: "Failed to hash downloaded installer: \(error.errorDescription ?? error.code)"
            )
        }

        if let expectedSHA256 {
            let normalizedExpected = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.isValidSHA256Hex(normalizedExpected) else {
                throw .pkgSignatureInvalid(detail: "Expected SHA-256 digest is malformed.")
            }
            guard actualSHA256 == normalizedExpected else {
                throw .pkgSignatureInvalid(
                    detail: "SHA-256 mismatch (expected \(normalizedExpected), got \(actualSHA256))."
                )
            }
        }

        let pkgutilSpec = CommandSpec(
            executablePath: "/usr/sbin/pkgutil",
            arguments: ["--check-signature", pkgURL.path],
            workingDirectory: pkgURL.deletingLastPathComponent().path,
            timeout: Self.signatureCommandTimeout
        )
        let pkgutilOutput: CommandOutput
        do {
            pkgutilOutput = try await commandRunner.run(pkgutilSpec)
        } catch {
            throw .pkgSignatureInvalid(
                detail: "pkgutil --check-signature failed: \(error.errorDescription ?? error.code)"
            )
        }

        let pkgutilCombined = pkgutilOutput.stdoutString + "\n" + pkgutilOutput.stderrString
        let teamID = try Self.validatePkgutilOutput(
            pkgutilCombined,
            allowedTeamIDs: allowedHomebrewTeamIDs
        )

        let spctlSpec = CommandSpec(
            executablePath: "/usr/sbin/spctl",
            arguments: ["-a", "-vv", "--type", "install", pkgURL.path],
            workingDirectory: pkgURL.deletingLastPathComponent().path,
            timeout: Self.signatureCommandTimeout
        )
        let spctlOutput: CommandOutput
        do {
            spctlOutput = try await commandRunner.run(spctlSpec)
        } catch {
            throw .pkgSignatureInvalid(
                detail: "spctl assessment failed: \(error.errorDescription ?? error.code)"
            )
        }

        let spctlCombined = spctlOutput.stdoutString + "\n" + spctlOutput.stderrString
        try Self.validateSpctlOutput(spctlCombined, allowedTeamIDs: allowedHomebrewTeamIDs)

        return (teamID: teamID, sha256: actualSHA256)
    }

    private func cleanupFailedInstallerDirectory(
        _ sessionDirURL: URL,
        originalError: RackError
    ) throws(RackError) {
        let status: UnsafeDarwinBridge.SymlinkStatus
        do {
            status = try UnsafeDarwinBridge.inspectPathStrict(sessionDirURL.path)
        } catch let inspectError {
            throw Self.combineInstallerAndCleanupError(
                originalError: originalError,
                cleanupPath: sessionDirURL.path,
                cleanupDetail: inspectError.errorDescription ?? inspectError.code
            )
        }
        guard status.exists else { return }

        do {
            try itemRemover(sessionDirURL)
        } catch {
            throw Self.combineInstallerAndCleanupError(
                originalError: originalError,
                cleanupPath: sessionDirURL.path,
                cleanupDetail: error.localizedDescription
            )
        }
    }

    private static func combineInstallerAndCleanupError(
        originalError: RackError,
        cleanupPath: String,
        cleanupDetail: String
    ) -> RackError {
        let redactedCleanup = CredentialRedactor.redact(cleanupDetail)
        if case let .pkgSignatureInvalid(detail) = originalError {
            return .pkgSignatureInvalid(
                detail:
                    "\(detail) (Cleanup of temporary installer directory '\(cleanupPath)' also failed: \(redactedCleanup))"
            )
        }
        let originalSummary = CredentialRedactor.redact(originalError.errorDescription ?? originalError.code)
        return .ioError(
            path: cleanupPath,
            detail: "Installer download failed (\(originalSummary)) and cleanup also failed: \(redactedCleanup)"
        )
    }

    internal static func validatePkgutilOutput(
        _ output: String,
        allowedTeamIDs: Set<String>
    ) throws(RackError) -> String {
        let lowered = output.lowercased()
        guard lowered.contains("signed by a developer certificate issued by apple"),
            !lowered.contains("not signed"),
            !lowered.contains("has since expired"),
            !lowered.contains("invalid")
        else {
            throw .pkgSignatureInvalid(
                detail: "pkgutil did not confirm a valid Apple-issued distribution signature."
            )
        }

        guard output.contains("Developer ID Certification Authority"),
            output.contains("Apple Root CA")
        else {
            throw .pkgSignatureInvalid(
                detail: "pkgutil certificate chain is missing Apple Developer ID root authorities."
            )
        }

        guard let teamID = extractDeveloperIDInstallerTeamID(from: output) else {
            throw .pkgSignatureInvalid(
                detail: "Could not locate Developer ID Installer Team ID in pkgutil output."
            )
        }

        guard allowedTeamIDs.contains(teamID) else {
            throw .pkgSignatureInvalid(
                detail: "Unexpected Homebrew installer Team ID '\(teamID)'."
            )
        }

        return teamID
    }

    internal static func validateSpctlOutput(
        _ output: String,
        allowedTeamIDs: Set<String>
    ) throws(RackError) {
        let lowered = output.lowercased()
        guard lowered.contains("accepted"), !lowered.contains("rejected") else {
            throw .pkgSignatureInvalid(detail: "Gatekeeper spctl did not accept the installer package.")
        }
        guard lowered.contains("notarized developer id") else {
            throw .pkgSignatureInvalid(detail: "Gatekeeper spctl did not confirm Notarized Developer ID.")
        }
        if let originLine = output.split(whereSeparator: \.isNewline).first(where: {
            $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("origin=")
        }) {
            guard let teamID = extractTeamIDInParentheses(from: String(originLine)),
                allowedTeamIDs.contains(teamID)
            else {
                throw .pkgSignatureInvalid(
                    detail: "Gatekeeper spctl origin Team ID does not match allowed Homebrew Team IDs."
                )
            }
        }
    }

    // MARK: - Managed Path Ancestor & Cleanup Helpers

    private struct FileIdentity: Equatable {
        let deviceID: UInt64
        let inode: UInt64
    }

    /// Walks every relative path component from canonicalized `paths.homeDirectoryURL` down to `targetURL`
    /// using strict `lstat(2)` so neither target directories nor their intermediate ancestors may be symlinks
    /// or inaccessible directories (`EACCES`).
    @discardableResult
    private func validateManagedPathAncestors(for targetURL: URL) throws(RackError) -> UnsafeDarwinBridge.SymlinkStatus
    {
        let normalizedHome = paths.homeDirectoryURL.standardizedFileURL
        let normalizedTarget = targetURL.standardizedFileURL
        let homeComponents = normalizedHome.pathComponents
        let targetComponents = normalizedTarget.pathComponents

        guard targetComponents.count >= homeComponents.count,
            Array(targetComponents.prefix(homeComponents.count)) == homeComponents
        else {
            throw .ioError(
                path: normalizedTarget.path,
                detail: "Managed path escapes trusted home directory root."
            )
        }

        let relativeComponents = Array(targetComponents.dropFirst(homeComponents.count))
        var current = normalizedHome.resolvingSymlinksInPath().standardizedFileURL
        var displayCurrent = normalizedHome
        var latestStatus = try UnsafeDarwinBridge.inspectPathStrict(current.path)

        for component in relativeComponents {
            current = current.appendingPathComponent(component)
            displayCurrent = displayCurrent.appendingPathComponent(component)
            let status = try UnsafeDarwinBridge.inspectPathStrict(current.path)
            if !status.exists {
                return status
            }
            if status.isSymlink {
                let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: current.path)) ?? ""
                throw .configSymlinkDetected(path: displayCurrent.path, target: target)
            }
            latestStatus = status
        }

        return latestStatus
    }

    private func removeManagedDirectory(
        _ directoryURL: URL,
        removedPaths: inout [String],
        skippedMissingPaths: inout [String]
    ) throws(RackError) {
        let status = try validateManagedPathAncestors(for: directoryURL)
        guard status.exists else {
            skippedMissingPaths.append(directoryURL.path)
            return
        }
        do {
            try itemRemover(directoryURL)
            removedPaths.append(directoryURL.path)
        } catch {
            throw .ioError(path: directoryURL.path, detail: error.localizedDescription)
        }
    }

    private func cleanDirectoryPreservingIdentity(
        directoryURL: URL,
        preservedIdentity: FileIdentity?,
        removedPaths: inout [String],
        skippedMissingPaths: inout [String]
    ) throws(RackError) {
        let status = try validateManagedPathAncestors(for: directoryURL)
        guard status.exists else {
            skippedMissingPaths.append(directoryURL.path)
            return
        }

        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            throw .ioError(path: directoryURL.path, detail: error.localizedDescription)
        }

        for child in children {
            let childStatus = try UnsafeDarwinBridge.inspectPathStrict(child.path)
            if let preservedIdentity,
                let childDevice = childStatus.deviceID,
                let childInode = childStatus.inode,
                FileIdentity(deviceID: childDevice, inode: childInode) == preservedIdentity
            {
                continue
            }
            do {
                try itemRemover(child)
                removedPaths.append(child.path)
            } catch {
                throw .ioError(path: child.path, detail: error.localizedDescription)
            }
        }
    }

    // MARK: - Private Parsing & Utility Helpers

    private func ensureSecureDownloadsDirectory() throws(RackError) {
        let dirURL = paths.downloadsDirURL
        _ = try validateManagedPathAncestors(for: dirURL)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: dirURL.path, detail: error.localizedDescription)
        }
        _ = try validateManagedPathAncestors(for: dirURL)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: dirURL.path)
    }

    private static func isTimeoutError(_ error: RackError) -> Bool {
        if case let .commandFailed(_, exitCode, _) = error {
            return exitCode == StructuredPipeRunner.timeoutExitCode
        }
        return false
    }

    private static func isConfirmedMissingBinary(executablePath: String, error: RackError) -> Bool {
        guard case let .commandFailed(_, exitCode, stderrSummary) = error else {
            return false
        }
        if exitCode == StructuredPipeRunner.timeoutExitCode {
            return false
        }
        if exitCode == 127 {
            return true
        }
        let lowered = stderrSummary.lowercased()
        if lowered.contains("no such file or directory") || lowered.contains("enoent") {
            return true
        }
        return !FileManager.default.fileExists(atPath: executablePath)
    }

    private static func isConfirmedCLTAbsenceError(executablePath: String, error: RackError) -> Bool {
        guard case let .commandFailed(_, exitCode, stderrSummary) = error else {
            return false
        }
        if exitCode == StructuredPipeRunner.timeoutExitCode {
            return false
        }
        let lowered = stderrSummary.lowercased()
        if exitCode == 127
            || lowered.contains("no developer tools were found")
            || lowered.contains("no such file or directory")
            || lowered.contains("enoent")
        {
            return true
        }
        return !FileManager.default.fileExists(atPath: executablePath)
    }

    private static func safeInstallerFilename(from url: URL) -> String {
        let candidate = url.lastPathComponent
        if candidate.lowercased().hasSuffix(".pkg"),
            !candidate.isEmpty,
            !candidate.contains("/"),
            !candidate.contains("..")
        {
            return candidate
        }
        return "Homebrew-\(UUID().uuidString.lowercased()).pkg"
    }

    private static func extractDeveloperIDInstallerTeamID(from output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("Developer ID Installer:") else {
                continue
            }
            if let teamID = extractTeamIDInParentheses(from: line) {
                return teamID
            }
        }
        return nil
    }

    private static func extractTeamIDInParentheses(from line: String) -> String? {
        guard let open = line.lastIndex(of: "("),
            let close = line.lastIndex(of: ")"),
            open < close
        else {
            return nil
        }
        let candidate = String(line[line.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        guard candidate.count == 10 else { return nil }
        for scalar in candidate.unicodeScalars {
            let v = scalar.value
            let isUpperOrDigit = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A)
            if !isUpperOrDigit {
                return nil
            }
        }
        return candidate
    }

    private static func isValidSHA256Hex(_ hex: String) -> Bool {
        guard hex.count == 64 else { return false }
        for scalar in hex.unicodeScalars {
            let v = scalar.value
            let isHex =
                (v >= 0x30 && v <= 0x39)
                || (v >= 0x61 && v <= 0x66)
            if !isHex {
                return false
            }
        }
        return true
    }

    private static func hexString(from digest: SHA256.Digest) -> String {
        var chars: [Character] = []
        chars.reserveCapacity(64)
        for byte in digest {
            chars.append(hexLookup[Int(byte >> 4)])
            chars.append(hexLookup[Int(byte & 0x0F)])
        }
        return String(chars)
    }

    private static func firstNonEmptyLine(of text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    internal static func parseHomebrewVersion(_ output: String) -> String? {
        guard let firstLine = firstNonEmptyLine(of: output) else {
            return nil
        }
        let tokens = firstLine.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, tokens[0].lowercased() == "homebrew" else {
            return nil
        }
        return String(tokens[1])
    }

    internal static func parseVfoxVersion(_ output: String) -> String? {
        guard let firstLine = firstNonEmptyLine(of: output) else {
            return nil
        }
        let tokens = firstLine.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = tokens.first, first.lowercased() == "vfox" else {
            return nil
        }
        if tokens.count >= 3, tokens[1].lowercased() == "version" {
            return tokens[2]
        }
        if tokens.count >= 2 {
            return tokens[1]
        }
        return nil
    }

    private static func defaultIsDirectoryWritable(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
            values.isDirectory == true
        else {
            return false
        }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let millis = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        return max(0, Int(millis))
    }
}
