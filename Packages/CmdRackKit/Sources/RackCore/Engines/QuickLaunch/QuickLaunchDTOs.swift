import Foundation

// MARK: - Search & Sync Result Models

public enum QuickLaunchMatchTier: Int, Codable, Sendable, Equatable, Comparable {
    case exactAlias = 0
    case aliasPrefix = 1
    case appNamePrefix = 2
    case appNameInitials = 3
    case appNameSubstring = 4
    case appNameFuzzy = 5
    case defaultOrder = 6

    public static func < (lhs: QuickLaunchMatchTier, rhs: QuickLaunchMatchTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct QuickLaunchSearchItem: Sendable, Equatable, Identifiable {
    public var id: String { app.path }
    public let app: InstalledAppRecord
    public let matchedAlias: LaunchAlias?
    public let aliases: [LaunchAlias]
    public let matchTier: QuickLaunchMatchTier
    public let score: Int

    public init(
        app: InstalledAppRecord,
        matchedAlias: LaunchAlias?,
        aliases: [LaunchAlias],
        matchTier: QuickLaunchMatchTier,
        score: Int
    ) {
        self.app = app
        self.matchedAlias = matchedAlias
        self.aliases = aliases
        self.matchTier = matchTier
        self.score = score
    }
}

public enum AliasValidationIssue: Sendable, Equatable {
    case empty
    case invalidFormat
    case reservedCommand(String)
    case alreadyInUse(existingTargetPath: String)
}

public struct CaskAliasSyncSummary: Sendable, Equatable {
    public let created: [LaunchAlias]
    public let updated: [LaunchAlias]
    public let removed: [LaunchAlias]
    public let skippedNonAppTokens: [String]
    public let shellSynced: Bool

    public init(
        created: [LaunchAlias] = [],
        updated: [LaunchAlias] = [],
        removed: [LaunchAlias] = [],
        skippedNonAppTokens: [String] = [],
        shellSynced: Bool = false
    ) {
        self.created = created
        self.updated = updated
        self.removed = removed
        self.skippedNonAppTokens = skippedNonAppTokens
        self.shellSynced = shellSynced
    }

    public var hasChanges: Bool {
        !created.isEmpty || !updated.isEmpty || !removed.isEmpty
    }
}

// MARK: - Info.plist Safe Decodable Representation (Zero UnsafeMutablePointer)

internal struct AppBundleInfoPlist: Decodable {
    let displayName: String?
    let bundleName: String?
    let bundleIdentifier: String?
    let shortVersionString: String?
    let bundleVersion: String?

    enum CodingKeys: String, CodingKey {
        case displayName = "CFBundleDisplayName"
        case bundleName = "CFBundleName"
        case bundleIdentifier = "CFBundleIdentifier"
        case shortVersionString = "CFBundleShortVersionString"
        case bundleVersion = "CFBundleVersion"
    }
}
