public import Foundation

// MARK: - VfoxService

/// Headless `vfox` 1.1.x domain service providing zero-YAML `vfox config` read/write,
/// plugin registry sync (`index.json` + `vfox available` fallback), strict uninstalled-plugin
/// Lua guard, Single-Flight `12 h` cached remote version queries (`vfox plugin run --json --timeout 25s`),
/// local SDK matrix discovery, sequential first-version install chains, and `0o700` terminal verification scripts.
public struct VfoxService: Sendable {
    public static let defaultRegistryAddress = "https://version-fox.github.io/vfox-plugins"
    public static let availableHookTimeout: Duration = .seconds(25)
    public static let standardCommandTimeout: Duration = .seconds(30)
    public static let installCommandTimeout: Duration = .seconds(300)
    public static let defaultVersionsCacheTTLSeconds = VfoxVersionsCacheRecord.defaultTTLSeconds
    internal static let catalogSyncSerializers = PathAsyncFIFOSerializerTable()

    internal static let forbiddenProxyConfigKeys: Set<String> = [
        "proxy.url",
        "proxy.enable",
    ]

    public let paths: AppPaths
    public let processRole: ProcessRole
    public let provenanceVerifier: VfoxProvenanceVerifier
    internal let commandRunner: any CommandRunning
    internal let httpFetcher: any HTTPFetching
    internal let catalogStore: CatalogStore
    internal let stateStore: StateStore?
    internal let proxySyncService: ProxySyncService?
    internal let engineCoordinator: EngineCoordinator
    internal let eventBus: RackEventBus
    internal let nowProvider: @Sendable () -> Date
    internal let singleFlight: VfoxAvailableSingleFlight
    internal let customSourceRegistry: VfoxCustomSourceRegistry
    internal let pendingGlobalRegistry: VfoxPendingGlobalRegistry

    public init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        httpFetcher: any HTTPFetching,
        catalogStore: CatalogStore,
        stateStore: StateStore? = nil,
        proxySyncService: ProxySyncService? = nil,
        engineCoordinator: EngineCoordinator = EngineCoordinator(),
        eventBus: RackEventBus? = nil,
        processRole: ProcessRole = .gui,
        provenanceStore: (any VfoxProvenanceStoring)? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.init(
            paths: paths,
            commandRunner: commandRunner,
            httpFetcher: httpFetcher,
            catalogStore: catalogStore,
            stateStore: stateStore,
            proxySyncService: proxySyncService,
            engineCoordinator: engineCoordinator,
            eventBus: eventBus,
            processRole: processRole,
            provenanceStore: provenanceStore,
            nowProvider: nowProvider,
            onSingleFlightJoin: nil
        )
    }

    internal init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        httpFetcher: any HTTPFetching,
        catalogStore: CatalogStore,
        stateStore: StateStore? = nil,
        proxySyncService: ProxySyncService? = nil,
        engineCoordinator: EngineCoordinator = EngineCoordinator(),
        eventBus: RackEventBus? = nil,
        processRole: ProcessRole = .gui,
        provenanceStore: (any VfoxProvenanceStoring)? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        onSingleFlightJoin: (@Sendable (_ key: String, _ joinedExisting: Bool) async -> Void)?
    ) {
        self.paths = paths
        self.processRole = processRole
        self.commandRunner = commandRunner
        self.httpFetcher = httpFetcher
        self.catalogStore = catalogStore
        self.stateStore = stateStore
        self.proxySyncService = proxySyncService
        self.engineCoordinator = engineCoordinator
        self.eventBus = eventBus ?? engineCoordinator.eventBus
        self.nowProvider = nowProvider
        self.singleFlight = VfoxAvailableSingleFlight(onJoin: onSingleFlightJoin)
        let resolvedProvenanceStore: any VfoxProvenanceStoring =
            provenanceStore
            ?? stateStore?.vfoxProvenance
            ?? FileVfoxProvenanceStore(
                storageURL: paths.cachesDirURL.appendingPathComponent("vfox_plugin_provenance.json", isDirectory: false)
            )
        self.provenanceVerifier = VfoxProvenanceVerifier(
            paths: paths,
            store: resolvedProvenanceStore,
            nowProvider: nowProvider
        )
        self.customSourceRegistry = VfoxCustomSourceRegistry(
            storageURL: paths.cachesDirURL.appendingPathComponent("vfox_custom_plugins.json", isDirectory: false)
        )
        self.pendingGlobalRegistry = VfoxPendingGlobalRegistry(
            storageURL: paths.cachesDirURL.appendingPathComponent("vfox_pending_global.json", isDirectory: false)
        )
    }

    // MARK: - vfox config --list / set (Zero YAML Parser)

    /// Reads native `vfox` configuration via `vfox config --list` and `ProxySyncService.parseVfoxConfigList`.
    public func readConfig() async throws(RackError) -> VfoxConfigSnapshot {
        let output = try await runVfoxCommand(arguments: ["config", "--list"])
        let entries = ProxySyncService.parseVfoxConfigList(output.stdoutString)

        let rawRegistry = Self.nonEmptyTrimmed(entries["registry.address"])
        let registryAddress = Self.normalizedRegistryAddress(rawRegistry) ?? Self.defaultRegistryAddress

        return VfoxConfigSnapshot(
            rawEntries: entries,
            registryAddress: registryAddress,
            sdkPath: Self.nonEmptyTrimmed(entries["storage.sdkPath"]),
            pathMode: Self.nonEmptyTrimmed(entries["path.mode"]),
            legacyVersionFileEnabled: entries["legacyVersionFile.enable"]?.lowercased() == "true",
            legacyVersionFileStrategy: Self.nonEmptyTrimmed(entries["legacyVersionFile.strategy"]),
            cacheAvailableHookDuration: Self.nonEmptyTrimmed(entries["cache.availableHookDuration"]),
            proxyEnabled: entries["proxy.enable"]?.lowercased() == "true",
            proxyURL: Self.nonEmptyTrimmed(entries["proxy.url"])
        )
    }

    /// Writes or unsets a non-proxy `vfox` configuration key via `vfox config`.
    /// Rejects `proxy.url` and `proxy.enable` so `ProxySyncService` remains the sole proxy owner.
    public func setConfig(key: String, value: String?) async throws(RackError) {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidConfigKey(trimmedKey) else {
            throw .invalidEnvVarName(name: key)
        }
        if Self.forbiddenProxyConfigKeys.contains(trimmedKey.lowercased()) {
            throw .forbiddenEnvVarOverwrite(name: trimmedKey)
        }

        let arguments: [String]
        if let value, let trimmedValue = Self.nonEmptyTrimmed(value) {
            arguments = ["config", trimmedKey, trimmedValue]
        } else {
            arguments = ["config", "--unset", trimmedKey]
        }
        _ = try await runVfoxCommand(arguments: arguments)
    }

}
