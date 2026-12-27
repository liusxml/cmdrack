public import Foundation

// MARK: - Preset Package Installation Dependency Inversion

/// Headless protocol delegating preset CLI/terminal package installation to `BrewService`
/// without creating compile-time coupling between `ShellConfigStore` and `BrewService`.
public protocol PresetPackageInstalling: Sendable {
    func installPresetPackage(token: String, kind: PackageKind) async throws(RackError)
}

// MARK: - Shell Startup Chain & Diagnostic Models

public enum ZshStartupFileRole: String, Codable, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case zshenv
    case zprofile
    case zshrc

    public var chainOrder: Int {
        switch self {
        case .zshenv:
            0
        case .zprofile:
            1
        case .zshrc:
            2
        }
    }

    public var filename: String {
        ".\(rawValue)"
    }

    public static func < (lhs: ZshStartupFileRole, rhs: ZshStartupFileRole) -> Bool {
        lhs.chainOrder < rhs.chainOrder
    }
}

public struct ShellLineReference: Codable, Sendable, Equatable, Comparable {
    public let filePath: String
    public let fileRole: ZshStartupFileRole
    public let lineNumber: Int
    public let lineContent: String
    public let isConditionalGuard: Bool

    public init(
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int,
        lineContent: String,
        isConditionalGuard: Bool = false
    ) {
        self.filePath = filePath
        self.fileRole = fileRole
        self.lineNumber = lineNumber
        self.lineContent = lineContent
        self.isConditionalGuard = isConditionalGuard
    }

    public static func < (lhs: ShellLineReference, rhs: ShellLineReference) -> Bool {
        if lhs.fileRole != rhs.fileRole {
            return lhs.fileRole < rhs.fileRole
        }
        return lhs.lineNumber < rhs.lineNumber
    }
}

public struct DiscoveredEnvVariable: Codable, Sendable, Equatable {
    public let name: String
    public let rawValue: String
    public let literalValue: String?
    public let isDynamicExpression: Bool
    public let filePath: String
    public let fileRole: ZshStartupFileRole
    public let lineNumber: Int

    public init(
        name: String,
        rawValue: String,
        literalValue: String?,
        isDynamicExpression: Bool,
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int
    ) {
        self.name = name
        self.rawValue = rawValue
        self.literalValue = literalValue
        self.isDynamicExpression = isDynamicExpression
        self.filePath = filePath
        self.fileRole = fileRole
        self.lineNumber = lineNumber
    }
}

public struct ShellVersionManagerConflict: Codable, Sendable, Equatable {
    public let manager: String
    public let filePath: String
    public let fileRole: ZshStartupFileRole
    public let lineNumber: Int
    public let lineSnippet: String

    public init(
        manager: String,
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int,
        lineSnippet: String
    ) {
        self.manager = manager
        self.filePath = filePath
        self.fileRole = fileRole
        self.lineNumber = lineNumber
        self.lineSnippet = lineSnippet
    }
}

public enum ShellInitOrderStatus: String, Codable, Sendable, Equatable {
    case optimal
    case outOfOrder
    case missingBrew
    case missingVfox
    case bothMissing
}

public struct ZshStartupFileSnapshot: Codable, Sendable, Equatable {
    public let role: ZshStartupFileRole
    public let filePath: String
    public let exists: Bool
    public let isSymlink: Bool
    public let symlinkTarget: String?
    public let redactedPreview: String
    public let lineCount: Int

    public init(
        role: ZshStartupFileRole,
        filePath: String,
        exists: Bool,
        isSymlink: Bool,
        symlinkTarget: String?,
        redactedPreview: String,
        lineCount: Int
    ) {
        self.role = role
        self.filePath = filePath
        self.exists = exists
        self.isSymlink = isSymlink
        self.symlinkTarget = symlinkTarget
        self.redactedPreview = redactedPreview
        self.lineCount = lineCount
    }
}

public struct ZshStartupChainScanResult: Codable, Sendable, Equatable {
    public let files: [ZshStartupFileSnapshot]
    public let targetZshrcPreview: String
    public let exportedVariables: [DiscoveredEnvVariable]
    public let effectiveLiteralExports: [String: String]
    public let dynamicExportNames: [String]
    public let pathDefinitions: [ShellLineReference]
    public let brewShellenvLocations: [ShellLineReference]
    public let vfoxActivateLocations: [ShellLineReference]
    public let initOrderStatus: ShellInitOrderStatus
    public let conflicts: [ShellVersionManagerConflict]
    public let hasManagedFence: Bool
    public let diagnosticSummary: String

    public init(
        files: [ZshStartupFileSnapshot],
        targetZshrcPreview: String,
        exportedVariables: [DiscoveredEnvVariable],
        effectiveLiteralExports: [String: String],
        dynamicExportNames: [String],
        pathDefinitions: [ShellLineReference],
        brewShellenvLocations: [ShellLineReference],
        vfoxActivateLocations: [ShellLineReference],
        initOrderStatus: ShellInitOrderStatus,
        conflicts: [ShellVersionManagerConflict],
        hasManagedFence: Bool,
        diagnosticSummary: String
    ) {
        self.files = files
        self.targetZshrcPreview = targetZshrcPreview
        self.exportedVariables = exportedVariables
        self.effectiveLiteralExports = effectiveLiteralExports
        self.dynamicExportNames = dynamicExportNames
        self.pathDefinitions = pathDefinitions
        self.brewShellenvLocations = brewShellenvLocations
        self.vfoxActivateLocations = vfoxActivateLocations
        self.initOrderStatus = initOrderStatus
        self.conflicts = conflicts
        self.hasManagedFence = hasManagedFence
        self.diagnosticSummary = diagnosticSummary
    }
}

// MARK: - Modern Terminal & CLI Preset Catalog

public struct ShellToolPreset: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let summary: String
    public let packageKind: PackageKind
    public let brewToken: String
    public let companionCaskToken: String?
    public let shellInitSnippet: String?

    public init(
        id: String,
        displayName: String,
        summary: String,
        packageKind: PackageKind,
        brewToken: String,
        companionCaskToken: String? = nil,
        shellInitSnippet: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.summary = summary
        self.packageKind = packageKind
        self.brewToken = brewToken
        self.companionCaskToken = companionCaskToken
        self.shellInitSnippet = shellInitSnippet
    }
}

// MARK: - Diff Preview & Write Outcomes

public struct TextChangePreview: Sendable, Equatable {
    public let targetPath: String
    public let previousContent: String
    public let proposedContent: String
    public let unifiedDiff: String
    public let hasChanges: Bool

    public init(
        targetPath: String,
        previousContent: String,
        proposedContent: String,
        unifiedDiff: String,
        hasChanges: Bool
    ) {
        self.targetPath = targetPath
        self.previousContent = previousContent
        self.proposedContent = proposedContent
        self.unifiedDiff = unifiedDiff
        self.hasChanges = hasChanges
    }
}

public struct ShellConfigWriteResult: Sendable, Equatable {
    public let fileURL: URL
    public let backupURL: URL?
    public let renderedContent: String
    public let unifiedDiff: String
    public let changed: Bool

    public init(
        fileURL: URL,
        backupURL: URL?,
        renderedContent: String,
        unifiedDiff: String,
        changed: Bool
    ) {
        self.fileURL = fileURL
        self.backupURL = backupURL
        self.renderedContent = renderedContent
        self.unifiedDiff = unifiedDiff
        self.changed = changed
    }
}
