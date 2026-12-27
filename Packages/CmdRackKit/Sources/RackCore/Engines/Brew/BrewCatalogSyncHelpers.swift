import Foundation

extension BrewService {

    // MARK: - Private Sync Helpers

    internal func syncCatalogSource(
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
        guard let endpointURL = URL(string: endpointString, encodingInvalidCharacters: false),
            let scheme = endpointURL.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            endpointURL.host != nil
        else {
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
        var notModifiedETag: String?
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
                notModifiedETag = Self.nonEmptyTrimmed(result.etag) ?? priorETag
                downloadResult = nil
            } else {
                downloadResult = result
            }
        } catch {
            if priorETag != nil, Self.isHTTP304Error(error) {
                notModifiedETag = priorETag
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
            let currentSync = try catalogStore.syncState(for: source)
            let currentCount = try catalogStore.catalogCount(kind: kind)
            let preservedETag = notModifiedETag ?? priorETag
            if currentSync?.endpointURL == endpointString {
                try catalogStore.upsertSyncState(
                    SyncStateRecord(
                        source: source,
                        endpointURL: endpointString,
                        etag: preservedETag,
                        lastOKAt: now,
                        lastError: nil,
                        durationMS: durationMS,
                        recordCount: currentCount,
                        schemaFallbackUsed: false
                    )
                )
            }
            return BrewCatalogSourceSyncResult(
                source: source,
                endpointURL: endpointString,
                outcome: .notModified,
                recordCount: currentCount,
                etag: preservedETag,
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
        // Clear stored ETag when a 200 replacement omits ETag (never carry stale ETag onto a new payload).
        let resolvedETag = Self.nonEmptyTrimmed(downloadResult.etag)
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

    internal func recordSyncFailure(
        source: SyncSource,
        endpointURL: String,
        priorSync: SyncStateRecord?,
        error: RackError,
        durationMS: Int
    ) {
        let message = CredentialRedactor.redact(error.errorDescription ?? error.code)
        if let priorSync, priorSync.endpointURL != endpointURL, priorSync.lastOKAt != nil {
            // Preserve the last healthy mirror's endpoint/ETag when a failing override is attempted.
            try? catalogStore.upsertSyncState(
                SyncStateRecord(
                    source: source,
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
        let sameEndpoint = priorSync?.endpointURL == endpointURL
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

}
