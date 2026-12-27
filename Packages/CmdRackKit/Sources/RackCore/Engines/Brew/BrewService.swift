public import Foundation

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

    internal static let forbiddenProxyKeysLowercased: Set<String> = [
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "no_proxy",
        "ftp_proxy",
    ]

    public let paths: AppPaths
    internal let commandRunner: any CommandRunning
    internal let httpFetcher: any HTTPFetching
    internal let catalogStore: CatalogStore
    internal let stateStore: StateStore?
    internal let proxySyncService: ProxySyncService?
    internal let runtimeGuardrail: RuntimeGuardrail
    internal let engineCoordinator: EngineCoordinator
    internal let eventBus: RackEventBus
    internal let writabilityChecker: @Sendable (URL) -> Bool
    internal let nowProvider: @Sendable () -> Date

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

    // MARK: - Non-Blocking Local Search & Detail

    /// Delegates directly to `CatalogStore.search(...)`; strictly non-blocking and never invokes `brew`.
    public func search(
        query: String,
        kind: PackageKind? = nil,
        statusFilter: CatalogStatusFilter = .all,
        limit: Int = 20
    ) throws(RackError) -> [BrewSearchResult] {
        try catalogStore.search(query: query, kind: kind, statusFilter: statusFilter, limit: limit)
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
    /// Leaves unmanaged `additionalNonProxyEntries` untouched (use `updateBrewEnvSettings` for custom keys).
    @discardableResult
    public func applyBrewEnvSettings(_ settings: BrewEnvironmentSettings) throws(RackError) -> BrewEnvPatchResult {
        let updates: [String: String?] = [
            "HOMEBREW_NO_ENV_HINTS": settings.noEnvHints ? "1" : nil,
            "HOMEBREW_CLEANUP_MAX_AGE_DAYS": settings.cleanupMaxAgeDays.map { String(max(0, $0)) },
            "HOMEBREW_AUTO_UPDATE_SECS": settings.autoUpdateSeconds.map { String(max(0, $0)) },
            "HOMEBREW_NO_ASK": settings.noAsk ? "1" : nil,
            "HOMEBREW_NO_AUTO_UPDATE": settings.noAutoUpdate ? "1" : nil,
            "HOMEBREW_DOWNLOAD_CONCURRENCY": Self.nonEmptyTrimmed(settings.downloadConcurrency),
            "HOMEBREW_API_DOMAIN": Self.nonEmptyTrimmed(settings.apiDomain),
        ]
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

}
