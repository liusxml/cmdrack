public import Foundation

extension VfoxService {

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

    internal func performAddPluginLocked(name: String, sourceURL: URL?, alias: String?) async throws(RackError) {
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

    internal func executeAvailableHook(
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

}
