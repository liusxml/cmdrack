public import Foundation

// MARK: - ProxySyncService

/// Unified cross-engine proxy synchronization service for Homebrew 7.x (`brew.env`),
/// `vfox` 1.1.x (`vfox config`), and CmdRack's own subprocess / HTTP execution environment.
public struct ProxySyncService: Sendable {
    public typealias SystemProxyProvider = @Sendable () -> UnsafeDarwinBridge.SystemProxySettings?

    public static let vfoxCommandTimeout: Duration = .seconds(15)

    /// All 8 managed lowercase/uppercase proxy environment variable keys stripped before overlaying active settings.
    public static let managedProxyEnvironmentKeys: Set<String> = [
        "http_proxy",
        "HTTP_PROXY",
        "https_proxy",
        "HTTPS_PROXY",
        "all_proxy",
        "ALL_PROXY",
        "no_proxy",
        "NO_PROXY",
    ]

    internal static let supportedManualSchemes: Set<String> = ["http", "https"]

    public let paths: AppPaths
    internal let commandRunner: any CommandRunning
    internal let stateStore: StateStore?
    internal let eventBus: RackEventBus?
    internal let systemProxyProvider: SystemProxyProvider
    internal let nowProvider: @Sendable () -> Date
    internal let vfoxProxyCache: ObservedVfoxProxyCache
    internal let applySerializer: PathAsyncFIFOSerializer

    public init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        stateStore: StateStore? = nil,
        eventBus: RackEventBus? = nil,
        systemProxyProvider: @escaping SystemProxyProvider = UnsafeDarwinBridge.readSystemProxySettings,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.commandRunner = commandRunner
        self.stateStore = stateStore
        self.eventBus = eventBus
        self.systemProxyProvider = systemProxyProvider
        self.nowProvider = nowProvider
        self.vfoxProxyCache = ObservedVfoxProxyCache()
        self.applySerializer = PathAsyncFIFOSerializer()
    }

    // MARK: - Native SSOT Reading & System Override Detection

    /// Parses the flat `key = value` output of `vfox config --list` without requiring a YAML parser.
    public static func parseVfoxConfigList(_ output: String) -> [String: String] {
        var values: [String: String] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            guard let eqIndex = rawLine.firstIndex(of: "=") else {
                continue
            }
            let key = rawLine[..<eqIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            let value = rawLine[rawLine.index(after: eqIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
            values[key] = value
        }
        return values
    }

    /// Reads native `brew.env`, `vfox config --list`, macOS system proxy settings, and system-level
    /// `brew.env` override warnings directly from their authoritative sources.
    public func readNativeSnapshot() async throws(RackError) -> ProxySyncSnapshot {
        let brewEnvConfig = try BrewEnvPatcher.readProxyConfig(from: paths.authoritativeBrewEnvURL)
        let vfoxRead = await queryVfoxProxyState()
        if vfoxRead.available {
            vfoxProxyCache.update(enabled: vfoxRead.enabled, url: vfoxRead.url)
        }

        let systemProxy = systemProxyProvider()
        let warnings = detectSystemOverrideWarnings()
        let systemEnvTakesPriority = isSystemEnvPriorityEnabled(warnings: warnings)
        let storedMode = try readStoredProxyMode()

        let resolved = Self.resolveEffectiveConfig(
            storedMode: storedMode,
            brewEnvConfig: brewEnvConfig,
            vfoxProxyEnabled: vfoxRead.enabled,
            vfoxProxyURL: vfoxRead.url,
            systemProxy: systemProxy
        )

        return ProxySyncSnapshot(
            mode: resolved.mode,
            effectiveConfig: resolved.effectiveConfig,
            brewEnvConfig: brewEnvConfig,
            vfoxProxyEnabled: vfoxRead.enabled,
            vfoxProxyURL: vfoxRead.url,
            vfoxConfigAvailable: vfoxRead.available,
            systemProxy: systemProxy,
            systemOverrideWarnings: warnings,
            systemEnvTakesPriority: systemEnvTakesPriority
        )
    }

    /// Inspects read-only system `brew.env` locations (`/etc/homebrew/brew.env` and
    /// `$HOMEBREW_PREFIX/etc/homebrew/brew.env`) and `HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY`
    /// without mutating any system file.
    public func detectSystemOverrideWarnings() -> [SystemBrewEnvOverrideWarning] {
        let envTakesPriority = paths.environment["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1"
        var warnings: [SystemBrewEnvOverrideWarning] = []

        for url in paths.systemBrewEnvURLs {
            guard let entries = try? BrewEnvPatcher.readEntries(from: url), !entries.isEmpty else {
                continue
            }
            let filePriority = entries["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1"
            let takesPriority = envTakesPriority || filePriority
            let proxyKeysFound = entries.keys
                .filter { BrewEnvPatcher.systemOverrideProxyKeys.contains($0) && !(entries[$0] ?? "").isEmpty }
                .sorted()

            if !proxyKeysFound.isEmpty || takesPriority {
                warnings.append(
                    SystemBrewEnvOverrideWarning(
                        filePath: url.path,
                        overridingKeys: proxyKeysFound,
                        systemEnvTakesPriority: takesPriority
                    )
                )
            }
        }

        if warnings.isEmpty && envTakesPriority {
            warnings.append(
                SystemBrewEnvOverrideWarning(
                    filePath: paths.systemEtcBrewEnvURL.path,
                    overridingKeys: [],
                    systemEnvTakesPriority: true
                )
            )
        }

        return warnings
    }

    // MARK: - Runtime Subprocess Environment Computation

    /// Computes the subprocess environment additions (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`
    /// and uppercase equivalents) for `config` without writing anything to disk.
    public func runtimeEnvironment(for config: ProxyConfig) -> [String: String] {
        switch config.mode {
        case .disabled:
            return [:]
        case .system:
            return Self.runtimeEnvironment(fromSystemSettings: systemProxyProvider())
        case .manual:
            return Self.runtimeEnvironment(
                httpProxy: config.httpProxy,
                httpsProxy: config.httpsProxy,
                allProxy: config.allProxy,
                noProxy: config.noProxy
            )
        }
    }

    /// Returns both explicit proxy key removals and active proxy additions for subprocess execution.
    public func runtimeEnvironmentMutation(for config: ProxyConfig) -> RuntimeEnvironmentMutation {
        RuntimeEnvironmentMutation(
            removals: Self.managedProxyEnvironmentKeys,
            additions: runtimeEnvironment(for: config)
        )
    }

    /// Strips all managed proxy keys from `baseEnvironment` before overlaying active proxy keys for `config`,
    /// preserving all unrelated environment variables.
    public func applyingRuntimeEnvironment(
        for config: ProxyConfig,
        to baseEnvironment: [String: String]
    ) -> [String: String] {
        var result = baseEnvironment
        let mutation = runtimeEnvironmentMutation(for: config)
        for key in mutation.removals {
            result.removeValue(forKey: key)
        }
        for (key, value) in mutation.additions {
            result[key] = value
        }
        return result
    }

    /// Asynchronously resolves the authoritative effective `ProxyConfig` across `StateStore`,
    /// native `brew.env`, live `vfox config --list`, and macOS system proxy settings.
    public func effectiveProxyConfig() async throws(RackError) -> ProxyConfig {
        try await readNativeSnapshot().effectiveConfig
    }

    /// Synchronously resolves the current effective `ProxyConfig` using the shared resolution logic
    /// and the latest cached `vfox` observation (suitable for `EphemeralHTTPFetcher.defaultProxyProvider`).
    public func currentEffectiveProxyConfig() throws(RackError) -> ProxyConfig {
        let storedMode = try readStoredProxyMode()
        let brewEnvConfig = try BrewEnvPatcher.readProxyConfig(from: paths.authoritativeBrewEnvURL)
        let cachedVfox = vfoxProxyCache.read()
        return Self.resolveEffectiveConfig(
            storedMode: storedMode,
            brewEnvConfig: brewEnvConfig,
            vfoxProxyEnabled: cachedVfox.enabled,
            vfoxProxyURL: cachedVfox.url,
            systemProxy: systemProxyProvider()
        ).effectiveConfig
    }

    // MARK: - Applying Proxy Configuration

    /// Applies `config` serially across overlapping callers according to CmdRack's unified proxy contract:
    /// - `.disabled`: strips proxy keys from `brew.env` and unsets `vfox` proxy keys with rollback on partial failure.
    /// - `.system`: computes runtime subprocess ENV from macOS system proxy without persisting to `brew.env` or `vfox`.
    /// - `.manual`: validates schemes & `no_proxy` FIRST (blocking `socks5://` / `socks5h://` / `socks://` for `vfox`
    ///   before mutating either file), patches `brew.env` (`0o600` + backup), configures `vfox`, tightens
    ///   `$HOME/.vfox/config.yaml` to `0o600` immediately after writing credentials (before `proxy.enable`),
    ///   rolls back on partial failure, updates `StateStore`, and publishes `.proxyConfigChanged`.
    @discardableResult
    public func apply(
        _ config: ProxyConfig,
        syncVfox: Bool = true
    ) async throws(RackError) -> ProxyApplyResult {
        try await applySerializer.withLock { () async throws(RackError) in
            try await self.applySerialized(config, syncVfox: syncVfox)
        }
    }

}
