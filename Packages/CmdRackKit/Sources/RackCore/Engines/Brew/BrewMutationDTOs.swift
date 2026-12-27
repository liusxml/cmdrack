public import Foundation

public enum BrewMutationAction: String, Codable, Sendable, Equatable, CaseIterable {
    case install
    case upgrade
    case uninstall
    case reinstall
    case upgradeAll = "upgrade_all"
    case upgradeVulnerable = "upgrade_vulnerable"
}

public struct BrewMaintenancePreview: Sendable, Equatable {
    public let cleanupOutput: String
    public let cleanupEntries: [String]
    public let autoremoveOutput: String
    public let autoremovePackages: [String]
    public let scrubEnabled: Bool
    public let previewedAt: Date

    public init(
        cleanupOutput: String = "",
        cleanupEntries: [String] = [],
        autoremoveOutput: String = "",
        autoremovePackages: [String] = [],
        scrubEnabled: Bool = false,
        previewedAt: Date = Date()
    ) {
        self.cleanupOutput = cleanupOutput
        self.cleanupEntries = cleanupEntries
        self.autoremoveOutput = autoremoveOutput
        self.autoremovePackages = autoremovePackages
        self.scrubEnabled = scrubEnabled
        self.previewedAt = previewedAt
    }

    public var hasActionableCleanup: Bool {
        !cleanupEntries.isEmpty || !cleanupOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var hasActionableAutoremove: Bool {
        !autoremovePackages.isEmpty
    }
}

public struct BrewPinResult: Sendable, Equatable {
    public let target: String
    public let kind: PackageKind
    public let pinned: Bool
    public let inventoryRefreshSucceeded: Bool
    public let inventoryRefreshError: RackError?

    public init(
        target: String,
        kind: PackageKind,
        pinned: Bool,
        inventoryRefreshSucceeded: Bool = true,
        inventoryRefreshError: RackError? = nil
    ) {
        self.target = target
        self.kind = kind
        self.pinned = pinned
        self.inventoryRefreshSucceeded = inventoryRefreshSucceeded
        self.inventoryRefreshError = inventoryRefreshError
    }
}

public struct BrewMaintenanceResult: Sendable, Equatable {
    public let ranCleanup: Bool
    public let ranAutoremove: Bool
    public let cleanupOutput: String
    public let autoremoveOutput: String
    public let wasCancelled: Bool
    public let durationMS: Int
    public let inventoryRefreshSucceeded: Bool
    public let inventoryRefreshError: RackError?

    public init(
        ranCleanup: Bool,
        ranAutoremove: Bool,
        cleanupOutput: String = "",
        autoremoveOutput: String = "",
        wasCancelled: Bool = false,
        durationMS: Int = 0,
        inventoryRefreshSucceeded: Bool = true,
        inventoryRefreshError: RackError? = nil
    ) {
        self.ranCleanup = ranCleanup
        self.ranAutoremove = ranAutoremove
        self.cleanupOutput = cleanupOutput
        self.autoremoveOutput = autoremoveOutput
        self.wasCancelled = wasCancelled
        self.durationMS = durationMS
        self.inventoryRefreshSucceeded = inventoryRefreshSucceeded
        self.inventoryRefreshError = inventoryRefreshError
    }
}

public struct BrewMutationPlan: Sendable, Equatable {
    public let action: BrewMutationAction
    public let kind: PackageKind
    public let target: String
    public let arguments: [String]
    public let dryRunOutput: String
    public let affectedPackages: [String]
    public let requiresElevation: Bool
    public let elevationReasons: [String]
    public let guardrailClassification: OwnershipClassification?
    public let guardrailBypassed: Bool
    public let adoptExistingApp: Bool
    public let skippedSelfUpgradeCommand: String?
    public let plannedAt: Date

    public init(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        arguments: [String],
        dryRunOutput: String = "",
        affectedPackages: [String] = [],
        requiresElevation: Bool = false,
        elevationReasons: [String] = [],
        guardrailClassification: OwnershipClassification? = nil,
        guardrailBypassed: Bool = false,
        adoptExistingApp: Bool = false,
        skippedSelfUpgradeCommand: String? = nil,
        plannedAt: Date = Date()
    ) {
        self.action = action
        self.kind = kind
        self.target = target
        self.arguments = arguments
        self.dryRunOutput = dryRunOutput
        self.affectedPackages = affectedPackages
        self.requiresElevation = requiresElevation
        self.elevationReasons = elevationReasons
        self.guardrailClassification = guardrailClassification
        self.guardrailBypassed = guardrailBypassed
        self.adoptExistingApp = adoptExistingApp
        self.skippedSelfUpgradeCommand = skippedSelfUpgradeCommand
        self.plannedAt = plannedAt
    }

    public var shouldRedirectToVfox: Bool {
        guardrailClassification?.shouldRedirectToVfox == true && !guardrailBypassed
    }
}

public struct BrewMutationExecutionResult: Sendable, Equatable {
    public let plan: BrewMutationPlan
    public let exitCode: Int32
    public let usedInteractiveRunner: Bool
    public let wasCancelled: Bool
    public let durationMS: Int
    public let caskInventoryEvent: CaskInventoryChanged?
    public let refreshedInventoryCount: Int
    public let inventoryRefreshSucceeded: Bool
    public let inventoryRefreshError: RackError?

    public init(
        plan: BrewMutationPlan,
        exitCode: Int32,
        usedInteractiveRunner: Bool,
        wasCancelled: Bool,
        durationMS: Int,
        caskInventoryEvent: CaskInventoryChanged? = nil,
        refreshedInventoryCount: Int = 0,
        inventoryRefreshSucceeded: Bool = true,
        inventoryRefreshError: RackError? = nil
    ) {
        self.plan = plan
        self.exitCode = exitCode
        self.usedInteractiveRunner = usedInteractiveRunner
        self.wasCancelled = wasCancelled
        self.durationMS = durationMS
        self.caskInventoryEvent = caskInventoryEvent
        self.refreshedInventoryCount = refreshedInventoryCount
        self.inventoryRefreshSucceeded = inventoryRefreshSucceeded
        self.inventoryRefreshError = inventoryRefreshError
    }
}

/// Non-proxy recommended and advanced Homebrew `brew.env` settings.
public struct BrewEnvironmentSettings: Codable, Sendable, Equatable {
    // Recommended settings
    public var noEnvHints: Bool
    public var cleanupMaxAgeDays: Int?
    public var autoUpdateSeconds: Int?
    // Advanced settings
    public var noAsk: Bool
    public var noAutoUpdate: Bool
    public var downloadConcurrency: String?
    public var apiDomain: String?
    // Unmanaged non-proxy entries preserved read-only
    public var additionalNonProxyEntries: [String: String]

    public init(
        noEnvHints: Bool = false,
        cleanupMaxAgeDays: Int? = nil,
        autoUpdateSeconds: Int? = nil,
        noAsk: Bool = false,
        noAutoUpdate: Bool = false,
        downloadConcurrency: String? = nil,
        apiDomain: String? = nil,
        additionalNonProxyEntries: [String: String] = [:]
    ) {
        self.noEnvHints = noEnvHints
        self.cleanupMaxAgeDays = cleanupMaxAgeDays
        self.autoUpdateSeconds = autoUpdateSeconds
        self.noAsk = noAsk
        self.noAutoUpdate = noAutoUpdate
        self.downloadConcurrency = downloadConcurrency
        self.apiDomain = apiDomain
        self.additionalNonProxyEntries = additionalNonProxyEntries
    }

    public static let recommendedDefaults = BrewEnvironmentSettings(
        noEnvHints: true,
        cleanupMaxAgeDays: 14,
        autoUpdateSeconds: 86_400
    )
}
