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

public struct HomebrewWritePermissionReport: Sendable, Equatable {
    public let cellarPath: String
    public let varHomebrewPath: String
    public let repositoryPath: String
    public let cellarWritable: Bool
    public let varHomebrewWritable: Bool
    public let repositoryWritable: Bool

    public var canManagePackages: Bool { cellarWritable && varHomebrewWritable }
    public var canUpdateRepository: Bool { repositoryWritable }

    public init(
        cellarPath: String, varHomebrewPath: String, repositoryPath: String,
        cellarWritable: Bool, varHomebrewWritable: Bool, repositoryWritable: Bool
    ) {
        (self.cellarPath, self.varHomebrewPath, self.repositoryPath) = (cellarPath, varHomebrewPath, repositoryPath)
        (self.cellarWritable, self.varHomebrewWritable, self.repositoryWritable) = (
            cellarWritable, varHomebrewWritable, repositoryWritable
        )
    }

    public static func probe(
        paths: AppPaths,
        writabilityChecker: (URL) -> Bool = { FileManager.default.isWritableFile(atPath: $0.path) }
    ) -> HomebrewWritePermissionReport {
        let cellarURL = paths.homebrewCellarURL
        let varURL = paths.varHomebrewDirURL
        let repoRaw = paths.environment["HOMEBREW_REPOSITORY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let repoURL =
            if let repoRaw, !repoRaw.isEmpty {
                AppPaths.expandTilde(repoRaw, homeDirectoryURL: paths.homeDirectoryURL)
            } else {
                paths.homebrewPrefixURL
            }
        func check(_ url: URL) -> Bool {
            let candidate = UnsafeDarwinBridge.inspectPath(url.path).exists ? url : url.deletingLastPathComponent()
            return writabilityChecker(candidate)
        }
        return HomebrewWritePermissionReport(
            cellarPath: cellarURL.path, varHomebrewPath: varURL.path, repositoryPath: repoURL.path,
            cellarWritable: check(cellarURL), varHomebrewWritable: check(varURL), repositoryWritable: check(repoURL)
        )
    }

    public static func isAppManagementPermissionDenied(path: String? = nil, detail: String) -> Bool {
        let lowered = detail.lowercased()
        let isEPERM =
            lowered.contains("operation not permitted")
            || lowered.contains("eperm")
            || lowered.contains("ktccservicesystempolicyappbundles")
            || lowered.contains("app management")
        guard isEPERM else { return false }
        if lowered.contains("ktccservicesystempolicyappbundles") || lowered.contains("app management")
            || lowered.contains("/applications")
        {
            return true
        }
        if let path, path.lowercased().contains("/applications") {
            return true
        }
        return false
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
