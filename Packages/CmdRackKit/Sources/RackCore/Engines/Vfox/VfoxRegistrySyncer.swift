import Foundation

extension VfoxService {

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

    internal func syncPluginCatalogSerialized(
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

    // MARK: - Private Helpers

    internal func syncPluginCatalogViaCLI(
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

    internal func recordPluginSyncFailure(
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

}
