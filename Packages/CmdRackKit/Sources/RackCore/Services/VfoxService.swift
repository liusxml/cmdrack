public import Foundation

// MARK: - VfoxService Models

public struct VfoxConfigSnapshot: Codable, Sendable, Equatable {
    public let rawEntries: [String: String]
    public let registryAddress: String
    public let sdkPath: String?
    public let pathMode: String?
    public let legacyVersionFileEnabled: Bool
    public let legacyVersionFileStrategy: String?
    public let cacheAvailableHookDuration: String?
    public let proxyEnabled: Bool
    public let proxyURL: String?

    public init(
        rawEntries: [String: String],
        registryAddress: String = VfoxService.defaultRegistryAddress,
        sdkPath: String? = nil,
        pathMode: String? = nil,
        legacyVersionFileEnabled: Bool = false,
        legacyVersionFileStrategy: String? = nil,
        cacheAvailableHookDuration: String? = nil,
        proxyEnabled: Bool = false,
        proxyURL: String? = nil
    ) {
        self.rawEntries = rawEntries
        self.registryAddress = registryAddress
        self.sdkPath = sdkPath
        self.pathMode = pathMode
        self.legacyVersionFileEnabled = legacyVersionFileEnabled
        self.legacyVersionFileStrategy = legacyVersionFileStrategy
        self.cacheAvailableHookDuration = cacheAvailableHookDuration
        self.proxyEnabled = proxyEnabled
        self.proxyURL = proxyURL
    }
}

public enum VfoxPluginSyncOutcome: String, Codable, Sendable, Equatable {
    case updated
    case notModified = "not_modified"
    case fallbackCLI = "fallback_cli"
}

public struct VfoxPluginCatalogSyncResult: Codable, Sendable, Equatable {
    public let endpointURL: String
    public let outcome: VfoxPluginSyncOutcome
    public let recordCount: Int
    public let etag: String?
    public let usedCLIFallback: Bool
    public let durationMS: Int

    public init(
        endpointURL: String,
        outcome: VfoxPluginSyncOutcome,
        recordCount: Int,
        etag: String? = nil,
        usedCLIFallback: Bool = false,
        durationMS: Int
    ) {
        self.endpointURL = endpointURL
        self.outcome = outcome
        self.recordCount = recordCount
        self.etag = etag
        self.usedCLIFallback = usedCLIFallback
        self.durationMS = durationMS
    }
}

public struct VfoxAvailableVersionsResult: Sendable, Equatable {
    public let plugin: String
    public let versions: [VfoxAvailableVersionDTO]
    public let fromCache: Bool
    public let isStale: Bool
    public let skippedBackgroundAutoRefresh: Bool
    public let fetchedAt: Date?
    public let fallbackError: RackError?

    public init(
        plugin: String,
        versions: [VfoxAvailableVersionDTO],
        fromCache: Bool,
        isStale: Bool,
        skippedBackgroundAutoRefresh: Bool = false,
        fetchedAt: Date? = nil,
        fallbackError: RackError? = nil
    ) {
        self.plugin = plugin
        self.versions = versions
        self.fromCache = fromCache
        self.isStale = isStale
        self.skippedBackgroundAutoRefresh = skippedBackgroundAutoRefresh
        self.fetchedAt = fetchedAt
        self.fallbackError = fallbackError
    }
}

public struct VfoxCurrentSDK: Codable, Sendable, Equatable {
    public let sdk: String
    public let required: String?
    public let scope: String?
    public let installed: Bool
    public let active: String?

    public init(
        sdk: String,
        required: String? = nil,
        scope: String? = nil,
        installed: Bool,
        active: String? = nil
    ) {
        self.sdk = sdk
        self.required = required
        self.scope = scope
        self.installed = installed
        self.active = active
    }
}

public struct VfoxPluginInfo: Codable, Sendable, Equatable {
    public let name: String
    public let version: String
    public let homepage: String
    public let installPath: String
    public let description: String

    public init(
        name: String,
        version: String = "",
        homepage: String = "",
        installPath: String = "",
        description: String = ""
    ) {
        self.name = name
        self.version = version
        self.homepage = homepage
        self.installPath = installPath
        self.description = description
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.version = try container.decodeIfPresent(String.self, forKey: .version) ?? ""
        self.homepage = try container.decodeIfPresent(String.self, forKey: .homepage) ?? ""
        self.installPath = try container.decodeIfPresent(String.self, forKey: .installPath) ?? ""
        self.description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
    }
}

public struct VfoxDoctorFinding: Codable, Sendable, Equatable {
    public let id: String
    public let severity: String
    public let message: String
    public let detail: String?
    public let detailFields: [String: String]?

    public enum CodingKeys: String, CodingKey {
        case id
        case severity
        case message
        case detail
        case detailFields = "detail_fields"
    }

    public init(
        id: String,
        severity: String,
        message: String,
        detail: String? = nil,
        detailFields: [String: String]? = nil
    ) {
        self.id = id
        self.severity = severity
        self.message = message
        self.detailFields = detailFields
        if let detail {
            self.detail = detail
        } else if let detailFields, !detailFields.isEmpty {
            self.detail = Self.formatDetailFields(detailFields)
        } else {
            self.detail = nil
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.severity = try container.decode(String.self, forKey: .severity)
        self.message = try container.decode(String.self, forKey: .message)
        let explicitFields = try container.decodeIfPresent([String: String].self, forKey: .detailFields)

        if let rawDetailValue = try container.decodeIfPresent(JSONValue.self, forKey: .detail) {
            switch rawDetailValue {
            case .null:
                self.detailFields = explicitFields
                self.detail = explicitFields.flatMap { $0.isEmpty ? nil : Self.formatDetailFields($0) }
            case let .string(text):
                self.detail = text
                self.detailFields = explicitFields
            case let .object(dict):
                var flattened: [String: String] = [:]
                for (key, value) in dict {
                    flattened[key] = Self.stringifyJSONValue(value)
                }
                self.detailFields = flattened
                self.detail = flattened.isEmpty ? nil : Self.formatDetailFields(flattened)
            default:
                self.detail = Self.stringifyJSONValue(rawDetailValue)
                self.detailFields = explicitFields
            }
        } else {
            self.detailFields = explicitFields
            self.detail = explicitFields.flatMap { $0.isEmpty ? nil : Self.formatDetailFields($0) }
        }
    }

    private static func formatDetailFields(_ fields: [String: String]) -> String {
        fields.keys.sorted().map { key in
            "\(key)=\(fields[key] ?? "")"
        }.joined(separator: ", ")
    }

    private static func stringifyJSONValue(_ value: JSONValue) -> String {
        switch value {
        case let .string(str):
            str
        case let .bool(flag):
            flag ? "true" : "false"
        case let .number(num):
            if num.isFinite, num.rounded(.towardZero) == num,
                num >= Double(Int64.min), num < Double(Int64.max)
            {
                String(Int64(num))
            } else {
                String(num)
            }
        case .null:
            "null"
        case let .array(items):
            "[" + items.map(stringifyJSONValue).joined(separator: ", ") + "]"
        case let .object(dict):
            "{" + dict.keys.sorted().map { "\($0): \(stringifyJSONValue(dict[$0] ?? .null))" }.joined(separator: ", ")
                + "}"
        }
    }
}

public struct VfoxDoctorReport: Codable, Sendable, Equatable {
    public let ok: Bool
    public let findings: [VfoxDoctorFinding]
    public let updatedAt: Date

    public init(ok: Bool, findings: [VfoxDoctorFinding] = [], updatedAt: Date = Date()) {
        self.ok = ok
        self.findings = findings
        self.updatedAt = updatedAt
    }

    /// True when any finding reports missing/unmanaged SDK receipts addressable by `vfox doctor --adopt`.
    public var hasAdoptableReceipts: Bool {
        findings.contains { finding in
            let idLower = finding.id.lowercased()
            let messageLower = finding.message.lowercased()
            return idLower.contains("receipt")
                || idLower.contains("adopt")
                || idLower.contains("unmanaged")
                || messageLower.contains("receipt")
                || messageLower.contains("--adopt")
        }
    }
}

public struct VfoxBatchCommandResult: Sendable, Equatable {
    public let arguments: [String]
    public let wasCancelled: Bool
    public let durationMS: Int

    public init(arguments: [String], wasCancelled: Bool = false, durationMS: Int = 0) {
        self.arguments = arguments
        self.wasCancelled = wasCancelled
        self.durationMS = durationMS
    }
}

public struct VfoxLocalSDKEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { plugin }
    public let plugin: String
    public let pluginDirectoryPath: String?
    public let installedVersions: [String]
    public let activeVersion: String?
    public let requiredVersion: String?
    public let activeScope: String?
    public let isCustomSource: Bool

    public init(
        plugin: String,
        pluginDirectoryPath: String? = nil,
        installedVersions: [String] = [],
        activeVersion: String? = nil,
        requiredVersion: String? = nil,
        activeScope: String? = nil,
        isCustomSource: Bool = false
    ) {
        self.plugin = plugin
        self.pluginDirectoryPath = pluginDirectoryPath
        self.installedVersions = installedVersions
        self.activeVersion = activeVersion
        self.requiredVersion = requiredVersion
        self.activeScope = activeScope
        self.isCustomSource = isCustomSource
    }
}

public enum VfoxInstallChainStep: String, Codable, Sendable, Equatable {
    case addPlugin = "add_plugin"
    case installVersion = "install_version"
    case setGlobalDefault = "set_global_default"
}

public struct VfoxInstallChainResult: Sendable, Equatable {
    public let plugin: String
    public let version: String
    public let completedSteps: [VfoxInstallChainStep]
    public let didAddPlugin: Bool
    public let didSetGlobalDefault: Bool
    public let wasCancelled: Bool

    public init(
        plugin: String,
        version: String,
        completedSteps: [VfoxInstallChainStep],
        didAddPlugin: Bool,
        didSetGlobalDefault: Bool,
        wasCancelled: Bool = false
    ) {
        self.plugin = plugin
        self.version = version
        self.completedSteps = completedSteps
        self.didAddPlugin = didAddPlugin
        self.didSetGlobalDefault = didSetGlobalDefault
        self.wasCancelled = wasCancelled
    }
}

// MARK: - Internal Concurrency Helpers

private actor VfoxAvailableSingleFlight {
    private var inFlight: [String: Task<Result<[VfoxAvailableVersionDTO], RackError>, Never>] = [:]
    private let onJoin: (@Sendable (_ key: String, _ joinedExisting: Bool) async -> Void)?

    init(onJoin: (@Sendable (_ key: String, _ joinedExisting: Bool) async -> Void)? = nil) {
        self.onJoin = onJoin
    }

    func run(
        key: String,
        operation: @escaping @Sendable () async throws(RackError) -> [VfoxAvailableVersionDTO]
    ) async throws(RackError) -> [VfoxAvailableVersionDTO] {
        let task: Task<Result<[VfoxAvailableVersionDTO], RackError>, Never>
        let joinedExisting: Bool
        if let existing = inFlight[key] {
            task = existing
            joinedExisting = true
        } else {
            let created = Task<Result<[VfoxAvailableVersionDTO], RackError>, Never> {
                do throws(RackError) {
                    return .success(try await operation())
                } catch {
                    return .failure(error)
                }
            }
            inFlight[key] = created
            task = created
            joinedExisting = false
        }

        if let onJoin {
            await onJoin(key, joinedExisting)
        }

        let outcome = await task.value
        if inFlight[key] == task {
            inFlight.removeValue(forKey: key)
        }

        switch outcome {
        case let .success(versions):
            return versions
        case let .failure(error):
            throw error
        }
    }
}

private enum VfoxCustomSourceLookup: Sendable, Equatable {
    case known(Bool)
    case unknown
}

/// Helper registries synchronizing small CmdRack metadata files (`vfox_custom_plugins.json`,
/// `vfox_pending_global.json`) across distinct `VfoxService` instances via `PathSyncLockTable.shared`.
private struct VfoxCustomSourceRegistry: Sendable {
    let storageURL: URL

    func markCustomSource(plugin: String) throws(RackError) {
        let normalized = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }

        try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var current = try loadStrictUnlocked()
            current.insert(normalized)
            try persistUnlocked(current)
        }
    }

    func clearCustomSource(plugin: String) {
        let normalized = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var current = try loadStrictUnlocked()
            guard current.remove(normalized) != nil else { return }
            try persistUnlocked(current)
        }
    }

    func lookup(plugin: String) -> VfoxCustomSourceLookup {
        let normalized = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return .known(false) }
        do throws(RackError) {
            let current = try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
                try loadStrictUnlocked()
            }
            return .known(current.contains(normalized))
        } catch {
            return .unknown
        }
    }

    func allCustomPlugins() -> Set<String> {
        (try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            try loadStrictUnlocked()
        }) ?? []
    }

    private func loadStrictUnlocked() throws(RackError) -> Set<String> {
        let status = try UnsafeDarwinBridge.inspectPathStrict(storageURL.path)
        guard status.exists else {
            return []
        }
        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: storageURL.path)) ?? ""
            throw .configSymlinkDetected(path: storageURL.path, target: target)
        }
        let data: Data
        do {
            data = try Data(contentsOf: storageURL)
        } catch {
            throw .ioError(path: storageURL.path, detail: error.localizedDescription)
        }
        do {
            let decoded = try JSONDecoder().decode([String].self, from: data)
            return Set(decoded.map { $0.lowercased() })
        } catch {
            throw .jsonDecodeFailed(source: storageURL.lastPathComponent, detail: error.localizedDescription)
        }
    }

    private func persistUnlocked(_ plugins: Set<String>) throws(RackError) {
        let parentDir = storageURL.deletingLastPathComponent()
        let parentStatus = try UnsafeDarwinBridge.inspectPathStrict(parentDir.path)
        if parentStatus.exists && parentStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: parentDir.path)) ?? ""
            throw .configSymlinkDetected(path: parentDir.path, target: target)
        }
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: parentDir.path, detail: error.localizedDescription)
        }
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(plugins.sorted())
        } catch {
            throw .jsonDecodeFailed(source: storageURL.lastPathComponent, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: storageURL.path,
            permissions: 0o600,
            contents: encoded,
            fsyncBeforeRename: true
        )
    }
}

private struct VfoxPendingGlobalRegistry: Sendable {
    let storageURL: URL

    func pendingVersion(for plugin: String) -> String? {
        let key = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            try loadUnlocked()[key]
        }
    }

    func setPending(plugin: String, version: String) {
        let key = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var map = try loadUnlocked()
            map[key] = version
            try persistUnlocked(map)
        }
    }

    func clearPending(plugin: String) {
        let key = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var map = try loadUnlocked()
            guard map.removeValue(forKey: key) != nil else { return }
            try persistUnlocked(map)
        }
    }

    private func loadUnlocked() throws(RackError) -> [String: String] {
        let status = try UnsafeDarwinBridge.inspectPathStrict(storageURL.path)
        guard status.exists, !status.isSymlink else { return [:] }
        guard let data = try? Data(contentsOf: storageURL),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private func persistUnlocked(_ map: [String: String]) throws(RackError) {
        let parentDir = storageURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: parentDir.path, detail: error.localizedDescription)
        }
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(map)
        } catch {
            throw .jsonDecodeFailed(source: storageURL.lastPathComponent, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: storageURL.path,
            permissions: 0o600,
            contents: encoded,
            fsyncBeforeRename: true
        )
    }
}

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
    private static let catalogSyncSerializers = PathAsyncFIFOSerializerTable()

    private static let forbiddenProxyConfigKeys: Set<String> = [
        "proxy.url",
        "proxy.enable",
    ]

    public let paths: AppPaths
    public let processRole: ProcessRole
    public let provenanceVerifier: VfoxProvenanceVerifier
    private let commandRunner: any CommandRunning
    private let httpFetcher: any HTTPFetching
    private let catalogStore: CatalogStore
    private let stateStore: StateStore?
    private let proxySyncService: ProxySyncService?
    private let engineCoordinator: EngineCoordinator
    private let eventBus: RackEventBus
    private let nowProvider: @Sendable () -> Date
    private let singleFlight: VfoxAvailableSingleFlight
    private let customSourceRegistry: VfoxCustomSourceRegistry
    private let pendingGlobalRegistry: VfoxPendingGlobalRegistry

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

    // MARK: - Plugin Catalog Sync

    /// Lists cached `vfox` registry plugins from `CatalogStore`.
    public func listPlugins(query: String? = nil) throws(RackError) -> [VfoxPluginRecord] {
        try catalogStore.listVfoxPlugins(query: query)
    }

    /// Fetches `<registry.address>/index.json` with domain-bound `ETag`/`If-None-Match` (`304`)
    /// into `CatalogStore.replaceVfoxPlugins`, falling back cleanly to parsing `vfox available`
    /// CLI output whenever `index.json` is unavailable or invalid.
    @discardableResult
    public func syncPluginCatalog(
        registryAddressOverride: String? = nil,
        proxyConfig: ProxyConfig? = nil
    ) async throws(RackError) -> VfoxPluginCatalogSyncResult {
        let serializer = Self.catalogSyncSerializers.serializer(for: paths.catalogDBURL)
        return try await serializer.withLock { () async throws(RackError) in
            try await self.syncPluginCatalogSerialized(
                registryAddressOverride: registryAddressOverride,
                proxyConfig: proxyConfig
            )
        }
    }

    private func syncPluginCatalogSerialized(
        registryAddressOverride: String? = nil,
        proxyConfig: ProxyConfig? = nil
    ) async throws(RackError) -> VfoxPluginCatalogSyncResult {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let now = nowProvider()

        let configRegistryAddress = (try? await readConfig())?.registryAddress
        let configuredRegistryAddress = configRegistryAddress ?? Self.defaultRegistryAddress

        let registryAddress: String
        let allowCLIFallback: Bool
        if let override = Self.normalizedRegistryAddress(registryAddressOverride) {
            registryAddress = override
            allowCLIFallback = (configRegistryAddress != nil && override == configRegistryAddress)
        } else {
            registryAddress = configuredRegistryAddress
            allowCLIFallback = true
        }

        let indexEndpoint = "\(registryAddress)/index.json"
        let priorSync = try catalogStore.syncState(for: .vfoxRegistry)
        let existingCount = try catalogStore.listVfoxPlugins().count
        let sameEndpoint = priorSync?.endpointURL == indexEndpoint
        let priorETag: String? = (sameEndpoint && existingCount > 0) ? priorSync?.etag : nil
        let resolvedProxy = try resolveProxyConfig(explicit: proxyConfig)

        if let indexURL = URL(string: indexEndpoint, encodingInvalidCharacters: false),
            let scheme = indexURL.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            indexURL.host != nil
        {
            do {
                let response = try await httpFetcher.fetch(
                    url: indexURL,
                    method: "GET",
                    headers: ["Accept": "application/json"],
                    etag: priorETag,
                    timeoutTier: .apiMetadata,
                    proxyConfig: resolvedProxy
                )

                if response.isNotModified {
                    let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
                    let effectiveETag = Self.nonEmptyTrimmed(response.etag) ?? priorETag
                    let currentSync = try catalogStore.syncState(for: .vfoxRegistry)
                    let currentCount = try catalogStore.listVfoxPlugins().count
                    if currentSync?.endpointURL == indexEndpoint {
                        try catalogStore.upsertSyncState(
                            SyncStateRecord(
                                source: .vfoxRegistry,
                                endpointURL: indexEndpoint,
                                etag: effectiveETag,
                                lastOKAt: now,
                                lastError: nil,
                                durationMS: durationMS,
                                recordCount: currentCount,
                                schemaFallbackUsed: false
                            )
                        )
                    }
                    return VfoxPluginCatalogSyncResult(
                        endpointURL: indexEndpoint,
                        outcome: .notModified,
                        recordCount: currentCount,
                        etag: effectiveETag,
                        usedCLIFallback: false,
                        durationMS: durationMS
                    )
                }

                let entries = try Self.decodeRegistryIndex(from: response.body)
                let records = entries.map { entry in
                    VfoxPluginRecord(
                        name: entry.name,
                        description: entry.resolvedDescription,
                        homepage: entry.homepage ?? "",
                        manifestURL: entry.resolvedManifestURL(registryAddress: registryAddress),
                        registryURL: registryAddress,
                        updatedAt: now
                    )
                }
                try catalogStore.replaceVfoxPlugins(records)
                let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
                let responseETag = Self.nonEmptyTrimmed(response.etag)
                try catalogStore.upsertSyncState(
                    SyncStateRecord(
                        source: .vfoxRegistry,
                        endpointURL: indexEndpoint,
                        etag: responseETag,
                        lastOKAt: now,
                        lastError: nil,
                        durationMS: durationMS,
                        recordCount: records.count,
                        schemaFallbackUsed: false
                    )
                )
                await eventBus.publish(
                    .catalogUpdated(source: .vfoxRegistry, recordCount: records.count, timestamp: now)
                )
                return VfoxPluginCatalogSyncResult(
                    endpointURL: indexEndpoint,
                    outcome: .updated,
                    recordCount: records.count,
                    etag: responseETag,
                    usedCLIFallback: false,
                    durationMS: durationMS
                )
            } catch {
                guard allowCLIFallback else {
                    recordPluginSyncFailure(
                        indexEndpoint: indexEndpoint,
                        priorSync: priorSync,
                        error: error,
                        durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now)),
                        schemaFallbackUsed: false
                    )
                    throw error
                }
                // Fall back to `vfox available` CLI only when syncing the configured vfox registry.
                return try await syncPluginCatalogViaCLI(
                    registryAddress: registryAddress,
                    indexEndpoint: indexEndpoint,
                    priorSync: priorSync,
                    startedAt: startedAt,
                    clock: clock,
                    now: now,
                    initialError: error
                )
            }
        }

        let invalidURLError = RackError.networkError(detail: "Invalid vfox registry URL.")
        guard allowCLIFallback else {
            recordPluginSyncFailure(
                indexEndpoint: indexEndpoint,
                priorSync: priorSync,
                error: invalidURLError,
                durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now)),
                schemaFallbackUsed: false
            )
            throw invalidURLError
        }

        return try await syncPluginCatalogViaCLI(
            registryAddress: registryAddress,
            indexEndpoint: indexEndpoint,
            priorSync: priorSync,
            startedAt: startedAt,
            clock: clock,
            now: now,
            initialError: invalidURLError
        )
    }

    // MARK: - Two-Stage Plugin Add & Remote Versions (Uninstalled Lua Guard + Single-Flight)

    /// Resolves the installed plugin directory checking `$VFOX_HOME/plugin/<plugin>` (or `$HOME/.vfox/plugin/<plugin>`)
    /// first and falling back to `$HOME/.version-fox/plugin/<plugin>`. Returns `nil` if the plugin is not installed.
    public func installedPluginDirectory(for plugin: String) -> URL? {
        guard PlanOperation.isValidTarget(plugin) else {
            return nil
        }
        let primary = paths.vfoxPluginsDirURL.appendingPathComponent(plugin, isDirectory: true)
        if Self.isExistingDirectory(primary) {
            return primary
        }
        let legacy = paths.vfoxLegacyPluginsDirURL.appendingPathComponent(plugin, isDirectory: true)
        if Self.isExistingDirectory(legacy) {
            return legacy
        }
        return nil
    }

    /// Returns whether `plugin` was added via a custom third-party `--source` URL (disabling background auto-refresh).
    public func isCustomSourcePlugin(_ plugin: String) async -> Bool {
        if let record = try? provenanceVerifier.store.record(for: plugin), record.sourceKind == .custom {
            return true
        }
        return customSourceRegistry.lookup(plugin: plugin) == .known(true)
    }

    /// Returns any pending first-install global version awaiting retry after a prior `vfox use -g` failure.
    public func pendingFirstInstallGlobalVersion(for plugin: String) -> String? {
        pendingGlobalRegistry.pendingVersion(for: plugin)
    }

    /// Explicitly adds a `vfox` plugin (`vfox add <name>` or `vfox add --source <url> --alias <alias>`)
    /// serialized via `EngineCoordinator.runExclusive(engine: .vfox)`.
    public func addPlugin(
        name: String,
        sourceURL: URL? = nil,
        alias: String? = nil
    ) async throws(RackError) {
        let effectiveName = alias ?? name
        try Self.validateIdentifier(name, label: "plugin")
        try Self.validateIdentifier(effectiveName, label: "plugin alias")

        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox add \(effectiveName)",
            target: effectiveName
        ) { _ throws(RackError) in
            try await self.performAddPluginLocked(name: name, sourceURL: sourceURL, alias: alias)
        }

        try? catalogStore.deleteVfoxVersionsCache(forPlugin: effectiveName)
        await eventBus.publish(.vfoxInventoryChanged(plugin: effectiveName, timestamp: nowProvider()))
    }

    /// Fetches available remote versions for an installed `vfox` plugin with:
    /// - Strict uninstalled-plugin Lua guard (`RackError.vfoxPluginNotInstalled`)
    /// - Custom `--source` background auto-refresh guard
    /// - `12 h` `CatalogStore.vfoxVersionsCache` TTL + SWR offline fallback
    /// - In-process `actor` Single-Flight coalescing so concurrent callers share 1 subprocess
    /// - Phase 0 locked option-first `vfox plugin run --json --timeout 25s <plugin_dir> Available`
    /// - Runtime proxy (`HTTP_PROXY`/`HTTPS_PROXY`) + `GITHUB_TOKEN` injection
    /// - HTTP 403 / rate-limit stderr mapping to `RackError.rateLimited(source:retryAfter:)`
    public func availableVersions(
        for plugin: String,
        forceRefresh: Bool = false,
        isBackgroundAutoRefresh: Bool = false,
        allowStaleFallback: Bool? = nil,
        registryURLOverride: String? = nil
    ) async throws(RackError) -> VfoxAvailableVersionsResult {
        try Self.validateIdentifier(plugin, label: "plugin")

        guard let pluginDir = installedPluginDirectory(for: plugin) else {
            throw .vfoxPluginNotInstalled(plugin: plugin)
        }

        let now = nowProvider()
        let registryURL = Self.normalizedRegistryAddress(registryURLOverride) ?? Self.defaultRegistryAddress
        let fingerprint = Self.computePluginFingerprint(at: pluginDir)
        let cacheKey = VfoxVersionsCacheRecord.makeCacheKey(
            pluginName: plugin,
            pluginFingerprint: fingerprint,
            registryURL: registryURL
        )
        let cachedRecord = try catalogStore.vfoxVersionsCache(forKey: cacheKey, requireFresh: false, at: now)

        if !forceRefresh, let cachedRecord, cachedRecord.isFresh(at: now) {
            return VfoxAvailableVersionsResult(
                plugin: plugin,
                versions: cachedRecord.versions,
                fromCache: true,
                isStale: false,
                fetchedAt: cachedRecord.fetchedAt
            )
        }

        if isBackgroundAutoRefresh {
            let provenance = customSourceRegistry.lookup(plugin: plugin)
            let record = try? provenanceVerifier.store.record(for: plugin)
            if provenance != .known(false) || record?.sourceKind == .custom {
                return VfoxAvailableVersionsResult(
                    plugin: plugin,
                    versions: cachedRecord?.versions ?? [],
                    fromCache: cachedRecord != nil,
                    isStale: cachedRecord.map { !$0.isFresh(at: now) } ?? false,
                    skippedBackgroundAutoRefresh: true,
                    fetchedAt: cachedRecord?.fetchedAt
                )
            }
        }

        let shouldFallbackToStale = allowStaleFallback ?? !forceRefresh

        do {
            let versions = try await singleFlight.run(key: cacheKey) { [self] () async throws(RackError) in
                try await self.executeAvailableHook(plugin: plugin, pluginDir: pluginDir)
            }
            let fetchedAt = nowProvider()
            try catalogStore.upsertVfoxVersionsCache(
                VfoxVersionsCacheRecord(
                    cacheKey: cacheKey,
                    pluginName: plugin,
                    versions: versions,
                    fetchedAt: fetchedAt,
                    ttlSeconds: Self.defaultVersionsCacheTTLSeconds
                )
            )
            return VfoxAvailableVersionsResult(
                plugin: plugin,
                versions: versions,
                fromCache: false,
                isStale: false,
                fetchedAt: fetchedAt
            )
        } catch {
            if shouldFallbackToStale, let cachedRecord {
                return VfoxAvailableVersionsResult(
                    plugin: plugin,
                    versions: cachedRecord.versions,
                    fromCache: true,
                    isStale: true,
                    fetchedAt: cachedRecord.fetchedAt,
                    fallbackError: error
                )
            }
            throw error
        }
    }

    // MARK: - Local SDK Matrix & Diagnostics

    /// Runs `vfox current --json` after verifying all installed plugins' `tree_sha256` provenance.
    public func currentSDKs(workingDirectory: String? = nil) async throws(RackError) -> [VfoxCurrentSDK] {
        try provenanceVerifier.verifyAllInstalledPlugins()
        let output = try await runVfoxCommand(
            arguments: ["current", "--json"],
            workingDirectory: workingDirectory
        )
        let dto = try Self.decodeJSON(VfoxCurrentWireDTO.self, from: output.stdout, source: "vfox current --json")
        return dto.sdks
    }

    /// Runs `vfox info --json <plugin>` after verifying `plugin`'s `tree_sha256` provenance.
    public func pluginInfo(for plugin: String) async throws(RackError) -> VfoxPluginInfo {
        try Self.validateIdentifier(plugin, label: "plugin")
        try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
        let output = try await runVfoxCommand(arguments: ["info", "--json", plugin])
        return try Self.decodeJSON(VfoxPluginInfo.self, from: output.stdout, source: "vfox info --json")
    }

    /// Runs `vfox doctor --json` (`acceptedExitCodes = [0, 1]`) after verifying all installed plugins,
    /// persists the `DiagnosticSnapshot`, and publishes `.diagnosticsUpdated(source: .vfoxDoctor, ...)`.
    @discardableResult
    public func doctorReport() async throws(RackError) -> VfoxDoctorReport {
        try provenanceVerifier.verifyAllInstalledPlugins()
        let output = try await runVfoxCommand(
            arguments: ["doctor", "--json"],
            acceptedExitCodes: [0, 1]
        )
        if output.exitCode == 1 && output.stdout.isEmpty {
            throw .commandFailed(
                command: "vfox doctor --json",
                exitCode: output.exitCode,
                stderrSummary: Self.redactedStderrSummary(from: output)
            )
        }

        let dto = try Self.decodeJSON(VfoxDoctorWireDTO.self, from: output.stdout, source: "vfox doctor --json")
        let now = nowProvider()
        let report = VfoxDoctorReport(
            ok: output.exitCode == 0 && dto.ok,
            findings: dto.findings,
            updatedAt: now
        )
        let payloadJSON = try Self.encodeJSONString(report, source: "VfoxDoctorReport")
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .vfoxDoctor,
                payloadJSON: payloadJSON,
                ok: report.ok,
                updatedAt: now
            )
        )
        await eventBus.publish(.diagnosticsUpdated(source: .vfoxDoctor, ok: report.ok, timestamp: now))
        return report
    }

    /// Aggregates the local SDK matrix from `vfox current --json`, installed plugin directories,
    /// filesystem SDK directory scan (`storage.sdkPath` / `$VFOX_HOME/cache` / `$HOME/.vfox/cache`),
    /// and ANSI-stripped `vfox ls` fallback.
    public func localSDKMatrix(
        workingDirectory: String? = nil,
        configuredSDKPath: String? = nil
    ) async throws(RackError) -> [VfoxLocalSDKEntry] {
        let currentList = (try? await currentSDKs(workingDirectory: workingDirectory)) ?? []
        let currentByPlugin = Dictionary(uniqueKeysWithValues: currentList.map { ($0.sdk, $0) })

        let installedDirs = discoverInstalledPluginDirectories()
        let resolvedSDKPath: String? =
            if let configuredSDKPath {
                configuredSDKPath
            } else {
                (try? await readConfig())?.sdkPath
            }
        var versionsByPlugin = scanInstalledSDKVersionsOnDisk(configuredSDKPath: resolvedSDKPath)

        // Fallback / supplement with ANSI-stripped `vfox ls` when disk scan is empty or missing plugins.
        let needsListFallback =
            versionsByPlugin.isEmpty
            || currentList.contains { $0.installed && (versionsByPlugin[$0.sdk]?.isEmpty ?? true) }
        if needsListFallback {
            if let lsOutput = try? await runVfoxCommand(arguments: ["ls"], acceptedExitCodes: [0, 1]),
                lsOutput.exitCode == 0
            {
                let parsed = Self.parseVfoxListOutput(lsOutput.stdoutString)
                for (plugin, versions) in parsed {
                    let merged = Self.mergeUniqueOrdered(versionsByPlugin[plugin] ?? [], versions)
                    versionsByPlugin[plugin] = merged
                }
            }
        }

        var customPlugins = customSourceRegistry.allCustomPlugins()
        if let records = try? provenanceVerifier.store.allRecords() {
            customPlugins.formUnion(records.filter { $0.sourceKind == .custom }.map(\.pluginName))
        }
        var allPlugins = Set(installedDirs.keys)
        allPlugins.formUnion(currentByPlugin.keys)
        allPlugins.formUnion(versionsByPlugin.keys)

        return allPlugins.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { plugin in
            let current = currentByPlugin[plugin]
            var versions = versionsByPlugin[plugin] ?? []
            if let active = current?.active, !active.isEmpty, !versions.contains(active) {
                versions.append(active)
            }
            let resolvedScope = resolveActiveScope(
                for: plugin,
                current: current,
                configuredSDKPath: resolvedSDKPath
            )
            return VfoxLocalSDKEntry(
                plugin: plugin,
                pluginDirectoryPath: installedDirs[plugin]?.path,
                installedVersions: versions,
                activeVersion: current?.active,
                requiredVersion: current?.required,
                activeScope: resolvedScope,
                isCustomSource: customPlugins.contains(plugin.lowercased())
            )
        }
    }

    // MARK: - Write Flows (First-Version Chain, Global/Project Use, Verification Script)

    /// Executes the sequential first-version chain (`add -> install -> use -g`) under
    /// `EngineCoordinator.runExclusive(engine: .vfox)`. Any failing step aborts immediately
    /// without invoking subsequent steps. Publishes `.vfoxInventoryChanged` on completion.
    @discardableResult
    public func installVersion(
        plugin: String,
        version: String,
        sourceURL: URL? = nil,
        setGlobalIfFirst: Bool = true,
        interactiveRunner: (any InteractiveCommandRunning)? = nil,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> VfoxInstallChainResult {
        try Self.validateIdentifier(plugin, label: "plugin")
        try Self.validateIdentifier(version, label: "version")

        let sdkSpec = "\(plugin)@\(version)"
        return try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox install \(sdkSpec)",
            target: sdkSpec
        ) { _ throws(RackError) in
            var completedSteps: [VfoxInstallChainStep] = []
            var didAddPlugin = false
            var didInstallVersion = false
            var didPublishInventoryChange = false

            func publishInventoryChangeIfNeeded() async {
                guard !didPublishInventoryChange, didAddPlugin || didInstallVersion else {
                    return
                }
                didPublishInventoryChange = true
                await self.eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: self.nowProvider()))
            }

            do throws(RackError) {
                // Step 1: Ensure plugin is installed before attempting version install.
                if self.installedPluginDirectory(for: plugin) == nil {
                    try await self.performAddPluginLocked(name: plugin, sourceURL: sourceURL, alias: nil)
                    didAddPlugin = true
                    completedSteps.append(.addPlugin)
                }

                // Detect whether this will be the plugin's first installed version (or a pending retry of `use -g`).
                let matchesPendingFirstGlobal =
                    self.pendingGlobalRegistry.pendingVersion(for: plugin) == version
                let shouldAutoSelectGlobal: Bool
                if setGlobalIfFirst {
                    if matchesPendingFirstGlobal {
                        shouldAutoSelectGlobal = true
                    } else {
                        shouldAutoSelectGlobal = await self.hasConfirmedZeroInstalledVersions(for: plugin)
                    }
                } else {
                    shouldAutoSelectGlobal = false
                }

                // Step 2: Install target SDK version (via interactive PTY runner when supplied).
                let env = try self.runtimeSubprocessEnvironment()
                if let interactiveRunner {
                    let interactiveSpec = InteractiveCommandSpec(
                        engine: .vfox,
                        taskTitle: "vfox install \(sdkSpec)",
                        executablePath: self.paths.vfoxExecutableURL.path,
                        arguments: ["install", sdkSpec],
                        environmentAdditions: env,
                        environmentRemovals: self.proxyEnvironmentRemovals,
                        workingDirectory: self.paths.homeDirectoryURL.path,
                        requiresElevationHint: false
                    )
                    let result = try await interactiveRunner.run(interactiveSpec, onEvent: onInteractiveEvent)
                    if result.wasCancelled {
                        await publishInventoryChangeIfNeeded()
                        return VfoxInstallChainResult(
                            plugin: plugin,
                            version: version,
                            completedSteps: completedSteps,
                            didAddPlugin: didAddPlugin,
                            didSetGlobalDefault: false,
                            wasCancelled: true
                        )
                    }
                    if result.exitCode != 0 {
                        throw .commandFailed(
                            command: "vfox install \(sdkSpec)",
                            exitCode: result.exitCode,
                            stderrSummary: "Interactive vfox install exited with status \(result.exitCode)."
                        )
                    }
                } else {
                    _ = try await self.runVfoxCommand(
                        arguments: ["install", sdkSpec],
                        extraEnvironment: env,
                        timeout: Self.installCommandTimeout
                    )
                }
                didInstallVersion = true
                completedSteps.append(.installVersion)

                // Step 3: Automatically set global default on first install (persisting pending marker on retryable failure).
                var didSetGlobalDefault = false
                if shouldAutoSelectGlobal {
                    self.pendingGlobalRegistry.setPending(plugin: plugin, version: version)
                    let descriptor = TypedCommandDescriptor.vfoxUse(
                        paths: self.paths,
                        scopeFlag: "-g",
                        target: sdkSpec
                    )
                    _ = try await self.runVfoxScopedHookMutation(descriptor: descriptor, extraEnvironment: env)
                    self.pendingGlobalRegistry.clearPending(plugin: plugin)
                    didSetGlobalDefault = true
                    completedSteps.append(.setGlobalDefault)
                }

                await publishInventoryChangeIfNeeded()
                return VfoxInstallChainResult(
                    plugin: plugin,
                    version: version,
                    completedSteps: completedSteps,
                    didAddPlugin: didAddPlugin,
                    didSetGlobalDefault: didSetGlobalDefault,
                    wasCancelled: false
                )
            } catch {
                await publishInventoryChangeIfNeeded()
                throw error
            }
        }
    }

    /// Switches the global default version for `plugin` (`vfox use -g <plugin>@<version>`).
    public func useGlobalVersion(plugin: String, version: String) async throws(RackError) {
        try Self.validateIdentifier(plugin, label: "plugin")
        try Self.validateIdentifier(version, label: "version")
        let sdkSpec = "\(plugin)@\(version)"

        let descriptor = TypedCommandDescriptor.vfoxUse(paths: paths, scopeFlag: "-g", target: sdkSpec)
        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox use -g \(sdkSpec)",
            target: sdkSpec
        ) { _ throws(RackError) in
            _ = try await self.runVfoxScopedHookMutation(descriptor: descriptor)
        }
        pendingGlobalRegistry.clearPending(plugin: plugin)
        await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: nowProvider()))
    }

    /// Binds a project-scoped SDK version (`vfox use -p <plugin>@<version>`) inside `projectDirectory`
    /// and records the project in `StateStore.recordRecentProject`.
    public func useProjectVersion(
        plugin: String,
        version: String,
        projectDirectory: URL
    ) async throws(RackError) {
        try Self.validateIdentifier(plugin, label: "plugin")
        try Self.validateIdentifier(version, label: "version")
        let normalizedProject = projectDirectory.standardizedFileURL
        guard Self.isExistingDirectory(normalizedProject) else {
            throw .ioError(
                path: normalizedProject.path,
                detail: "Project directory does not exist or is not a directory."
            )
        }

        let sdkSpec = "\(plugin)@\(version)"
        let descriptor = TypedCommandDescriptor.vfoxUse(
            paths: paths,
            scopeFlag: "-p",
            target: sdkSpec,
            workingDirectory: normalizedProject.path
        )
        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox use -p \(sdkSpec)",
            target: sdkSpec
        ) { _ throws(RackError) in
            _ = try await self.runVfoxScopedHookMutation(descriptor: descriptor)
        }

        let now = nowProvider()
        await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: now))
        try stateStore?.recordRecentProject(path: normalizedProject.path, openedAt: now)
    }

    // MARK: - Phase 6 Symmetry: Uninstall, Unuse, Plugin Update/Remove, Project Sync, Reinstall & Doctor Adopt

    /// Uninstalls a specific SDK version (`vfox uninstall <plugin>@<version>`).
    ///
    /// Verified vfox 1.1.1 invariant: `vfox uninstall` accepts NO `--yes`/`-y` flag; callers must
    /// obtain explicit UI confirmation prior to invoking this method.
    public func uninstallVersion(plugin: String, version: String) async throws(RackError) {
        try Self.validateIdentifier(plugin, label: "plugin")
        try Self.validateIdentifier(version, label: "version")
        let sdkSpec = "\(plugin)@\(version)"

        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox uninstall \(sdkSpec)",
            target: sdkSpec
        ) { _ throws(RackError) in
            _ = try await self.runVfoxCommand(arguments: ["uninstall", sdkSpec])
        }
        if pendingGlobalRegistry.pendingVersion(for: plugin) == version {
            pendingGlobalRegistry.clearPending(plugin: plugin)
        }
        await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: nowProvider()))
    }

    /// Unsets the global default SDK version (`vfox unuse -g <plugin>`).
    public func unuseGlobalVersion(plugin: String) async throws(RackError) {
        try Self.validateIdentifier(plugin, label: "plugin")

        let descriptor = TypedCommandDescriptor.vfoxUnuse(paths: paths, scopeFlag: "-g", plugin: plugin)
        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox unuse -g \(plugin)",
            target: plugin
        ) { _ throws(RackError) in
            _ = try await self.runVfoxScopedHookMutation(descriptor: descriptor)
        }
        pendingGlobalRegistry.clearPending(plugin: plugin)
        await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: nowProvider()))
    }

    /// Unsets the project-scoped SDK version (`vfox unuse -p <plugin>`) inside `projectDirectory`.
    public func unuseProjectVersion(plugin: String, projectDirectory: URL) async throws(RackError) {
        try Self.validateIdentifier(plugin, label: "plugin")
        let normalizedProject = projectDirectory.standardizedFileURL
        guard Self.isExistingDirectory(normalizedProject) else {
            throw .ioError(
                path: normalizedProject.path,
                detail: "Project directory does not exist or is not a directory."
            )
        }

        let descriptor = TypedCommandDescriptor.vfoxUnuse(
            paths: paths,
            scopeFlag: "-p",
            plugin: plugin,
            workingDirectory: normalizedProject.path
        )
        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox unuse -p \(plugin)",
            target: plugin
        ) { _ throws(RackError) in
            _ = try await self.runVfoxScopedHookMutation(descriptor: descriptor)
        }
        await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: nowProvider()))
    }

    /// Updates a single installed plugin (`vfox update <plugin>`) and invalidates its remote version cache.
    public func updatePlugin(_ plugin: String) async throws(RackError) {
        try Self.validateIdentifier(plugin, label: "plugin")

        let wasTrustedOfficial = Self.isTrustedOfficial(plugin: plugin, verifier: provenanceVerifier)
        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox update \(plugin)",
            target: plugin
        ) { _ throws(RackError) in
            _ = try await self.runVfoxCommand(arguments: ["update", plugin])
        }
        if wasTrustedOfficial {
            _ = try? provenanceVerifier.trustInstalledPlugin(plugin: plugin, sourceKind: .official)
        }
        try? catalogStore.deleteVfoxVersionsCache(forPlugin: plugin)
        await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: nowProvider()))
    }

    /// Updates all installed plugins individually inside one exclusive operation, preserving successful
    /// updates and aggregating per-plugin errors (since `vfox update --all` prints per-plugin errors
    /// while still exiting 0 on vfox 1.1.1).
    public func updateAllPlugins() async throws(RackError) {
        let installedPlugins = Array(discoverInstalledPluginDirectories().keys)
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        if installedPlugins.isEmpty {
            try await engineCoordinator.runExclusive(
                engine: .vfox,
                title: "vfox update --all",
                target: nil
            ) { _ throws(RackError) in
                _ = try await self.runVfoxCommand(
                    arguments: ["update", "--all"],
                    timeout: Self.installCommandTimeout
                )
            }
            await eventBus.publish(.vfoxInventoryChanged(plugin: nil, timestamp: nowProvider()))
            return
        }

        let failures: [String] = try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox update --all",
            target: nil
        ) { _ throws(RackError) in
            var failedSummaries: [String] = []
            for plugin in installedPlugins {
                let wasTrustedOfficial = Self.isTrustedOfficial(plugin: plugin, verifier: self.provenanceVerifier)
                do throws(RackError) {
                    _ = try await self.runVfoxCommand(
                        arguments: ["update", plugin],
                        timeout: Self.installCommandTimeout
                    )
                    if wasTrustedOfficial {
                        _ = try? self.provenanceVerifier.trustInstalledPlugin(plugin: plugin, sourceKind: .official)
                    }
                    try? self.catalogStore.deleteVfoxVersionsCache(forPlugin: plugin)
                } catch {
                    failedSummaries.append("\(plugin): \(error.localizedDescription())")
                }
            }
            return failedSummaries
        }

        await eventBus.publish(.vfoxInventoryChanged(plugin: nil, timestamp: nowProvider()))

        if !failures.isEmpty {
            throw .commandFailed(
                command: "vfox update --all",
                exitCode: 1,
                stderrSummary:
                    "Failed to update \(failures.count) plugin(s): \(failures.joined(separator: "; "))"
            )
        }
    }

    /// Removes an installed plugin non-interactively (`vfox remove --yes <plugin>`), clearing
    /// cached versions, pending global state, and custom-source provenance.
    public func removePlugin(_ plugin: String) async throws(RackError) {
        try Self.validateIdentifier(plugin, label: "plugin")

        try await engineCoordinator.runExclusive(
            engine: .vfox,
            title: "vfox remove \(plugin)",
            target: plugin
        ) { _ throws(RackError) in
            _ = try await self.runVfoxCommand(arguments: ["remove", "--yes", plugin])
        }
        pendingGlobalRegistry.clearPending(plugin: plugin)
        customSourceRegistry.clearCustomSource(plugin: plugin)
        try? provenanceVerifier.store.delete(pluginName: plugin)
        try? catalogStore.deleteVfoxVersionsCache(forPlugin: plugin)
        await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, timestamp: nowProvider()))
    }

    /// Installs all SDK versions declared in `projectDirectory/.vfox.toml` (`vfox install --all --yes`).
    @discardableResult
    public func installProjectSDKs(
        projectDirectory: URL,
        interactiveRunner: (any InteractiveCommandRunning)? = nil,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> VfoxBatchCommandResult {
        let normalizedProject = projectDirectory.standardizedFileURL
        guard Self.isExistingDirectory(normalizedProject) else {
            throw .ioError(
                path: normalizedProject.path,
                detail: "Project directory does not exist or is not a directory."
            )
        }

        let result = try await runExclusiveBatchCommand(
            title: "vfox install --all",
            target: normalizedProject.lastPathComponent,
            arguments: ["install", "--all", "--yes"],
            workingDirectory: normalizedProject.path,
            eventPlugin: nil,
            interactiveRunner: interactiveRunner,
            onInteractiveEvent: onInteractiveEvent
        )

        if !result.wasCancelled {
            try? stateStore?.recordRecentProject(path: normalizedProject.path, openedAt: nowProvider())
        }
        return result
    }

    /// Reinstalls an installed SDK version (`vfox install --reinstall --yes <plugin>@<version>`).
    @discardableResult
    public func reinstallVersion(
        plugin: String,
        version: String,
        interactiveRunner: (any InteractiveCommandRunning)? = nil,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> VfoxBatchCommandResult {
        try Self.validateIdentifier(plugin, label: "plugin")
        try Self.validateIdentifier(version, label: "version")
        let sdkSpec = "\(plugin)@\(version)"
        return try await runExclusiveBatchCommand(
            title: "vfox install --reinstall \(sdkSpec)",
            target: sdkSpec,
            arguments: ["install", "--reinstall", "--yes", sdkSpec],
            workingDirectory: paths.homeDirectoryURL.path,
            eventPlugin: plugin,
            interactiveRunner: interactiveRunner,
            onInteractiveEvent: onInteractiveEvent
        )
    }

    /// Executes an exclusive vfox batch/reinstall command and ALWAYS publishes `.vfoxInventoryChanged`
    /// on success, cancellation, AND command failure (reconciling partial installations or pre-download
    /// removals in vfox 1.1.1) while preserving the original error.
    private func runExclusiveBatchCommand(
        title: String,
        target: String?,
        arguments: [String],
        workingDirectory: String,
        eventPlugin: String?,
        interactiveRunner: (any InteractiveCommandRunning)?,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
    ) async throws(RackError) -> VfoxBatchCommandResult {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let commandLabel = "vfox \(arguments.joined(separator: " "))"

        do throws(RackError) {
            let result = try await engineCoordinator.runExclusive(
                engine: .vfox,
                title: title,
                target: target
            ) { _ throws(RackError) in
                let env = try self.runtimeSubprocessEnvironment()
                if let interactiveRunner {
                    let spec = InteractiveCommandSpec(
                        engine: .vfox,
                        taskTitle: title,
                        executablePath: self.paths.vfoxExecutableURL.path,
                        arguments: arguments,
                        environmentAdditions: env,
                        environmentRemovals: self.proxyEnvironmentRemovals,
                        workingDirectory: workingDirectory,
                        requiresElevationHint: false
                    )
                    let outcome = try await interactiveRunner.run(spec, onEvent: onInteractiveEvent)
                    if outcome.wasCancelled {
                        return VfoxBatchCommandResult(
                            arguments: arguments,
                            wasCancelled: true,
                            durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now))
                        )
                    }
                    if outcome.exitCode != 0 {
                        throw .commandFailed(
                            command: commandLabel,
                            exitCode: outcome.exitCode,
                            stderrSummary: "Interactive \(title) exited with status \(outcome.exitCode)."
                        )
                    }
                } else {
                    _ = try await self.runVfoxCommand(
                        arguments: arguments,
                        extraEnvironment: env,
                        workingDirectory: workingDirectory,
                        timeout: Self.installCommandTimeout
                    )
                }
                return VfoxBatchCommandResult(
                    arguments: arguments,
                    wasCancelled: false,
                    durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now))
                )
            }
            await eventBus.publish(.vfoxInventoryChanged(plugin: eventPlugin, timestamp: nowProvider()))
            return result
        } catch {
            await eventBus.publish(.vfoxInventoryChanged(plugin: eventPlugin, timestamp: nowProvider()))
            throw error
        }
    }

    /// Runs `vfox doctor --adopt [target]` to adopt unmanaged SDK directories into vfox receipts,
    /// then refreshes `doctorReport()` and broadcasts `.vfoxInventoryChanged`. On partial failure,
    /// performs best-effort inventory invalidation and diagnostic refresh before rethrowing the original error.
    @discardableResult
    public func adoptDoctorReceipts(target: String? = nil) async throws(RackError) -> VfoxDoctorReport {
        var mutableArguments = ["doctor", "--adopt"]
        if let rawTarget = Self.nonEmptyTrimmed(target) {
            try Self.validateIdentifier(rawTarget, label: "doctor adopt target")
            mutableArguments.append(rawTarget)
        }
        let arguments = mutableArguments

        do throws(RackError) {
            try await engineCoordinator.runExclusive(
                engine: .vfox,
                title: "vfox \(arguments.joined(separator: " "))",
                target: target
            ) { _ throws(RackError) in
                _ = try await self.runVfoxCommand(arguments: arguments)
            }
        } catch {
            await eventBus.publish(.vfoxInventoryChanged(plugin: nil, timestamp: nowProvider()))
            _ = try? await doctorReport()
            throw error
        }

        await eventBus.publish(.vfoxInventoryChanged(plugin: nil, timestamp: nowProvider()))
        return try await doctorReport()
    }

    /// Snapshot of SDK requirements discovered from `<projectDirectory>/.vfox.toml` (independent of
    /// whether the corresponding vfox plugin is currently installed).
    public struct ProjectManifest: Sendable, Equatable {
        public let hasManifestFile: Bool
        public let tools: [String: String]

        public init(hasManifestFile: Bool = false, tools: [String: String] = [:]) {
            self.hasManifestFile = hasManifestFile
            self.tools = tools
        }
    }

    /// Reads `<projectDirectory>/.vfox.toml` and parses `[tools]` requirements without running Lua hooks.
    public static func readProjectManifest(in projectDirectory: URL) -> ProjectManifest {
        let manifestURL = projectDirectory.standardizedFileURL.appendingPathComponent(".vfox.toml", isDirectory: false)
        let status = UnsafeDarwinBridge.inspectPath(manifestURL.path)
        guard status.exists, !Self.isExistingDirectory(manifestURL) else {
            return ProjectManifest(hasManifestFile: false, tools: [:])
        }
        guard let data = try? Data(contentsOf: manifestURL),
            let content = String(data: data, encoding: .utf8)
        else {
            return ProjectManifest(hasManifestFile: true, tools: [:])
        }
        return ProjectManifest(hasManifestFile: true, tools: parseVfoxTomlTools(from: content))
    }

    /// Parses simple `key = "version"` declarations under the `[tools]` table of a `.vfox.toml` file.
    public static func parseVfoxTomlTools(from contents: String) -> [String: String] {
        var inToolsSection = false
        var tools: [String: String] = [:]

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let trimmed = stripTOMLInlineComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let header = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                inToolsSection = (header == "tools")
                continue
            }

            guard inToolsSection, let equalsIndex = trimmed.firstIndex(of: "=") else { continue }
            let rawKey = trimmed[..<equalsIndex].trimmingCharacters(in: .whitespaces)
            let rawValue = trimmed[trimmed.index(after: equalsIndex)...].trimmingCharacters(in: .whitespaces)
            let key = unquoteTOMLValue(rawKey)
            let value = unquoteTOMLValue(rawValue)
            guard !key.isEmpty, !value.isEmpty else { continue }
            tools[key] = value
        }

        return tools
    }

    private static func stripTOMLInlineComment(_ line: String) -> String {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaped = false
        var result = ""
        for ch in line {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDoubleQuotes {
                result.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingleQuotes {
                inDoubleQuotes.toggle()
            } else if ch == "'" && !inDoubleQuotes {
                inSingleQuotes.toggle()
            } else if ch == "#" && !inDoubleQuotes && !inSingleQuotes {
                break
            }
            result.append(ch)
        }
        return result
    }

    private static func unquoteTOMLValue(_ raw: String) -> String {
        guard raw.count >= 2 else { return raw }
        if (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")) {
            return String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return raw
    }

    /// Generates an executable `0o700` Zsh verification script via `UnsafeDarwinBridge.createSecureFileAtomically`
    /// that verifies the active language runtime in a fresh Terminal session, self-deletes, and drops into an
    /// interactive login shell (`exec "${SHELL:-/bin/zsh}" -l`).
    public func generateVerificationScript(
        for plugin: String,
        expectedVersion: String? = nil,
        projectDirectory: URL? = nil,
        destinationDirectory: URL? = nil
    ) throws(RackError) -> URL {
        try Self.validateIdentifier(plugin, label: "plugin")

        let usesManagedVerifyDir = (destinationDirectory == nil)
        let targetDir = destinationDirectory ?? paths.cachesDirURL.appendingPathComponent("verify", isDirectory: true)
        let dirStatus = UnsafeDarwinBridge.inspectPath(targetDir.path)
        if dirStatus.exists && dirStatus.isSymlink {
            let linkTarget = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: targetDir.path)) ?? ""
            throw .configSymlinkDetected(path: targetDir.path, target: linkTarget)
        }
        if !dirStatus.exists {
            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            } catch {
                throw .ioError(path: targetDir.path, detail: error.localizedDescription)
            }
        }
        // Only tighten directory permissions on CmdRack's own managed verify directory;
        // never mutate permissions on a caller-supplied shared destination directory.
        if usesManagedVerifyDir {
            try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: targetDir.path)
        }

        let scriptName = "verify-\(plugin.lowercased())-\(UUID().uuidString.prefix(8).lowercased()).command"
        let scriptURL = targetDir.appendingPathComponent(scriptName, isDirectory: false)
        let versionCommand = Self.verificationCommand(for: plugin)

        var lines: [String] = [
            "#!/bin/zsh",
            "# CmdRack vfox verification script",
            "rm -f -- \(Self.posixSingleQuote(scriptURL.path))",
            "if [[ -r \"$HOME/.zshrc\" ]]; then",
            "  source \"$HOME/.zshrc\"",
            "fi",
        ]
        if let projectDirectory {
            let normalizedProject = projectDirectory.standardizedFileURL.path
            let quotedDir = Self.posixSingleQuote(normalizedProject)
            lines.append(
                "cd -- \(quotedDir) || { echo 'Failed to enter project directory.' >&2; exit 1; }"
            )
        }
        if let expectedVersion, let trimmedExpected = Self.nonEmptyTrimmed(expectedVersion) {
            lines.append("echo \(Self.posixSingleQuote("Verifying \(plugin) (expected \(trimmedExpected))..."))")
        } else {
            lines.append("echo \(Self.posixSingleQuote("Verifying \(plugin)..."))")
        }
        lines.append(versionCommand)
        lines.append("exec \"${SHELL:-/bin/zsh}\" -l")

        let scriptContent = lines.joined(separator: "\n") + "\n"
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: scriptURL.path,
            permissions: 0o700,
            contents: Data(scriptContent.utf8),
            fsyncBeforeRename: true
        )
        return scriptURL
    }

    /// Maps a `vfox` plugin name to its standard CLI version verification command.
    public static func verificationCommand(for plugin: String) -> String {
        switch plugin.lowercased() {
        case "nodejs", "node":
            "node -v"
        case "python", "python3":
            "python3 --version"
        case "java", "openjdk":
            "java -version"
        case "golang", "go":
            "go version"
        case "rust":
            "rustc --version"
        case "bun":
            "bun --version"
        case "maven":
            "mvn -v"
        case "gradle":
            "gradle --version"
        case "ruby":
            "ruby -v"
        case "php":
            "php -v"
        case "zig":
            "zig version"
        case "elixir":
            "elixir --version"
        case "dotnet":
            "dotnet --version"
        default:
            "vfox current"
        }
    }

    // MARK: - Parsers (Internal for Direct Unit Testing)

    /// Strips ANSI escape sequences and parses `vfox ls` tree output into `[plugin: [versions]]`.
    public static func parseVfoxListOutput(_ raw: String) -> [String: [String]] {
        let cleaned = stripANSI(raw)
        var result: [String: [String]] = [:]
        var currentPlugin: String?

        for rawLine in cleaned.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.lowercased().hasPrefix("all installed sdk") {
                continue
            }

            // Child version line: starts with `│` or leading indentation before `├──`/`└──`
            if rawLine.hasPrefix("│") || rawLine.hasPrefix(" ") || rawLine.hasPrefix("\t") {
                guard let plugin = currentPlugin else { continue }
                let versionToken = cleanVfoxTreeToken(line, stripActiveAnnotation: true)
                if !versionToken.isEmpty {
                    var versions = result[plugin] ?? []
                    if !versions.contains(versionToken) {
                        versions.append(versionToken)
                    }
                    result[plugin] = versions
                }
                continue
            }

            // Top-level plugin line: `├─┬nodejs` or `└──rust`
            if line.contains("├") || line.contains("└") || line.contains("┬") {
                let pluginName = cleanVfoxTreeToken(line, stripActiveAnnotation: false)
                if !pluginName.isEmpty {
                    currentPlugin = pluginName
                    if result[pluginName] == nil {
                        result[pluginName] = []
                    }
                }
            }
        }

        return result
    }

    /// Parses plain-text `vfox available` output (stripping ANSI codes) into `VfoxPluginRecord`s.
    public static func parseVfoxAvailableOutput(
        _ raw: String,
        registryURL: String,
        updatedAt: Date = Date()
    ) -> [VfoxPluginRecord] {
        let cleaned = stripANSI(raw)
        var records: [VfoxPluginRecord] = []
        var seen: Set<String> = []

        for rawLine in cleaned.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let upper = line.uppercased()
            if upper == "AVAILABLE PLUGINS" || upper.hasPrefix("NAME ") || line.allSatisfy({ $0 == "-" || $0 == "=" }) {
                continue
            }

            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let name = tokens.first, PlanOperation.isValidTarget(name) else {
                continue
            }

            var hasStatusMarker = false
            var homepage = ""
            var descriptionParts: [String] = []
            for token in tokens.dropFirst() {
                if token == "✓" || token == "✗" || token == "✔" || token == "✖" || token == "YES" || token == "NO" {
                    hasStatusMarker = true
                    continue
                }
                if homepage.isEmpty && (token.hasPrefix("http://") || token.hasPrefix("https://")) {
                    homepage = token
                } else {
                    descriptionParts.append(token)
                }
            }

            // Require a plugin-table status column or homepage URL so CLI footers like
            // `Use 'vfox add <plugin>' to install` are never parsed as plugins.
            guard hasStatusMarker || !homepage.isEmpty else {
                continue
            }
            guard seen.insert(name).inserted else { continue }

            let manifestURL = "\(registryURL)/\(name).json"
            records.append(
                VfoxPluginRecord(
                    name: name,
                    description: descriptionParts.joined(separator: " "),
                    homepage: homepage,
                    manifestURL: manifestURL,
                    registryURL: registryURL,
                    updatedAt: updatedAt
                )
            )
        }

        return records
    }

    /// Maps command errors whose stderr/detail indicates HTTP 403 / 429 / GitHub API rate limiting
    /// into `RackError.rateLimited(source:retryAfter:)`.
    internal static func mapRateLimitIfApplicable(_ error: RackError, plugin: String) -> RackError {
        let text: String
        switch error {
        case let .commandFailed(_, _, stderrSummary):
            text = stderrSummary
        case let .networkError(detail):
            text = detail
        case .rateLimited:
            return error
        default:
            return error
        }

        let lowered = text.lowercased()
        let hasHTTP429Status =
            text.firstMatch(
                of:
                    #/(?i)(?:\bhttp(?:/\d(?:\.\d)?)?\s+429\b|\bstatus(?:\s+code)?[:\s]+429\b|\b429\s+too\s+many\s+requests\b)/#
            ) != nil
        let isRateLimited =
            lowered.contains("rate limit")
            || lowered.contains("ratelimit")
            || lowered.contains("too many requests")
            || lowered.contains("http 403")
            || lowered.contains("status 403")
            || lowered.contains("403 forbidden")
            || lowered.contains("status code: 403")
            || hasHTTP429Status

        guard isRateLimited else {
            return error
        }

        let retryAfter = extractRetryAfterSeconds(from: text)
        return .rateLimited(source: "vfox:\(plugin)", retryAfter: retryAfter)
    }

    internal static func computePluginFingerprint(at pluginDir: URL) -> String {
        guard
            let enumerator = FileManager.default.enumerator(
                at: pluginDir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return "empty"
        }

        var luaCount = 0
        var luaTotalBytes: Int64 = 0
        var luaMaxMtimeMS: Int64 = 0

        var allCount = 0
        var allTotalBytes: Int64 = 0
        var allMaxMtimeMS: Int64 = 0

        for case let fileURL as URL in enumerator {
            guard
                let values = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
                ),
                values.isRegularFile == true
            else {
                continue
            }

            let size = Int64(values.fileSize ?? 0)
            let mtimeMS = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)

            allCount += 1
            allTotalBytes += size
            if mtimeMS > allMaxMtimeMS {
                allMaxMtimeMS = mtimeMS
            }

            if fileURL.pathExtension.lowercased() == "lua" {
                luaCount += 1
                luaTotalBytes += size
                if mtimeMS > luaMaxMtimeMS {
                    luaMaxMtimeMS = mtimeMS
                }
            }
        }

        if luaCount > 0 {
            return "lua-\(luaCount)-\(luaTotalBytes)-\(luaMaxMtimeMS)"
        }
        if allCount > 0 {
            return "files-\(allCount)-\(allTotalBytes)-\(allMaxMtimeMS)"
        }
        return "empty"
    }

    // MARK: - Private Helpers

    private func syncPluginCatalogViaCLI(
        registryAddress: String,
        indexEndpoint: String,
        priorSync: SyncStateRecord?,
        startedAt: ContinuousClock.Instant,
        clock: ContinuousClock,
        now: Date,
        initialError: RackError
    ) async throws(RackError) -> VfoxPluginCatalogSyncResult {
        do {
            let cliOutput = try await runVfoxCommand(arguments: ["available"])
            let records = Self.parseVfoxAvailableOutput(
                cliOutput.stdoutString,
                registryURL: registryAddress,
                updatedAt: now
            )
            try catalogStore.replaceVfoxPlugins(records)
            let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
            try catalogStore.upsertSyncState(
                SyncStateRecord(
                    source: .vfoxRegistry,
                    endpointURL: indexEndpoint,
                    etag: nil,
                    lastOKAt: now,
                    lastError: nil,
                    durationMS: durationMS,
                    recordCount: records.count,
                    schemaFallbackUsed: true
                )
            )
            await eventBus.publish(
                .catalogUpdated(source: .vfoxRegistry, recordCount: records.count, timestamp: now)
            )
            return VfoxPluginCatalogSyncResult(
                endpointURL: indexEndpoint,
                outcome: .fallbackCLI,
                recordCount: records.count,
                etag: nil,
                usedCLIFallback: true,
                durationMS: durationMS
            )
        } catch {
            recordPluginSyncFailure(
                indexEndpoint: indexEndpoint,
                priorSync: priorSync,
                error: initialError,
                durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now)),
                schemaFallbackUsed: true
            )
            throw error
        }
    }

    private func recordPluginSyncFailure(
        indexEndpoint: String,
        priorSync: SyncStateRecord?,
        error: RackError,
        durationMS: Int,
        schemaFallbackUsed: Bool
    ) {
        let message = CredentialRedactor.redact(error.errorDescription ?? error.code)
        if let priorSync, priorSync.endpointURL != indexEndpoint, priorSync.lastOKAt != nil {
            // Do not overwrite a previously healthy registry's endpoint/ETag when switching to a failing override.
            try? catalogStore.upsertSyncState(
                SyncStateRecord(
                    source: .vfoxRegistry,
                    endpointURL: priorSync.endpointURL,
                    etag: priorSync.etag,
                    lastOKAt: priorSync.lastOKAt,
                    lastError: message,
                    durationMS: durationMS,
                    recordCount: priorSync.recordCount,
                    schemaFallbackUsed: priorSync.schemaFallbackUsed
                )
            )
            return
        }
        let sameEndpoint = priorSync?.endpointURL == indexEndpoint
        try? catalogStore.upsertSyncState(
            SyncStateRecord(
                source: .vfoxRegistry,
                endpointURL: indexEndpoint,
                etag: sameEndpoint ? priorSync?.etag : nil,
                lastOKAt: sameEndpoint ? priorSync?.lastOKAt : nil,
                lastError: message,
                durationMS: durationMS,
                recordCount: sameEndpoint ? (priorSync?.recordCount ?? 0) : 0,
                schemaFallbackUsed: schemaFallbackUsed
            )
        )
    }

    private func performAddPluginLocked(name: String, sourceURL: URL?, alias: String?) async throws(RackError) {
        let env = try runtimeSubprocessEnvironment()
        let arguments: [String]
        let effectiveName = alias ?? name

        if let sourceURL {
            // Fail-closed: persist `custom` provenance *before* invoking `vfox add --source`.
            try provenanceVerifier.recordCustomSourceBeforeAdd(
                plugin: effectiveName,
                sourceURL: sourceURL.absoluteString
            )
            try customSourceRegistry.markCustomSource(plugin: effectiveName)
            arguments = ["add", "--source", sourceURL.absoluteString, "--alias", effectiveName]
        } else if let alias, !alias.isEmpty {
            arguments = ["add", "--alias", alias, name]
        } else {
            arguments = ["add", name]
        }

        _ = try await runVfoxCommand(arguments: arguments, extraEnvironment: env)
        if sourceURL == nil {
            _ = try? provenanceVerifier.trustInstalledPlugin(plugin: effectiveName, sourceKind: .official)
        }
    }

    private func executeAvailableHook(
        plugin: String,
        pluginDir: URL
    ) async throws(RackError) -> [VfoxAvailableVersionDTO] {
        try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin, pluginDirectory: pluginDir)
        let env = try runtimeSubprocessEnvironment()
        let spec = CommandSpec(
            executablePath: paths.vfoxExecutableURL.path,
            // Phase 0 Spike 2 locked option-first order:
            arguments: ["plugin", "run", "--json", "--timeout", "25s", pluginDir.path, "Available"],
            environmentAdditions: env,
            environmentRemovals: proxyEnvironmentRemovals,
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.availableHookTimeout,
            acceptedExitCodes: [0],
            outputByteLimit: CommandSpec.defaultOutputByteLimit
        )

        let output: CommandOutput
        do {
            output = try await commandRunner.run(spec)
        } catch {
            throw Self.mapRateLimitIfApplicable(error, plugin: plugin)
        }

        let trimmed = output.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "null" {
            return []
        }

        do {
            return try JSONDecoder().decode([VfoxAvailableVersionDTO].self, from: output.stdout)
        } catch {
            throw .jsonDecodeFailed(
                source: "vfox plugin run \(plugin) Available",
                detail: error.localizedDescription
            )
        }
    }

    private func resolveActiveScope(
        for plugin: String,
        current: VfoxCurrentSDK?,
        configuredSDKPath: String?
    ) -> String? {
        guard let current, let active = current.active, !active.isEmpty else {
            return nil
        }
        guard current.scope == "project" else {
            return current.scope
        }
        // When a project requires an uninstalled (or different) version and vfox falls back to a global version,
        // never mislabel the active fallback version as `"project"`.
        let matchesRequiredProject =
            current.installed && (current.required == nil || current.required == active)
        if matchesRequiredProject {
            return "project"
        }
        let candidateRoots = [
            paths.vfoxSDKsDirURL(configuredSDKPath: configuredSDKPath),
            paths.vfoxSDKsDirURL(configuredSDKPath: nil),
        ]
        for root in candidateRoots {
            let globalSymlink = root.appendingPathComponent(plugin, isDirectory: false)
            if let linkTarget = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: globalSymlink.path) {
                let targetComponent = URL(fileURLWithPath: linkTarget).lastPathComponent
                if targetComponent == "v-\(active)" || targetComponent == active {
                    return "global"
                }
            }
        }
        return nil
    }

    /// Authoritatively determines whether `plugin` has zero installed versions using `vfox config --list`
    /// (`storage.sdkPath` / `$VFOX_HOME/cache` / `$HOME/.vfox/cache` / `$HOME/.version-fox/cache`) and
    /// `vfox list <plugin>`. Returns `false` conservatively if discovery fails so existing installs are never
    /// overwritten with an unintended global default.
    private func hasConfirmedZeroInstalledVersions(for plugin: String) async -> Bool {
        let config = try? await readConfig()
        let onDisk = scanInstalledSDKVersionsOnDisk(configuredSDKPath: config?.sdkPath)[plugin] ?? []
        if !onDisk.isEmpty {
            return false
        }

        if let listOutput = try? await runVfoxCommand(arguments: ["list", plugin], acceptedExitCodes: [0, 1]) {
            let cleaned = Self.stripANSI(listOutput.stdoutString + "\n" + listOutput.stderrString)
            let lowered = cleaned.lowercased()
            if listOutput.exitCode == 1 {
                if lowered.contains("no available version")
                    || lowered.contains("don't have any")
                    || lowered.contains("not installed")
                {
                    return true
                }
                return false
            }
            let versionLines =
                cleaned
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return versionLines.isEmpty
        }

        // `vfox list <plugin>` unavailable: allow authoritative disk-root result only if `readConfig()` succeeded
        // and `currentSDKs()` (when reachable) does not report an installed version.
        guard config != nil else {
            return false
        }
        if let currentList = try? await currentSDKs(),
            let entry = currentList.first(where: { $0.sdk == plugin }),
            entry.installed
        {
            return false
        }
        return true
    }

    private func discoverInstalledPluginDirectories() -> [String: URL] {
        var discovered: [String: URL] = [:]
        // Scan legacy first so primary `$VFOX_HOME/plugin` takes precedence on overlap.
        for root in [paths.vfoxLegacyPluginsDirURL, paths.vfoxPluginsDirURL] {
            guard Self.isExistingDirectory(root),
                let children = try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                continue
            }
            for child in children where Self.isExistingDirectory(child) {
                discovered[child.lastPathComponent] = child
            }
        }
        return discovered
    }

    private func scanInstalledSDKVersionsOnDisk(configuredSDKPath: String?) -> [String: [String]] {
        var roots: [URL] = []
        if let configuredSDKPath, let trimmed = Self.nonEmptyTrimmed(configuredSDKPath) {
            roots.append(paths.vfoxSDKsDirURL(configuredSDKPath: trimmed))
        }
        // `$VFOX_HOME/cache` (sibling of `paths.vfoxPluginsDirURL`)
        let vfoxHomeCache = paths.vfoxPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        roots.append(vfoxHomeCache)
        // Default `$HOME/.vfox/cache`
        let defaultCache = paths.vfoxConfigRootDirURL.appendingPathComponent("cache", isDirectory: true)
        if defaultCache.standardizedFileURL.path != vfoxHomeCache.standardizedFileURL.path {
            roots.append(defaultCache)
        }
        // Legacy `$HOME/.version-fox/cache`
        let legacyCache = paths.vfoxLegacyPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        if !roots.contains(where: { $0.standardizedFileURL.path == legacyCache.standardizedFileURL.path }) {
            roots.append(legacyCache)
        }
        // Default `$HOME/.vfox/sdks` (only non-symlink plugin directories, since vfox puts symlinks for active SDKs)
        let defaultSDKs = paths.vfoxSDKsDirURL(configuredSDKPath: nil)
        if !roots.contains(where: { $0.standardizedFileURL.path == defaultSDKs.standardizedFileURL.path }) {
            roots.append(defaultSDKs)
        }

        var versionsByPlugin: [String: [String]] = [:]
        let excludedChildNames: Set<String> = ["bin", "lib", "include", "share", "libexec", "man"]

        for root in roots {
            guard Self.isExistingDirectory(root),
                let pluginDirs = try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                continue
            }

            for pluginDir in pluginDirs {
                let status = UnsafeDarwinBridge.inspectPath(pluginDir.path)
                guard status.exists, !status.isSymlink, Self.isExistingDirectory(pluginDir) else {
                    continue
                }
                let pluginName = pluginDir.lastPathComponent
                guard
                    let versionDirs = try? FileManager.default.contentsOfDirectory(
                        at: pluginDir,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )
                else {
                    continue
                }

                var discoveredVersions: [String] = []
                for versionDir in versionDirs where Self.isExistingDirectory(versionDir) {
                    let rawName = versionDir.lastPathComponent
                    if excludedChildNames.contains(rawName.lowercased()) {
                        continue
                    }
                    let normalizedVersion: String =
                        if rawName.hasPrefix("v-") && rawName.count > 2 {
                            String(rawName.dropFirst(2))
                        } else {
                            rawName
                        }
                    discoveredVersions.append(normalizedVersion)
                }

                if !discoveredVersions.isEmpty {
                    let sorted = discoveredVersions.sorted()
                    versionsByPlugin[pluginName] = Self.mergeUniqueOrdered(
                        versionsByPlugin[pluginName] ?? [],
                        sorted
                    )
                }
            }
        }

        return versionsByPlugin
    }

    private func runVfoxScopedHookMutation(
        descriptor: TypedCommandDescriptor,
        extraEnvironment: [String: String] = [:]
    ) async throws(RackError) -> CommandOutput {
        let resolvedProxy = try resolveProxyConfig(explicit: nil)
        return try await CommandEnvironmentBuilder.withPreparedEnvironment(
            for: descriptor,
            paths: paths,
            processRole: processRole,
            proxyConfig: resolvedProxy,
            extraEnvironment: extraEnvironment
        ) { prepared throws(RackError) in
            var mergedAdditions = prepared.environment
            if let githubToken = Self.nonEmptyTrimmed(paths.environment["GITHUB_TOKEN"]) {
                mergedAdditions["GITHUB_TOKEN"] = githubToken
            }
            let spec = descriptor.toCommandSpec(
                environmentAdditions: mergedAdditions,
                environmentRemovals: prepared.removals.union(proxyEnvironmentRemovals)
            )
            return try await self.commandRunner.run(spec)
        }
    }

    private static func isTrustedOfficial(plugin: String, verifier: VfoxProvenanceVerifier) -> Bool {
        guard let record = try? verifier.store.record(for: plugin) else { return false }
        return record.sourceKind == .official && record.trustedTreeSHA256 != nil
    }

    private func runVfoxCommand(
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        workingDirectory: String? = nil,
        acceptedExitCodes: Set<Int32> = [0],
        timeout: Duration = VfoxService.standardCommandTimeout
    ) async throws(RackError) -> CommandOutput {
        var env = try runtimeSubprocessEnvironment()
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        let spec = CommandSpec(
            executablePath: paths.vfoxExecutableURL.path,
            arguments: arguments,
            environmentAdditions: env,
            environmentRemovals: proxyEnvironmentRemovals,
            workingDirectory: workingDirectory ?? paths.homeDirectoryURL.path,
            timeout: timeout,
            acceptedExitCodes: acceptedExitCodes,
            outputByteLimit: CommandSpec.defaultOutputByteLimit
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

    private func runtimeSubprocessEnvironment() throws(RackError) -> [String: String] {
        var env: [String: String] = [:]
        if let proxySyncService {
            let config = try proxySyncService.currentEffectiveProxyConfig()
            env = proxySyncService.runtimeEnvironment(for: config)
        }
        if let githubToken = Self.nonEmptyTrimmed(paths.environment["GITHUB_TOKEN"]) {
            env["GITHUB_TOKEN"] = githubToken
        }
        return env
    }

    private static func decodeRegistryIndex(from data: Data) throws(RackError) -> [VfoxRegistryIndexEntryDTO] {
        do {
            return try JSONDecoder().decode([VfoxRegistryIndexEntryDTO].self, from: data)
        } catch {
            throw .jsonDecodeFailed(source: "vfox index.json", detail: error.localizedDescription)
        }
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

    private static func validateIdentifier(_ raw: String, label: String) throws(RackError) {
        guard PlanOperation.isValidTarget(raw) else {
            throw .commandFailed(
                command: "vfox",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary:
                    "Invalid \(label) identifier '\(CredentialRedactor.sanitizeUntrustedText(raw, maxLength: 64))'."
            )
        }
    }

    private static func isValidConfigKey(_ key: String) -> Bool {
        guard !key.isEmpty, !key.hasPrefix("-") else { return false }
        for scalar in key.unicodeScalars {
            let v = scalar.value
            let allowed =
                (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "."
                || scalar == "_"
                || scalar == "-"
            if !allowed {
                return false
            }
        }
        return true
    }

    private static func isExistingDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]) else {
            return false
        }
        return values.isDirectory == true
    }

    private static func normalizedRegistryAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func stripANSI(_ text: String) -> String {
        text
            .replacing(#/\u{1B}\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\)/#, with: "")
            .replacing(#/\u{1B}\[[0-?]*[ -/]*[@-~]/#, with: "")
    }

    private static func cleanVfoxTreeToken(_ line: String, stripActiveAnnotation: Bool) -> String {
        let treeGlyphs: Set<Character> = ["│", "├", "└", "─", "┬", " ", "\t"]
        let dropped = line.drop { treeGlyphs.contains($0) }
        var token = String(dropped).trimmingCharacters(in: .whitespacesAndNewlines)
        if stripActiveAnnotation {
            if let arrowRange = token.range(of: "<-") {
                token = String(token[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if token.hasSuffix("*") {
                token.removeLast()
                token = token.trimmingCharacters(in: .whitespaces)
            }
            if let firstPart = token.split(whereSeparator: \.isWhitespace).first {
                token = String(firstPart)
            }
        }
        return token
    }

    private static func extractRetryAfterSeconds(from text: String) -> Int? {
        if let match = text.firstMatch(of: #/(?i)retry[- ]after[:\s=]+(\d+)/#),
            let seconds = Int(match.output.1)
        {
            return seconds
        }
        if let match = text.firstMatch(of: #/(?i)retry in (\d+)\s*(?:s|sec|seconds)/#),
            let seconds = Int(match.output.1)
        {
            return seconds
        }
        return nil
    }

    private static func mergeUniqueOrdered(_ existing: [String], _ additions: [String]) -> [String] {
        var merged = existing
        for item in additions where !merged.contains(item) {
            merged.append(item)
        }
        return merged
    }

    private static func posixSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func redactedStderrSummary(from output: CommandOutput) -> String {
        let cleaned = CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(output.stderrString),
            maxLength: 500
        )
        return cleaned.isEmpty ? "Command exited with status \(output.exitCode)." : cleaned
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let millis = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        return max(0, Int(millis))
    }
}

// MARK: - Internal Wire DTOs

private struct VfoxRegistryIndexEntryDTO: Decodable, Sendable {
    let name: String
    let desc: String?
    let description: String?
    let homepage: String?
    let manifestUrl: String?
    let manifestURLSnake: String?

    enum CodingKeys: String, CodingKey {
        case name
        case desc
        case description
        case homepage
        case manifestUrl
        case manifestURLSnake = "manifest_url"
    }

    var resolvedDescription: String {
        desc ?? description ?? ""
    }

    func resolvedManifestURL(registryAddress: String) -> String {
        if let url = manifestUrl, !url.isEmpty {
            return url
        }
        if let url = manifestURLSnake, !url.isEmpty {
            return url
        }
        return "\(registryAddress)/\(name).json"
    }
}

private struct VfoxCurrentWireDTO: Decodable, Sendable {
    let sdks: [VfoxCurrentSDK]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sdks = try container.decodeIfPresent([VfoxCurrentSDK].self, forKey: .sdks) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case sdks
    }
}

private struct VfoxDoctorWireDTO: Decodable, Sendable {
    let ok: Bool
    let findings: [VfoxDoctorFinding]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.findings = try container.decodeIfPresent([VfoxDoctorFinding].self, forKey: .findings) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case findings
    }
}
