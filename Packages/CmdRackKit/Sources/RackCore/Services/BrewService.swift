public import Foundation

// MARK: - BrewService Models

public enum BrewCatalogSyncOutcome: String, Codable, Sendable, Equatable {
    case updated
    case notModified = "not_modified"
    case skippedCooldown = "skipped_cooldown"
}

public struct BrewCatalogSourceSyncResult: Codable, Sendable, Equatable {
    public let source: SyncSource
    public let endpointURL: String
    public let outcome: BrewCatalogSyncOutcome
    public let recordCount: Int
    public let etag: String?
    public let durationMS: Int

    public init(
        source: SyncSource,
        endpointURL: String,
        outcome: BrewCatalogSyncOutcome,
        recordCount: Int,
        etag: String? = nil,
        durationMS: Int
    ) {
        self.source = source
        self.endpointURL = endpointURL
        self.outcome = outcome
        self.recordCount = recordCount
        self.etag = etag
        self.durationMS = durationMS
    }
}

public struct BrewCatalogSyncReport: Codable, Sendable, Equatable {
    public let apiDomain: String
    public let cask: BrewCatalogSourceSyncResult
    public let formula: BrewCatalogSourceSyncResult
    public let durationMS: Int

    public init(
        apiDomain: String,
        cask: BrewCatalogSourceSyncResult,
        formula: BrewCatalogSourceSyncResult,
        durationMS: Int
    ) {
        self.apiDomain = apiDomain
        self.cask = cask
        self.formula = formula
        self.durationMS = durationMS
    }
}

public struct BrewPackageDetail: Codable, Sendable, Equatable {
    public let kind: PackageKind
    public let token: String
    public let fullName: String
    public let displayName: String
    public let desc: String
    public let homepage: String
    public let version: String
    public let tap: String
    public let installedVersions: [String]
    public let outdated: Bool
    public let dependencies: [String]
    public let caveats: String?
    public let appPaths: [String]
    public let hasPkgArtifact: Bool
    public let requiresElevation: Bool
    public let deprecated: Bool
    public let disabled: Bool

    public init(
        kind: PackageKind,
        token: String,
        fullName: String,
        displayName: String,
        desc: String = "",
        homepage: String = "",
        version: String = "",
        tap: String,
        installedVersions: [String] = [],
        outdated: Bool = false,
        dependencies: [String] = [],
        caveats: String? = nil,
        appPaths: [String] = [],
        hasPkgArtifact: Bool = false,
        requiresElevation: Bool = false,
        deprecated: Bool = false,
        disabled: Bool = false
    ) {
        self.kind = kind
        self.token = token
        self.fullName = fullName
        self.displayName = displayName
        self.desc = desc
        self.homepage = homepage
        self.version = version
        self.tap = tap
        self.installedVersions = installedVersions
        self.outdated = outdated
        self.dependencies = dependencies
        self.caveats = caveats
        self.appPaths = appPaths
        self.hasPkgArtifact = hasPkgArtifact
        self.requiresElevation = requiresElevation
        self.deprecated = deprecated
        self.disabled = disabled
    }
}

public struct BrewOutdatedFormula: Codable, Sendable, Equatable {
    public let name: String
    public let installedVersions: [String]
    public let currentVersion: String
    public let pinned: Bool
    public let pinnedVersion: String?

    public enum CodingKeys: String, CodingKey {
        case name
        case installedVersions = "installed_versions"
        case currentVersion = "current_version"
        case pinned
        case pinnedVersion = "pinned_version"
    }

    public init(
        name: String,
        installedVersions: [String],
        currentVersion: String,
        pinned: Bool = false,
        pinnedVersion: String? = nil
    ) {
        self.name = name
        self.installedVersions = installedVersions
        self.currentVersion = currentVersion
        self.pinned = pinned
        self.pinnedVersion = pinnedVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.installedVersions = try container.decodeIfPresent([String].self, forKey: .installedVersions) ?? []
        self.currentVersion = try container.decodeIfPresent(String.self, forKey: .currentVersion) ?? ""
        self.pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        self.pinnedVersion = try container.decodeIfPresent(String.self, forKey: .pinnedVersion)
    }
}

public struct BrewOutdatedCask: Codable, Sendable, Equatable {
    public let name: String
    public let installedVersions: [String]
    public let currentVersion: String

    public enum CodingKeys: String, CodingKey {
        case name
        case installedVersions = "installed_versions"
        case currentVersion = "current_version"
    }

    public init(name: String, installedVersions: [String], currentVersion: String) {
        self.name = name
        self.installedVersions = installedVersions
        self.currentVersion = currentVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        if let array = try? container.decode([String].self, forKey: .installedVersions) {
            self.installedVersions = array
        } else if let single = try? container.decode(String.self, forKey: .installedVersions) {
            self.installedVersions = [single]
        } else {
            self.installedVersions = []
        }
        self.currentVersion = try container.decodeIfPresent(String.self, forKey: .currentVersion) ?? ""
    }
}

public struct BrewOutdatedSummary: Codable, Sendable, Equatable {
    public let formulae: [BrewOutdatedFormula]
    public let casks: [BrewOutdatedCask]

    public init(formulae: [BrewOutdatedFormula] = [], casks: [BrewOutdatedCask] = []) {
        self.formulae = formulae
        self.casks = casks
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formulae = try container.decodeIfPresent([BrewOutdatedFormula].self, forKey: .formulae) ?? []
        self.casks = try container.decodeIfPresent([BrewOutdatedCask].self, forKey: .casks) ?? []
    }

    public var totalCount: Int {
        formulae.count + casks.count
    }
}

public struct BrewVulnerabilityEntry: Codable, Sendable, Equatable {
    public let id: String
    public let severity: String
    public let summary: String?
    public let aliases: [String]
    public let fixedVersions: [String]

    public enum CodingKeys: String, CodingKey {
        case id
        case severity
        case summary
        case aliases
        case fixedVersions = "fixed_versions"
    }

    public init(
        id: String,
        severity: String,
        summary: String? = nil,
        aliases: [String] = [],
        fixedVersions: [String] = []
    ) {
        self.id = id
        self.severity = severity
        self.summary = summary
        self.aliases = aliases
        self.fixedVersions = fixedVersions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.severity = try container.decodeIfPresent(String.self, forKey: .severity) ?? "UNKNOWN"
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary)
        self.aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        self.fixedVersions = try container.decodeIfPresent([String].self, forKey: .fixedVersions) ?? []
    }

    public var hasFixAvailable: Bool {
        !fixedVersions.isEmpty
    }

    public var isHighOrCritical: Bool {
        let upper = severity.uppercased()
        return upper == "HIGH" || upper == "CRITICAL"
    }
}

public struct BrewVulnerabilityFinding: Codable, Sendable, Equatable {
    public let formula: String
    public let version: String
    public let tag: String?
    public let repoURL: String?
    public let vulnerabilities: [BrewVulnerabilityEntry]
    public let patched: [String]

    public enum CodingKeys: String, CodingKey {
        case formula
        case version
        case tag
        case repoURL = "repo_url"
        case vulnerabilities
        case patched
    }

    public init(
        formula: String,
        version: String,
        tag: String? = nil,
        repoURL: String? = nil,
        vulnerabilities: [BrewVulnerabilityEntry] = [],
        patched: [String] = []
    ) {
        self.formula = formula
        self.version = version
        self.tag = tag
        self.repoURL = repoURL
        self.vulnerabilities = vulnerabilities
        self.patched = patched
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formula = try container.decode(String.self, forKey: .formula)
        self.version = try container.decodeIfPresent(String.self, forKey: .version) ?? ""
        self.tag = try container.decodeIfPresent(String.self, forKey: .tag)
        self.repoURL = try container.decodeIfPresent(String.self, forKey: .repoURL)
        self.vulnerabilities =
            try container.decodeIfPresent([BrewVulnerabilityEntry].self, forKey: .vulnerabilities) ?? []
        self.patched = try container.decodeIfPresent([String].self, forKey: .patched) ?? []
    }
}

public struct BrewVulnsReport: Codable, Sendable, Equatable {
    public let findings: [BrewVulnerabilityFinding]
    public let checked: Int
    public let complete: Bool
    public let outdatedWithoutSBOM: [String]
    public let skippedFormulae: [String]
    public let unscannedFormulae: [String]
    public let updatedAt: Date

    public enum CodingKeys: String, CodingKey {
        case findings
        case checked
        case complete
        case outdatedWithoutSBOM = "outdated_without_sbom"
        case skippedFormulae = "skipped_formulae"
        case unscannedFormulae = "unscanned_formulae"
        case updatedAt = "updated_at"
    }

    public init(
        findings: [BrewVulnerabilityFinding] = [],
        checked: Int = 0,
        complete: Bool = true,
        outdatedWithoutSBOM: [String] = [],
        skippedFormulae: [String] = [],
        unscannedFormulae: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.findings = findings
        self.checked = checked
        self.complete = complete
        self.outdatedWithoutSBOM = outdatedWithoutSBOM
        self.skippedFormulae = skippedFormulae
        self.unscannedFormulae = unscannedFormulae
        self.updatedAt = updatedAt
    }

    public var ok: Bool {
        findings.isEmpty
    }

    public var highSeverityFixableCount: Int {
        findings.reduce(into: 0) { count, finding in
            count += finding.vulnerabilities.filter { $0.isHighOrCritical && $0.hasFixAvailable }.count
        }
    }
}

public struct BrewDoctorRemediation: Codable, Sendable, Equatable {
    public let commands: [String]
    public let text: String

    public init(commands: [String] = [], text: String = "") {
        self.commands = commands
        self.text = text
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.commands = try container.decodeIfPresent([String].self, forKey: .commands) ?? []
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
    }
}

public struct BrewDoctorFinding: Codable, Sendable, Equatable {
    public let text: String
    public let tier: Int
    public let affects: [String]
    public let links: [String]
    public let remediation: BrewDoctorRemediation?

    public init(
        text: String,
        tier: Int = 1,
        affects: [String] = [],
        links: [String] = [],
        remediation: BrewDoctorRemediation? = nil
    ) {
        self.text = text
        self.tier = tier
        self.affects = affects
        self.links = links
        self.remediation = remediation
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.tier = try container.decodeIfPresent(Int.self, forKey: .tier) ?? 1
        self.affects = try container.decodeIfPresent([String].self, forKey: .affects) ?? []
        self.links = try container.decodeIfPresent([String].self, forKey: .links) ?? []
        self.remediation = try container.decodeIfPresent(BrewDoctorRemediation.self, forKey: .remediation)
    }
}

public struct BrewDoctorReport: Codable, Sendable, Equatable {
    public let ok: Bool
    public let tier: Int
    public let findings: [BrewDoctorFinding]
    public let usedPlainTextFallback: Bool
    public let updatedAt: Date

    public init(
        ok: Bool,
        tier: Int = 1,
        findings: [BrewDoctorFinding] = [],
        usedPlainTextFallback: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.ok = ok
        self.tier = tier
        self.findings = findings
        self.usedPlainTextFallback = usedPlainTextFallback
        self.updatedAt = updatedAt
    }
}

public enum BrewMutationAction: String, Codable, Sendable, Equatable, CaseIterable {
    case install
    case upgrade
    case uninstall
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

    public init(
        plan: BrewMutationPlan,
        exitCode: Int32,
        usedInteractiveRunner: Bool,
        wasCancelled: Bool,
        durationMS: Int,
        caskInventoryEvent: CaskInventoryChanged? = nil,
        refreshedInventoryCount: Int = 0
    ) {
        self.plan = plan
        self.exitCode = exitCode
        self.usedInteractiveRunner = usedInteractiveRunner
        self.wasCancelled = wasCancelled
        self.durationMS = durationMS
        self.caskInventoryEvent = caskInventoryEvent
        self.refreshedInventoryCount = refreshedInventoryCount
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

// MARK: - BrewService

/// Headless Homebrew 7.x domain service providing serial streaming HTTP catalog ingestion,
/// non-blocking local FTS5 search, installed inventory & diagnostic SWR caching, two-stage
/// `--dry-run` planning/execution with `RuntimeGuardrail` & elevation pre-detection, and
/// non-proxy `brew.env` setting management.
public struct BrewService: Sendable {
    public static let defaultAPIDomain = "https://formulae.brew.sh/api"
    public static let streamReadChunkSize = 65_536
    public static let defaultBatchSize = CatalogStore.defaultBatchSize
    public static let standardCommandTimeout: Duration = .seconds(60)
    public static let mutationCommandTimeout: Duration = .seconds(300)

    public static let managedSettingKeyOrder: [String] = [
        "HOMEBREW_NO_ENV_HINTS",
        "HOMEBREW_CLEANUP_MAX_AGE_DAYS",
        "HOMEBREW_AUTO_UPDATE_SECS",
        "HOMEBREW_NO_ASK",
        "HOMEBREW_NO_AUTO_UPDATE",
        "HOMEBREW_DOWNLOAD_CONCURRENCY",
        "HOMEBREW_API_DOMAIN",
    ]

    private static let forbiddenProxyKeysLowercased: Set<String> = [
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "no_proxy",
        "ftp_proxy",
    ]

    public let paths: AppPaths
    private let commandRunner: any CommandRunning
    private let httpFetcher: any HTTPFetching
    private let catalogStore: CatalogStore
    private let stateStore: StateStore?
    private let proxySyncService: ProxySyncService?
    private let runtimeGuardrail: RuntimeGuardrail
    private let engineCoordinator: EngineCoordinator
    private let eventBus: RackEventBus
    private let writabilityChecker: @Sendable (URL) -> Bool
    private let nowProvider: @Sendable () -> Date

    public init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        httpFetcher: any HTTPFetching,
        catalogStore: CatalogStore,
        stateStore: StateStore? = nil,
        proxySyncService: ProxySyncService? = nil,
        runtimeGuardrail: RuntimeGuardrail? = nil,
        engineCoordinator: EngineCoordinator = EngineCoordinator(),
        eventBus: RackEventBus? = nil,
        writabilityChecker: (@Sendable (URL) -> Bool)? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.commandRunner = commandRunner
        self.httpFetcher = httpFetcher
        self.catalogStore = catalogStore
        self.stateStore = stateStore
        self.proxySyncService = proxySyncService
        self.runtimeGuardrail = runtimeGuardrail ?? RuntimeGuardrail(catalogStore: catalogStore)
        self.engineCoordinator = engineCoordinator
        self.eventBus = eventBus ?? engineCoordinator.eventBus
        self.writabilityChecker = writabilityChecker ?? Self.defaultIsDirectoryWritable(_:)
        self.nowProvider = nowProvider
    }

    // MARK: - API Domain Resolution

    /// Resolves the effective `HOMEBREW_API_DOMAIN` checking `override`, process environment,
    /// authoritative `brew.env`, and finally `https://formulae.brew.sh/api`.
    public func resolvedAPIDomain(override: String? = nil) -> String {
        if let candidate = Self.normalizedAPIDomain(override) {
            return candidate
        }
        if let envCandidate = Self.normalizedAPIDomain(paths.environment["HOMEBREW_API_DOMAIN"]) {
            return envCandidate
        }
        if let brewEnvEntries = try? BrewEnvPatcher.readEntries(from: paths.authoritativeBrewEnvURL),
            let fileCandidate = Self.normalizedAPIDomain(brewEnvEntries["HOMEBREW_API_DOMAIN"])
        {
            return fileCandidate
        }
        return Self.defaultAPIDomain
    }

    // MARK: - Serial Streaming Catalog Sync

    /// Serially downloads and streams `cask.json` followed by `formula.json` into `CatalogStore`
    /// using an incremental top-level JSON array byte framer (`65_536`-byte reads, `200`-record batches),
    /// domain-bound `ETag`/`If-None-Match` (`304 Not Modified`), and `StateStore.brewCatalogCooldownSeconds()`.
    @discardableResult
    public func syncCatalog(
        force: Bool = false,
        apiDomainOverride: String? = nil,
        proxyConfig: ProxyConfig? = nil,
        batchSize: Int = BrewService.defaultBatchSize,
        chunkSize: Int = BrewService.streamReadChunkSize
    ) async throws(RackError) -> BrewCatalogSyncReport {
        let totalClock = ContinuousClock()
        let totalStart = totalClock.now
        let domain = resolvedAPIDomain(override: apiDomainOverride)
        let resolvedProxy = try resolveProxyConfig(explicit: proxyConfig)

        // Strict serial ingestion: `cask.json` first, then `formula.json`.
        let caskResult = try await syncCatalogSource(
            kind: .cask,
            source: .brewCask,
            filename: "cask.json",
            apiDomain: domain,
            force: force,
            proxyConfig: resolvedProxy,
            batchSize: max(1, batchSize),
            chunkSize: max(1, chunkSize)
        )
        let formulaResult = try await syncCatalogSource(
            kind: .formula,
            source: .brewFormula,
            filename: "formula.json",
            apiDomain: domain,
            force: force,
            proxyConfig: resolvedProxy,
            batchSize: max(1, batchSize),
            chunkSize: max(1, chunkSize)
        )

        let totalDurationMS = Self.milliseconds(from: totalStart.duration(to: totalClock.now))
        return BrewCatalogSyncReport(
            apiDomain: domain,
            cask: caskResult,
            formula: formulaResult,
            durationMS: totalDurationMS
        )
    }

    // MARK: - Non-Blocking Local Search & Detail

    /// Delegates directly to `CatalogStore.search(...)`; strictly non-blocking and never invokes `brew`.
    public func search(
        query: String,
        kind: PackageKind? = nil,
        limit: Int = 20
    ) throws(RackError) -> [BrewSearchResult] {
        try catalogStore.search(query: query, kind: kind, limit: limit)
    }

    /// Queries live `brew info --json=v2` detail for a single formula or cask.
    public func detail(token: String, kind: PackageKind? = nil) async throws(RackError) -> BrewPackageDetail {
        try Self.validatePackageTarget(token, action: "info")

        var arguments = ["info"]
        if let kind {
            arguments.append(kind == .cask ? "--cask" : "--formula")
        }
        arguments.append(token)
        arguments.append("--json=v2")

        let output = try await runBrewCommand(arguments: arguments)
        let payload = try Self.decodeBrewInfoPayload(from: output.stdout, source: "brew info --json=v2")

        if let kind {
            switch kind {
            case .formula:
                guard let formula = payload.formulae.first else {
                    throw .jsonDecodeFailed(
                        source: "brew info --json=v2",
                        detail: "Formula '\(token)' was not present in response."
                    )
                }
                return formula.toPackageDetail()
            case .cask:
                guard let cask = payload.casks.first else {
                    throw .jsonDecodeFailed(
                        source: "brew info --json=v2",
                        detail: "Cask '\(token)' was not present in response."
                    )
                }
                return cask.toPackageDetail(paths: paths)
            }
        }

        if let formula = payload.formulae.first {
            return formula.toPackageDetail()
        }
        if let cask = payload.casks.first {
            return cask.toPackageDetail(paths: paths)
        }
        throw .jsonDecodeFailed(
            source: "brew info --json=v2",
            detail: "Package '\(token)' was not present in response."
        )
    }

    // MARK: - Installed Inventory & Diagnostics (SWR Cached)

    /// Executes `brew info --installed --json=v2` (`32 MB` capture limit), parses installed formulae,
    /// casks, and resolved `.app` paths (respecting `paths.homebrewCaskAppDirURL`), replaces
    /// `installed_inventory`, updates `sync_state(.brewInstalled)`, and publishes `.brewInventoryChanged`.
    @discardableResult
    public func refreshInstalledInventory() async throws(RackError) -> [InstalledInventoryRecord] {
        let output = try await runBrewCommand(
            arguments: ["info", "--installed", "--json=v2"],
            outputByteLimit: CommandSpec.defaultOutputByteLimit
        )
        let payload = try Self.decodeBrewInfoPayload(from: output.stdout, source: "brew info --installed --json=v2")
        let now = nowProvider()

        var records: [InstalledInventoryRecord] = []
        records.reserveCapacity(payload.formulae.count + payload.casks.count)

        for formula in payload.formulae {
            records.append(formula.toInstalledInventoryRecord(updatedAt: now))
        }
        for cask in payload.casks {
            records.append(cask.toInstalledInventoryRecord(paths: paths, updatedAt: now))
        }

        try catalogStore.replaceInstalledInventory(records)
        try catalogStore.upsertSyncState(
            SyncStateRecord(
                source: .brewInstalled,
                endpointURL: paths.homebrewExecutableURL.path,
                etag: nil,
                lastOKAt: now,
                lastError: nil,
                durationMS: output.durationMS,
                recordCount: records.count,
                schemaFallbackUsed: false
            )
        )
        await eventBus.publish(.brewInventoryChanged(timestamp: now))
        return records
    }

    /// Queries outdated formulae and casks via `brew outdated --json=v2`.
    public func outdatedSummary(targets: [String] = []) async throws(RackError) -> BrewOutdatedSummary {
        for target in targets {
            try Self.validatePackageTarget(target, action: "outdated")
        }
        let arguments = ["outdated", "--json=v2"] + targets
        let output = try await runBrewCommand(
            arguments: arguments,
            acceptedExitCodes: [0, 1]
        )
        if output.exitCode == 1 && output.stdout.isEmpty {
            throw .commandFailed(
                command: "brew \(arguments.joined(separator: " "))",
                exitCode: output.exitCode,
                stderrSummary: Self.redactedStderrSummary(from: output)
            )
        }
        return try Self.decodeJSON(BrewOutdatedSummary.self, from: output.stdout, source: "brew outdated --json=v2")
    }

    /// Runs `brew vulns --json` (`acceptedExitCodes = [0, 1]`), stores the SWR `DiagnosticSnapshot`,
    /// and publishes `.diagnosticsUpdated(source: .brewVulns, ...)`.
    @discardableResult
    public func vulnsSummary(
        severity: String? = nil,
        fixAvailableOnly: Bool = false
    ) async throws(RackError) -> BrewVulnsReport {
        var arguments = ["vulns", "--json"]
        if let severity {
            let trimmed = severity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty {
                arguments.append("--severity=\(trimmed)")
            }
        }
        if fixAvailableOnly {
            arguments.append("--fix-available")
        }

        let output = try await runBrewCommand(
            arguments: arguments,
            acceptedExitCodes: [0, 1]
        )
        if output.exitCode == 1 && output.stdout.isEmpty {
            throw .commandFailed(
                command: "brew \(arguments.joined(separator: " "))",
                exitCode: output.exitCode,
                stderrSummary: Self.redactedStderrSummary(from: output)
            )
        }

        let rawDTO = try Self.decodeJSON(BrewVulnsWireDTO.self, from: output.stdout, source: "brew vulns --json")
        let now = nowProvider()
        let report = BrewVulnsReport(
            findings: rawDTO.findings,
            checked: rawDTO.checked,
            complete: rawDTO.complete,
            outdatedWithoutSBOM: rawDTO.outdatedWithoutSBOM,
            skippedFormulae: rawDTO.skippedFormulae,
            unscannedFormulae: rawDTO.unscannedFormulae,
            updatedAt: now
        )

        let payloadJSON = try Self.encodeJSONString(report, source: "BrewVulnsReport")
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .brewVulns,
                payloadJSON: payloadJSON,
                ok: report.ok,
                updatedAt: now
            )
        )
        await eventBus.publish(.diagnosticsUpdated(source: .brewVulns, ok: report.ok, timestamp: now))
        return report
    }

    /// Runs `brew doctor --json` (`acceptedExitCodes = [0, 1]`) with graceful plain-text `brew doctor`
    /// fallback when `--json` fails or outputs invalid JSON, persists the SWR `DiagnosticSnapshot`,
    /// and publishes `.diagnosticsUpdated(source: .brewDoctor, ...)`.
    @discardableResult
    public func doctorReport() async throws(RackError) -> BrewDoctorReport {
        let now = nowProvider()
        let report: BrewDoctorReport

        if let jsonOutput = try? await runBrewCommand(arguments: ["doctor", "--json"], acceptedExitCodes: [0, 1]),
            let parsed = try? JSONDecoder().decode(BrewDoctorWireDTO.self, from: jsonOutput.stdout)
        {
            let sanitizedFindings = parsed.findings.map { finding in
                BrewDoctorFinding(
                    text: Self.stripANSIAndRedact(finding.text),
                    tier: finding.tier,
                    affects: finding.affects,
                    links: finding.links,
                    remediation: finding.remediation.map {
                        BrewDoctorRemediation(
                            commands: $0.commands,
                            text: Self.stripANSIAndRedact($0.text)
                        )
                    }
                )
            }
            let isOK = jsonOutput.exitCode == 0 && sanitizedFindings.isEmpty
            report = BrewDoctorReport(
                ok: isOK,
                tier: parsed.tier,
                findings: sanitizedFindings,
                usedPlainTextFallback: false,
                updatedAt: now
            )
        } else {
            let plainOutput = try await runBrewCommand(arguments: ["doctor"], acceptedExitCodes: [0, 1])
            report = Self.parsePlainTextDoctorOutput(plainOutput, updatedAt: now)
        }

        let payloadJSON = try Self.encodeJSONString(report, source: "BrewDoctorReport")
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .brewDoctor,
                payloadJSON: payloadJSON,
                ok: report.ok,
                updatedAt: now
            )
        )
        await eventBus.publish(.diagnosticsUpdated(source: .brewDoctor, ok: report.ok, timestamp: now))
        return report
    }

    /// Returns the previously cached SWR `DiagnosticSnapshot` for `source`, if any.
    public func cachedDiagnosticSnapshot(for source: DiagnosticSource) throws(RackError) -> DiagnosticSnapshot? {
        try catalogStore.diagnosticSnapshot(for: source)
    }

    // MARK: - Two-Stage Mutations (Plan & Execute)

    /// Stage 1: evaluates `RuntimeGuardrail` for direct formula installations (returning a redirect
    /// recommendation unless `bypassRuntimeGuardrail == true`), pre-detects elevation needs from Cask
    /// `pkg`/`installer`/`uninstall.sudo` artifacts or non-writable `paths.homebrewPrefixURL`, and runs
    /// `brew <action> --dry-run [--cask] <target>`.
    public func plan(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        bypassRuntimeGuardrail: Bool = false
    ) async throws(RackError) -> BrewMutationPlan {
        try Self.validatePackageTarget(target, action: action.rawValue)

        let now = nowProvider()
        let baseArguments = Self.mutationArguments(action: action, kind: kind, target: target, dryRun: false)

        var guardrailClassification: OwnershipClassification?
        if kind == .formula && action == .install {
            let classification = try runtimeGuardrail.classify(formulaToken: target, isDirectUserRequest: true)
            guardrailClassification = classification
            if classification.shouldRedirectToVfox && !bypassRuntimeGuardrail {
                return BrewMutationPlan(
                    action: action,
                    kind: kind,
                    target: target,
                    arguments: baseArguments,
                    dryRunOutput: "",
                    affectedPackages: [],
                    requiresElevation: false,
                    elevationReasons: [],
                    guardrailClassification: classification,
                    guardrailBypassed: false,
                    plannedAt: now
                )
            }
        }

        var elevationReasons: [String] = []
        if !writabilityChecker(paths.homebrewPrefixURL) {
            elevationReasons.append("brew_prefix_not_writable")
        }

        if kind == .cask {
            let caskElevation = await detectCaskElevationReasons(token: target)
            for reason in caskElevation where !elevationReasons.contains(reason) {
                elevationReasons.append(reason)
            }
        }

        let dryRunArguments = Self.mutationArguments(action: action, kind: kind, target: target, dryRun: true)
        let dryRunOutput = try await runBrewCommand(arguments: dryRunArguments)
        let combinedDryRun = Self.combineDryRunText(
            stdout: dryRunOutput.stdoutString, stderr: dryRunOutput.stderrString)
        let affectedPackages = Self.parseDryRunAffectedPackages(from: combinedDryRun, fallbackTarget: target)

        return BrewMutationPlan(
            action: action,
            kind: kind,
            target: target,
            arguments: baseArguments,
            dryRunOutput: combinedDryRun,
            affectedPackages: affectedPackages,
            requiresElevation: !elevationReasons.isEmpty,
            elevationReasons: elevationReasons,
            guardrailClassification: guardrailClassification,
            guardrailBypassed: guardrailClassification?.shouldRedirectToVfox == true && bypassRuntimeGuardrail,
            plannedAt: now
        )
    }

    /// Stage 2: executes a planned Homebrew mutation serially via `EngineCoordinator.runExclusive(engine: .brew)`,
    /// injecting `HOMEBREW_NO_ASK=1` and runtime proxy environment from `ProxySyncService`, routing
    /// elevation-required operations to `interactiveRunner` (or throwing `RackError.sudoRequired`),
    /// refreshing installed inventory, and broadcasting `.caskInventoryChanged` / `.brewInventoryChanged`.
    @discardableResult
    public func execute(
        plan: BrewMutationPlan,
        interactiveRunner: (any InteractiveCommandRunning)? = nil,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> BrewMutationExecutionResult {
        if plan.shouldRedirectToVfox {
            let suggested = plan.guardrailClassification?.vfoxPlugin ?? "vfox"
            throw .commandFailed(
                command: "brew \(plan.arguments.joined(separator: " "))",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary:
                    "Blocked by runtime guardrail: install via vfox plugin '\(suggested)' or bypass explicitly."
            )
        }

        if plan.requiresElevation && interactiveRunner == nil {
            throw .sudoRequired(package: plan.target)
        }

        let taskTitle = "brew \(plan.action.rawValue) \(plan.target)"
        return try await engineCoordinator.runExclusive(
            engine: .brew,
            title: taskTitle,
            target: plan.target,
            requiresElevation: plan.requiresElevation
        ) { _ throws(RackError) in
            var env = try self.runtimeProxyEnvironment()
            env["HOMEBREW_NO_ASK"] = "1"

            let preCasks: [String: String] =
                if plan.kind == .cask {
                    Dictionary(
                        uniqueKeysWithValues: (try? self.catalogStore.listInstalledInventory(kind: .cask))?
                            .map { ($0.token, $0.installedVersion) } ?? []
                    )
                } else {
                    [:]
                }

            let exitCode: Int32
            let usedInteractiveRunner: Bool
            let wasCancelled: Bool
            let durationMS: Int

            if let interactiveRunner {
                usedInteractiveRunner = true
                let spec = InteractiveCommandSpec(
                    engine: .brew,
                    taskTitle: taskTitle,
                    executablePath: self.paths.homebrewExecutableURL.path,
                    arguments: plan.arguments,
                    environmentAdditions: env,
                    environmentRemovals: self.proxyEnvironmentRemovals,
                    workingDirectory: self.paths.homeDirectoryURL.path,
                    requiresElevationHint: plan.requiresElevation
                )
                let result = try await interactiveRunner.run(spec, onEvent: onInteractiveEvent)
                exitCode = result.exitCode
                wasCancelled = result.wasCancelled
                durationMS = result.durationMS
                if !wasCancelled && exitCode != 0 {
                    throw .commandFailed(
                        command: "brew \(plan.arguments.joined(separator: " "))",
                        exitCode: exitCode,
                        stderrSummary: "Interactive Homebrew task exited with status \(exitCode)."
                    )
                }
            } else {
                usedInteractiveRunner = false
                wasCancelled = false
                let output = try await self.runBrewCommand(
                    arguments: plan.arguments,
                    extraEnvironment: env,
                    timeout: Self.mutationCommandTimeout
                )
                exitCode = output.exitCode
                durationMS = output.durationMS
            }

            if wasCancelled {
                return BrewMutationExecutionResult(
                    plan: plan,
                    exitCode: exitCode,
                    usedInteractiveRunner: usedInteractiveRunner,
                    wasCancelled: true,
                    durationMS: durationMS,
                    caskInventoryEvent: nil,
                    refreshedInventoryCount: 0
                )
            }

            let refreshed = try await self.refreshInstalledInventory()
            var caskEvent: CaskInventoryChanged?
            if plan.kind == .cask {
                let postCasks = Dictionary(
                    uniqueKeysWithValues:
                        refreshed
                        .filter { $0.kind == .cask }
                        .map { ($0.token, $0.installedVersion) }
                )
                let computed = Self.buildCaskInventoryEvent(
                    plan: plan,
                    before: preCasks,
                    after: postCasks,
                    timestamp: self.nowProvider()
                )
                caskEvent = computed
                await self.eventBus.publish(.caskInventoryChanged(computed))
            }

            return BrewMutationExecutionResult(
                plan: plan,
                exitCode: exitCode,
                usedInteractiveRunner: usedInteractiveRunner,
                wasCancelled: false,
                durationMS: durationMS,
                caskInventoryEvent: caskEvent,
                refreshedInventoryCount: refreshed.count
            )
        }
    }

    // MARK: - Non-Proxy brew.env Settings

    /// Reads non-proxy recommended and advanced settings directly from the authoritative `brew.env`.
    public func readBrewEnvSettings() throws(RackError) -> BrewEnvironmentSettings {
        let entries = try BrewEnvPatcher.readEntries(from: paths.authoritativeBrewEnvURL)
        var additional: [String: String] = [:]
        let knownManaged = Set(Self.managedSettingKeyOrder)

        for (key, value) in entries {
            if Self.isProxyKey(key) || knownManaged.contains(key) {
                continue
            }
            additional[key] = value
        }

        return BrewEnvironmentSettings(
            noEnvHints: Self.isTruthyBrewFlag(entries["HOMEBREW_NO_ENV_HINTS"]),
            cleanupMaxAgeDays: entries["HOMEBREW_CLEANUP_MAX_AGE_DAYS"].flatMap { Int($0) },
            autoUpdateSeconds: entries["HOMEBREW_AUTO_UPDATE_SECS"].flatMap { Int($0) },
            noAsk: Self.isTruthyBrewFlag(entries["HOMEBREW_NO_ASK"]),
            noAutoUpdate: Self.isTruthyBrewFlag(entries["HOMEBREW_NO_AUTO_UPDATE"]),
            downloadConcurrency: Self.nonEmptyTrimmed(entries["HOMEBREW_DOWNLOAD_CONCURRENCY"]),
            apiDomain: Self.nonEmptyTrimmed(entries["HOMEBREW_API_DOMAIN"]),
            additionalNonProxyEntries: additional
        )
    }

    /// Applies typed non-proxy recommended & advanced settings to the authoritative `brew.env`
    /// via `BrewEnvPatcher.apply`, deleting disabled `:set` flags cleanly rather than writing empty values.
    @discardableResult
    public func applyBrewEnvSettings(_ settings: BrewEnvironmentSettings) throws(RackError) -> BrewEnvPatchResult {
        var updates: [String: String?] = [
            "HOMEBREW_NO_ENV_HINTS": settings.noEnvHints ? "1" : nil,
            "HOMEBREW_CLEANUP_MAX_AGE_DAYS": settings.cleanupMaxAgeDays.map { String(max(0, $0)) },
            "HOMEBREW_AUTO_UPDATE_SECS": settings.autoUpdateSeconds.map { String(max(0, $0)) },
            "HOMEBREW_NO_ASK": settings.noAsk ? "1" : nil,
            "HOMEBREW_NO_AUTO_UPDATE": settings.noAutoUpdate ? "1" : nil,
            "HOMEBREW_DOWNLOAD_CONCURRENCY": Self.nonEmptyTrimmed(settings.downloadConcurrency),
            "HOMEBREW_API_DOMAIN": Self.nonEmptyTrimmed(settings.apiDomain),
        ]
        for (key, value) in settings.additionalNonProxyEntries {
            updates[key] = Self.nonEmptyTrimmed(value)
        }
        return try updateBrewEnvSettings(updates)
    }

    /// Surgically patches arbitrary non-proxy keys in `paths.authoritativeBrewEnvURL` via `BrewEnvPatcher.apply`.
    /// Explicitly rejects proxy keys (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`, `ftp_proxy`)
    /// so `ProxySyncService` remains the sole owner of proxy configuration.
    @discardableResult
    public func updateBrewEnvSettings(_ updates: [String: String?]) throws(RackError) -> BrewEnvPatchResult {
        for key in updates.keys {
            if Self.isProxyKey(key) {
                throw .forbiddenEnvVarOverwrite(name: key)
            }
            guard Self.isValidEnvIdentifier(key) else {
                throw .invalidEnvVarName(name: key)
            }
        }
        return try BrewEnvPatcher.apply(
            updates: updates,
            keyOrder: Self.managedSettingKeyOrder,
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            createIfMissing: true,
            now: nowProvider()
        )
    }

    // MARK: - Streaming JSON Array Framing (Internal for Direct Unit Testing)

    /// Streams top-level JSON objects from a UTF-8 JSON array file by reading `chunkSize`-byte chunks
    /// via `FileHandle.read(upToCount:)`, emitting each object's exact UTF-8 `Data` slice without
    /// ever loading or decoding the full array into memory.
    internal static func streamTopLevelJSONObjects(
        from fileURL: URL,
        source: String,
        chunkSize: Int = BrewService.streamReadChunkSize,
        onObject: (Data) throws -> Void
    ) throws(RackError) {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }
        defer { try? handle.close() }

        enum FramerState {
            case beforeArray
            case expectElementOrEnd
            case expectCommaOrEnd
            case expectElement
            case inObject
            case afterArray
        }

        let effectiveChunkSize = max(1, chunkSize)
        var state: FramerState = .beforeArray
        var isFirstChunk = true
        var braceDepth = 0
        var inString = false
        var escaping = false
        var currentObjectBytes: [UInt8] = []
        currentObjectBytes.reserveCapacity(4096)

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: effectiveChunkSize)
            } catch {
                throw .ioError(path: fileURL.path, detail: error.localizedDescription)
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }

            let bytes = [UInt8](chunk)
            var index = 0

            if isFirstChunk {
                isFirstChunk = false
                if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
                    index = 3
                }
            }

            var objectSliceStart: Int? = (state == .inObject) ? index : nil

            while index < bytes.count {
                let byte = bytes[index]
                switch state {
                case .beforeArray:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x5B {  // '['
                        state = .expectElementOrEnd
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(source: source, detail: "Expected '[' at start of JSON array.")
                    }

                case .expectElementOrEnd:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x5D {  // ']'
                        state = .afterArray
                        index += 1
                    } else if byte == 0x7B {  // '{'
                        state = .inObject
                        braceDepth = 1
                        inString = false
                        escaping = false
                        currentObjectBytes.removeAll(keepingCapacity: true)
                        objectSliceStart = index
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(source: source, detail: "Expected '{' or ']' inside JSON array.")
                    }

                case .expectCommaOrEnd:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x2C {  // ','
                        state = .expectElement
                        index += 1
                    } else if byte == 0x5D {  // ']'
                        state = .afterArray
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(
                            source: source,
                            detail: "Expected ',' or ']' after JSON object in array."
                        )
                    }

                case .expectElement:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x7B {  // '{'
                        state = .inObject
                        braceDepth = 1
                        inString = false
                        escaping = false
                        currentObjectBytes.removeAll(keepingCapacity: true)
                        objectSliceStart = index
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(
                            source: source,
                            detail: "Expected '{' after ',' in JSON array."
                        )
                    }

                case .inObject:
                    if inString {
                        if escaping {
                            escaping = false
                        } else if byte == 0x5C {  // '\'
                            escaping = true
                        } else if byte == 0x22 {  // '"'
                            inString = false
                        }
                    } else if byte == 0x22 {  // '"'
                        inString = true
                    } else if byte == 0x7B {  // '{'
                        braceDepth += 1
                    } else if byte == 0x7D {  // '}'
                        braceDepth -= 1
                        if braceDepth == 0 {
                            if let start = objectSliceStart {
                                currentObjectBytes.append(contentsOf: bytes[start...index])
                            }
                            objectSliceStart = nil
                            let objectData = Data(currentObjectBytes)
                            currentObjectBytes.removeAll(keepingCapacity: true)
                            do {
                                try onObject(objectData)
                            } catch let rackError as RackError {
                                throw rackError
                            } catch {
                                throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
                            }
                            state = .expectCommaOrEnd
                        }
                    }
                    index += 1

                case .afterArray:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(
                            source: source,
                            detail: "Unexpected trailing byte after closing ']' of JSON array."
                        )
                    }
                }
            }

            if state == .inObject, let start = objectSliceStart, start < bytes.count {
                currentObjectBytes.append(contentsOf: bytes[start..<bytes.count])
            }
        }

        guard state == .afterArray else {
            throw .jsonDecodeFailed(source: source, detail: "Unexpected end of stream before closing ']'.")
        }
    }

    // MARK: - Private Sync Helpers

    private func syncCatalogSource(
        kind: PackageKind,
        source: SyncSource,
        filename: String,
        apiDomain: String,
        force: Bool,
        proxyConfig: ProxyConfig?,
        batchSize: Int,
        chunkSize: Int
    ) async throws(RackError) -> BrewCatalogSourceSyncResult {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let now = nowProvider()

        let endpointString = "\(apiDomain)/\(filename)"
        guard let endpointURL = URL(string: endpointString) else {
            throw .networkError(detail: "Invalid Homebrew API URL: \(CredentialRedactor.redact(endpointString)).")
        }

        let priorSync = try catalogStore.syncState(for: source)
        let existingCount = try catalogStore.catalogCount(kind: kind)
        let sameEndpoint = priorSync?.endpointURL == endpointString

        if !force,
            sameEndpoint,
            let priorSync,
            priorSync.lastError == nil,
            let lastOKAt = priorSync.lastOKAt,
            existingCount > 0
        {
            let cooldownSeconds =
                try stateStore?.brewCatalogCooldownSeconds()
                ?? StateStore.defaultBrewCatalogCooldownSeconds
            if now.timeIntervalSince(lastOKAt) < TimeInterval(cooldownSeconds) {
                let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
                return BrewCatalogSourceSyncResult(
                    source: source,
                    endpointURL: endpointString,
                    outcome: .skippedCooldown,
                    recordCount: existingCount,
                    etag: priorSync.etag,
                    durationMS: durationMS
                )
            }
        }

        let priorETag: String? = (sameEndpoint && existingCount > 0) ? priorSync?.etag : nil
        var headers: [String: String] = ["Accept": "application/json"]
        if let priorETag, !priorETag.isEmpty {
            headers["If-None-Match"] = priorETag
        }

        let tempDirURL = paths.cachesDirURL.appendingPathComponent("catalog-sync", isDirectory: true)
        let tempFileURL = tempDirURL.appendingPathComponent(
            "\(kind.rawValue)-\(UUID().uuidString.lowercased()).json",
            isDirectory: false
        )
        defer { try? FileManager.default.removeItem(at: tempFileURL) }

        let downloadResult: HTTPDownloadResult?
        do {
            let result = try await httpFetcher.download(
                url: endpointURL,
                to: tempFileURL,
                headers: headers,
                minimumRequiredBytes: nil,
                timeoutTier: .apiMetadata,
                proxyConfig: proxyConfig,
                onProgress: nil
            )
            if result.statusCode == 304 {
                downloadResult = nil
            } else {
                downloadResult = result
            }
        } catch {
            if priorETag != nil, Self.isHTTP304Error(error) {
                downloadResult = nil
            } else {
                recordSyncFailure(
                    source: source,
                    endpointURL: endpointString,
                    priorSync: priorSync,
                    error: error,
                    durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now))
                )
                throw error
            }
        }

        guard let downloadResult else {
            let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
            try catalogStore.upsertSyncState(
                SyncStateRecord(
                    source: source,
                    endpointURL: endpointString,
                    etag: priorETag,
                    lastOKAt: now,
                    lastError: nil,
                    durationMS: durationMS,
                    recordCount: existingCount,
                    schemaFallbackUsed: false
                )
            )
            return BrewCatalogSourceSyncResult(
                source: source,
                endpointURL: endpointString,
                outcome: .notModified,
                recordCount: existingCount,
                etag: priorETag,
                durationMS: durationMS
            )
        }

        let decoder = JSONDecoder()
        let insertedCount: Int
        do {
            insertedCount = try catalogStore.replaceBrewCatalogInBatches(kind: kind, batchSize: batchSize) {
                consumeChunk in
                var batch: [BrewCatalogRecord] = []
                batch.reserveCapacity(batchSize)

                try Self.streamTopLevelJSONObjects(
                    from: downloadResult.fileURL,
                    source: filename,
                    chunkSize: chunkSize
                ) { objectData in
                    let record: BrewCatalogRecord
                    switch kind {
                    case .formula:
                        let dto = try decoder.decode(BrewFormulaCatalogDTO.self, from: objectData)
                        record = dto.toCatalogRecord()
                    case .cask:
                        let dto = try decoder.decode(BrewCaskCatalogDTO.self, from: objectData)
                        record = dto.toCatalogRecord()
                    }
                    batch.append(record)
                    if batch.count >= batchSize {
                        try consumeChunk(batch)
                        batch.removeAll(keepingCapacity: true)
                    }
                }

                if !batch.isEmpty {
                    try consumeChunk(batch)
                    batch.removeAll(keepingCapacity: true)
                }
            }
        } catch {
            recordSyncFailure(
                source: source,
                endpointURL: endpointString,
                priorSync: priorSync,
                error: error,
                durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now))
            )
            throw error
        }

        let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
        let resolvedETag = downloadResult.etag ?? priorETag
        try catalogStore.upsertSyncState(
            SyncStateRecord(
                source: source,
                endpointURL: endpointString,
                etag: resolvedETag,
                lastOKAt: now,
                lastError: nil,
                durationMS: durationMS,
                recordCount: insertedCount,
                schemaFallbackUsed: false
            )
        )
        await eventBus.publish(.catalogUpdated(source: source, recordCount: insertedCount, timestamp: now))

        return BrewCatalogSourceSyncResult(
            source: source,
            endpointURL: endpointString,
            outcome: .updated,
            recordCount: insertedCount,
            etag: resolvedETag,
            durationMS: durationMS
        )
    }

    private func recordSyncFailure(
        source: SyncSource,
        endpointURL: String,
        priorSync: SyncStateRecord?,
        error: RackError,
        durationMS: Int
    ) {
        let sameEndpoint = priorSync?.endpointURL == endpointURL
        let message = CredentialRedactor.redact(error.errorDescription ?? error.code)
        try? catalogStore.upsertSyncState(
            SyncStateRecord(
                source: source,
                endpointURL: endpointURL,
                etag: sameEndpoint ? priorSync?.etag : nil,
                lastOKAt: sameEndpoint ? priorSync?.lastOKAt : nil,
                lastError: message,
                durationMS: durationMS,
                recordCount: sameEndpoint ? (priorSync?.recordCount ?? 0) : 0,
                schemaFallbackUsed: false
            )
        )
    }

    // MARK: - Private Command & Parsing Helpers

    private func runBrewCommand(
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        acceptedExitCodes: Set<Int32> = [0],
        timeout: Duration = BrewService.standardCommandTimeout,
        outputByteLimit: Int = CommandSpec.defaultOutputByteLimit
    ) async throws(RackError) -> CommandOutput {
        var env = try runtimeProxyEnvironment()
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        let spec = CommandSpec(
            executablePath: paths.homebrewExecutableURL.path,
            arguments: arguments,
            environmentAdditions: env,
            environmentRemovals: proxyEnvironmentRemovals,
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: timeout,
            acceptedExitCodes: acceptedExitCodes,
            outputByteLimit: outputByteLimit
        )
        return try await commandRunner.run(spec)
    }

    private var proxyEnvironmentRemovals: Set<String> {
        proxySyncService == nil ? [] : ProxySyncService.managedProxyEnvironmentKeys
    }

    private func resolveProxyConfig(explicit: ProxyConfig?) throws(RackError) -> ProxyConfig? {
        if let explicit {
            return explicit
        }
        guard let proxySyncService else {
            return nil
        }
        return try proxySyncService.currentEffectiveProxyConfig()
    }

    private func runtimeProxyEnvironment() throws(RackError) -> [String: String] {
        guard let proxySyncService else {
            return [:]
        }
        let config = try proxySyncService.currentEffectiveProxyConfig()
        return proxySyncService.runtimeEnvironment(for: config)
    }

    private func detectCaskElevationReasons(token: String) async -> [String] {
        if let output = try? await runBrewCommand(arguments: ["info", "--cask", token, "--json=v2"]),
            let payload = try? Self.decodeBrewInfoPayload(from: output.stdout, source: "brew info --cask --json=v2"),
            let cask = payload.casks.first
        {
            return Self.elevationReasons(forCaskArtifacts: cask.artifacts ?? [])
        }

        if let record = try? catalogStore.catalogRecord(kind: .cask, token: token), record.hasPkgArtifact {
            return ["cask_pkg_artifact"]
        }
        return []
    }

    internal static func elevationReasons(forCaskArtifacts artifacts: [JSONValue]) -> [String] {
        var reasons: [String] = []
        for artifact in artifacts {
            guard case let .object(dict) = artifact else { continue }
            if dict["pkg"] != nil, !reasons.contains("cask_pkg_artifact") {
                reasons.append("cask_pkg_artifact")
            }
            if dict["installer"] != nil, !reasons.contains("cask_installer_artifact") {
                reasons.append("cask_installer_artifact")
            }
            if let uninstall = dict["uninstall"], containsSudoFlag(in: uninstall),
                !reasons.contains("cask_uninstall_sudo")
            {
                reasons.append("cask_uninstall_sudo")
            }
        }
        return reasons
    }

    internal static func hasPkgOrInstallerArtifact(in artifacts: [JSONValue]) -> Bool {
        artifacts.contains { artifact in
            guard case let .object(dict) = artifact else { return false }
            return dict["pkg"] != nil || dict["installer"] != nil
        }
    }

    internal static func extractCaskAppPaths(from artifacts: [JSONValue], paths: AppPaths) -> [String] {
        let appDir = paths.homebrewCaskAppDirURL
        let defaultSystemAppPrefix = AppPaths.defaultApplicationsPath + "/"
        var resolvedPaths: [String] = []

        for artifact in artifacts {
            guard case let .object(dict) = artifact,
                let appValue = dict["app"]
            else {
                continue
            }

            let siblingTarget: String? =
                if case let .string(targetString) = dict["target"] {
                    targetString
                } else {
                    nil
                }

            var sourceName: String?
            var explicitEntryTarget: String?
            if case let .array(items) = appValue {
                for item in items {
                    switch item {
                    case let .string(name) where sourceName == nil:
                        sourceName = name
                    case let .object(options):
                        if case let .string(targetOpt) = options["target"] {
                            explicitEntryTarget = targetOpt
                        }
                    default:
                        break
                    }
                }
            } else if case let .string(singleName) = appValue {
                sourceName = singleName
            }

            let resolvedPath: String?
            if let explicitEntryTarget, !explicitEntryTarget.isEmpty {
                resolvedPath = resolveAppTarget(
                    explicitEntryTarget,
                    appDir: appDir,
                    homeDir: paths.homeDirectoryURL,
                    defaultSystemAppPrefix: defaultSystemAppPrefix
                )
            } else if let siblingTarget, !siblingTarget.isEmpty {
                resolvedPath = resolveAppTarget(
                    siblingTarget,
                    appDir: appDir,
                    homeDir: paths.homeDirectoryURL,
                    defaultSystemAppPrefix: defaultSystemAppPrefix
                )
            } else if let sourceName, !sourceName.isEmpty {
                let bundleName = URL(fileURLWithPath: sourceName).lastPathComponent
                resolvedPath = appDir.appendingPathComponent(bundleName, isDirectory: true).standardizedFileURL.path
            } else {
                resolvedPath = nil
            }

            if let resolvedPath,
                resolvedPath.lowercased().hasSuffix(".app"),
                !resolvedPaths.contains(resolvedPath)
            {
                resolvedPaths.append(resolvedPath)
            }
        }

        return resolvedPaths
    }

    private static func resolveAppTarget(
        _ rawTarget: String,
        appDir: URL,
        homeDir: URL,
        defaultSystemAppPrefix: String
    ) -> String {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("~/") || trimmed == "~" {
            return AppPaths.expandTilde(trimmed, homeDirectoryURL: homeDir).path
        }
        if trimmed.hasPrefix("/") {
            if trimmed.hasPrefix(defaultSystemAppPrefix)
                && appDir.standardizedFileURL.path != AppPaths.defaultApplicationsPath
            {
                let relativeBundle = String(trimmed.dropFirst(defaultSystemAppPrefix.count))
                return appDir.appendingPathComponent(relativeBundle, isDirectory: true).standardizedFileURL.path
            }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
        return appDir.appendingPathComponent(trimmed, isDirectory: true).standardizedFileURL.path
    }

    private static func containsSudoFlag(in value: JSONValue) -> Bool {
        switch value {
        case let .object(dict):
            if case let .bool(flag) = dict["sudo"], flag {
                return true
            }
            return dict.values.contains { containsSudoFlag(in: $0) }
        case let .array(items):
            return items.contains { containsSudoFlag(in: $0) }
        case .string, .number, .bool, .null:
            return false
        }
    }

    private static func parsePlainTextDoctorOutput(_ output: CommandOutput, updatedAt: Date) -> BrewDoctorReport {
        let combined = [output.stdoutString, output.stderrString]
            .map { Self.stripANSIAndRedact($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        if output.exitCode == 0
            && (combined.isEmpty || combined.localizedCaseInsensitiveContains("your system is ready to brew"))
        {
            return BrewDoctorReport(
                ok: true,
                tier: 1,
                findings: [],
                usedPlainTextFallback: true,
                updatedAt: updatedAt
            )
        }

        var findings: [BrewDoctorFinding] = []
        let lines = combined.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var currentBlock: [String] = []

        func flushBlock() {
            let text = currentBlock.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                findings.append(BrewDoctorFinding(text: text, tier: 1))
            }
            currentBlock.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if line.hasPrefix("Warning:") {
                flushBlock()
                let remainder = String(line.dropFirst("Warning:".count)).trimmingCharacters(in: .whitespaces)
                if !remainder.isEmpty {
                    currentBlock.append(remainder)
                }
            } else if !currentBlock.isEmpty || !line.trimmingCharacters(in: .whitespaces).isEmpty {
                currentBlock.append(line)
            }
        }
        flushBlock()

        return BrewDoctorReport(
            ok: output.exitCode == 0 && findings.isEmpty,
            tier: 1,
            findings: findings,
            usedPlainTextFallback: true,
            updatedAt: updatedAt
        )
    }

    private static func mutationArguments(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        dryRun: Bool
    ) -> [String] {
        var args = [action.rawValue]
        if dryRun {
            args.append("--dry-run")
        }
        if kind == .cask {
            args.append("--cask")
        }
        args.append(target)
        return args
    }

    private static func buildCaskInventoryEvent(
        plan: BrewMutationPlan,
        before: [String: String],
        after: [String: String],
        timestamp: Date
    ) -> CaskInventoryChanged {
        let beforeKeys = Set(before.keys)
        let afterKeys = Set(after.keys)

        var installed = Array(afterKeys.subtracting(beforeKeys)).sorted()
        var uninstalled = Array(beforeKeys.subtracting(afterKeys)).sorted()
        var upgraded = afterKeys.intersection(beforeKeys)
            .filter { before[$0] != after[$0] }
            .sorted()

        if installed.isEmpty && uninstalled.isEmpty && upgraded.isEmpty {
            switch plan.action {
            case .install:
                installed = [plan.target]
            case .uninstall:
                uninstalled = [plan.target]
            case .upgrade:
                upgraded = [plan.target]
            }
        }

        return CaskInventoryChanged(
            installedTokens: installed,
            uninstalledTokens: uninstalled,
            upgradedTokens: upgraded,
            timestamp: timestamp
        )
    }

    private static func combineDryRunText(stdout: String, stderr: String) -> String {
        [stdout, stderr]
            .map { Self.stripANSIAndRedact($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func parseDryRunAffectedPackages(from text: String, fallbackTarget: String) -> [String] {
        var packages: [String] = []
        var captureNextLine = false

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("==> Would ") {
                captureNextLine = true
                continue
            }
            if line.hasPrefix("Would uninstall Cask ") {
                let token = String(line.dropFirst("Would uninstall Cask ".count))
                    .trimmingCharacters(in: .whitespaces)
                if !token.isEmpty && !packages.contains(token) {
                    packages.append(token)
                }
                captureNextLine = false
                continue
            }
            if captureNextLine {
                if line.isEmpty || line.hasPrefix("==>") {
                    captureNextLine = false
                    continue
                }
                if let firstToken = line.split(whereSeparator: \.isWhitespace).first {
                    let pkg = String(firstToken)
                    if !packages.contains(pkg) {
                        packages.append(pkg)
                    }
                }
            }
        }

        if packages.isEmpty {
            packages.append(fallbackTarget)
        }
        return packages
    }

    private static func decodeBrewInfoPayload(from data: Data, source: String) throws(RackError) -> BrewInfoWireDTO {
        try decodeJSON(BrewInfoWireDTO.self, from: data, source: source)
    }

    private static func decodeJSON<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        source: String
    ) throws(RackError) -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
        }
    }

    private static func encodeJSONString<T: Encodable>(_ value: T, source: String) throws(RackError) -> String {
        let encoder = ActionPlan.makeJSONEncoder()
        do {
            let data = try encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
        }
    }

    private static func validatePackageTarget(_ target: String, action: String) throws(RackError) {
        guard PlanOperation.isValidTarget(target) else {
            throw .commandFailed(
                command: "brew \(action)",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary:
                    "Invalid package target '\(CredentialRedactor.sanitizeUntrustedText(target, maxLength: 64))'."
            )
        }
    }

    private static func normalizedAPIDomain(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isHTTP304Error(_ error: RackError) -> Bool {
        if case let .networkError(detail) = error {
            return detail.hasPrefix("HTTP 304 ")
        }
        return false
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func isProxyKey(_ key: String) -> Bool {
        forbiddenProxyKeysLowercased.contains(key.lowercased())
    }

    private static func isValidEnvIdentifier(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        let validStart =
            (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard validStart else { return false }
        for scalar in key.unicodeScalars.dropFirst() {
            let v = scalar.value
            let valid =
                (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "_"
            if !valid {
                return false
            }
        }
        return true
    }

    private static func isTruthyBrewFlag(_ value: String?) -> Bool {
        guard let trimmed = nonEmptyTrimmed(value)?.lowercased() else { return false }
        return trimmed != "0" && trimmed != "false"
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func redactedStderrSummary(from output: CommandOutput) -> String {
        let cleaned = CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(output.stderrString),
            maxLength: 500
        )
        return cleaned.isEmpty ? "Command exited with status \(output.exitCode)." : cleaned
    }

    private static func stripANSIAndRedact(_ text: String) -> String {
        let redacted = CredentialRedactor.redact(text)
        return
            redacted
            .replacing(#/\u{1B}\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\)/#, with: "")
            .replacing(#/\u{1B}\[[0-?]*[ -/]*[@-~]/#, with: "")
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

// MARK: - Internal Wire DTOs & Safe JSONValue

internal enum JSONValue: Decodable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    init(from decoder: any Decoder) throws {
        if let container = try? decoder.container(keyedBy: DynamicCodingKey.self) {
            var dict: [String: JSONValue] = [:]
            for key in container.allKeys {
                dict[key.stringValue] = try container.decode(JSONValue.self, forKey: key)
            }
            self = .object(dict)
        } else if var unkeyed = try? decoder.unkeyedContainer() {
            var items: [JSONValue] = []
            while !unkeyed.isAtEnd {
                items.append(try unkeyed.decode(JSONValue.self))
            }
            self = .array(items)
        } else {
            let single = try decoder.singleValueContainer()
            if single.decodeNil() {
                self = .null
            } else if let boolValue = try? single.decode(Bool.self) {
                self = .bool(boolValue)
            } else if let doubleValue = try? single.decode(Double.self) {
                self = .number(doubleValue)
            } else if let stringValue = try? single.decode(String.self) {
                self = .string(stringValue)
            } else {
                throw DecodingError.dataCorruptedError(
                    in: single,
                    debugDescription: "Unsupported JSON value."
                )
            }
        }
    }

    private struct DynamicCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }
}

private struct BrewFormulaVersionsDTO: Decodable, Sendable {
    let stable: String?
    let head: String?
}

private struct BrewFormulaInstalledDTO: Decodable, Sendable {
    let version: String
}

private struct BrewFormulaCatalogDTO: Decodable, Sendable {
    let name: String
    let fullName: String?
    let tap: String?
    let oldnames: [String]?
    let aliases: [String]?
    let desc: String?
    let homepage: String?
    let versions: BrewFormulaVersionsDTO?
    let dependencies: [String]?
    let caveats: String?
    let installed: [BrewFormulaInstalledDTO]?
    let linkedKeg: String?
    let outdated: Bool?
    let deprecated: Bool?
    let disabled: Bool?

    enum CodingKeys: String, CodingKey {
        case name
        case fullName = "full_name"
        case tap
        case oldnames
        case aliases
        case desc
        case homepage
        case versions
        case dependencies
        case caveats
        case installed
        case linkedKeg = "linked_keg"
        case outdated
        case deprecated
        case disabled
    }

    func toCatalogRecord() -> BrewCatalogRecord {
        BrewCatalogRecord(
            kind: .formula,
            token: name,
            fullName: fullName ?? name,
            displayName: name,
            aliasesText: (aliases ?? []).joined(separator: " "),
            oldnamesText: (oldnames ?? []).joined(separator: " "),
            desc: desc ?? "",
            version: versions?.stable ?? versions?.head ?? "",
            tap: tap ?? "homebrew/core",
            runtimeOwner: RuntimeGuardrail.runtimeOwnerTag(forFormulaToken: name),
            hasPkgArtifact: false,
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }

    func toInstalledInventoryRecord(updatedAt: Date) -> InstalledInventoryRecord {
        let installedVersion = installed?.last?.version ?? linkedKeg ?? versions?.stable ?? ""
        return InstalledInventoryRecord(
            kind: .formula,
            token: name,
            tap: tap ?? "homebrew/core",
            installedVersion: installedVersion,
            outdated: outdated ?? false,
            appPaths: [],
            updatedAt: updatedAt
        )
    }

    func toPackageDetail() -> BrewPackageDetail {
        BrewPackageDetail(
            kind: .formula,
            token: name,
            fullName: fullName ?? name,
            displayName: name,
            desc: desc ?? "",
            homepage: homepage ?? "",
            version: versions?.stable ?? versions?.head ?? "",
            tap: tap ?? "homebrew/core",
            installedVersions: (installed ?? []).map(\.version),
            outdated: outdated ?? false,
            dependencies: dependencies ?? [],
            caveats: caveats,
            appPaths: [],
            hasPkgArtifact: false,
            requiresElevation: false,
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }
}

private struct BrewCaskCatalogDTO: Decodable, Sendable {
    let token: String
    let fullToken: String?
    let oldTokens: [String]?
    let tap: String?
    let name: [String]?
    let desc: String?
    let homepage: String?
    let version: String?
    let installed: String?
    let outdated: Bool?
    let artifacts: [JSONValue]?
    let caveats: String?
    let deprecated: Bool?
    let disabled: Bool?

    enum CodingKeys: String, CodingKey {
        case token
        case fullToken = "full_token"
        case oldTokens = "old_tokens"
        case tap
        case name
        case desc
        case homepage
        case version
        case installed
        case outdated
        case artifacts
        case caveats
        case deprecated
        case disabled
    }

    func toCatalogRecord() -> BrewCatalogRecord {
        let artifactList = artifacts ?? []
        return BrewCatalogRecord(
            kind: .cask,
            token: token,
            fullName: fullToken ?? token,
            displayName: name?.first ?? token,
            aliasesText: "",
            oldnamesText: (oldTokens ?? []).joined(separator: " "),
            desc: desc ?? "",
            version: version ?? "",
            tap: tap ?? "homebrew/cask",
            runtimeOwner: nil,
            hasPkgArtifact: BrewService.hasPkgOrInstallerArtifact(in: artifactList),
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }

    func toInstalledInventoryRecord(paths: AppPaths, updatedAt: Date) -> InstalledInventoryRecord {
        let artifactList = artifacts ?? []
        return InstalledInventoryRecord(
            kind: .cask,
            token: token,
            tap: tap ?? "homebrew/cask",
            installedVersion: installed ?? version ?? "",
            outdated: outdated ?? false,
            appPaths: BrewService.extractCaskAppPaths(from: artifactList, paths: paths),
            updatedAt: updatedAt
        )
    }

    func toPackageDetail(paths: AppPaths) -> BrewPackageDetail {
        let artifactList = artifacts ?? []
        let installedVersions = installed.map { [$0] } ?? []
        return BrewPackageDetail(
            kind: .cask,
            token: token,
            fullName: fullToken ?? token,
            displayName: name?.first ?? token,
            desc: desc ?? "",
            homepage: homepage ?? "",
            version: version ?? "",
            tap: tap ?? "homebrew/cask",
            installedVersions: installedVersions,
            outdated: outdated ?? false,
            dependencies: [],
            caveats: caveats,
            appPaths: BrewService.extractCaskAppPaths(from: artifactList, paths: paths),
            hasPkgArtifact: BrewService.hasPkgOrInstallerArtifact(in: artifactList),
            requiresElevation: !BrewService.elevationReasons(forCaskArtifacts: artifactList).isEmpty,
            deprecated: deprecated ?? false,
            disabled: disabled ?? false
        )
    }
}

private struct BrewInfoWireDTO: Decodable, Sendable {
    let formulae: [BrewFormulaCatalogDTO]
    let casks: [BrewCaskCatalogDTO]

    enum CodingKeys: String, CodingKey {
        case formulae
        case casks
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.formulae = try container.decodeIfPresent([BrewFormulaCatalogDTO].self, forKey: .formulae) ?? []
        self.casks = try container.decodeIfPresent([BrewCaskCatalogDTO].self, forKey: .casks) ?? []
    }
}

private struct BrewVulnsWireDTO: Decodable, Sendable {
    let findings: [BrewVulnerabilityFinding]
    let checked: Int
    let complete: Bool
    let outdatedWithoutSBOM: [String]
    let skippedFormulae: [String]
    let unscannedFormulae: [String]

    enum CodingKeys: String, CodingKey {
        case findings
        case checked
        case complete
        case outdatedWithoutSBOM = "outdated_without_sbom"
        case skippedFormulae = "skipped_formulae"
        case unscannedFormulae = "unscanned_formulae"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.findings = try container.decodeIfPresent([BrewVulnerabilityFinding].self, forKey: .findings) ?? []
        self.checked = try container.decodeIfPresent(Int.self, forKey: .checked) ?? 0
        self.complete = try container.decodeIfPresent(Bool.self, forKey: .complete) ?? true
        self.outdatedWithoutSBOM =
            try container.decodeIfPresent([String].self, forKey: .outdatedWithoutSBOM) ?? []
        self.skippedFormulae = try container.decodeIfPresent([String].self, forKey: .skippedFormulae) ?? []
        self.unscannedFormulae = try container.decodeIfPresent([String].self, forKey: .unscannedFormulae) ?? []
    }
}

private struct BrewDoctorWireDTO: Decodable, Sendable {
    let tier: Int
    let findings: [BrewDoctorFinding]

    enum CodingKeys: String, CodingKey {
        case tier
        case findings
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.tier = try container.decodeIfPresent(Int.self, forKey: .tier) ?? 1
        self.findings = try container.decodeIfPresent([BrewDoctorFinding].self, forKey: .findings) ?? []
    }
}
