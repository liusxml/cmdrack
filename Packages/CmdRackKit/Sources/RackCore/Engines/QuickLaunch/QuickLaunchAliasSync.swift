public import Foundation

extension QuickLaunchEngine {
    // MARK: - 2. Cask Inventory Event Handling & Orphan Cleanup

    /// Starts an asynchronous listener on `RackEventBus` that processes `.caskInventoryChanged` events.
    public func startListening(
        to eventBus: RackEventBus,
        syncShellConfig: Bool = true
    ) -> Task<Void, Never> {
        Task {
            let stream = await eventBus.subscribe()
            for await event in stream {
                guard !Task.isCancelled else { break }
                if case let .caskInventoryChanged(payload) = event {
                    _ = try? await self.handleCaskInventoryChanged(payload, syncShellConfig: syncShellConfig)
                }
            }
        }
    }

    /// Reacts to `CaskInventoryChanged`:
    /// - Removes `.autoCask` aliases for uninstalled Casks (strictly preserving `.manual` aliases).
    /// - Generates or updates `.autoCask` aliases ONLY for Casks with `.app` artifacts (`appPaths`).
    /// - Syncs terminal functions via `ShellConfigStore` when enabled and changes occurred.
    @discardableResult
    public func handleCaskInventoryChanged(
        _ event: CaskInventoryChanged,
        syncShellConfig: Bool = true
    ) async throws(RackError) -> CaskAliasSyncSummary {
        var created: [LaunchAlias] = []
        var updated: [LaunchAlias] = []
        var removed: [LaunchAlias] = []
        var skippedNonAppTokens: [String] = []

        // 1. Prune `.autoCask` aliases for uninstalled Casks (strictly preserving `.manual`).
        for token in event.uninstalledTokens {
            let existingForToken = try stateStore.launchAliases(forCaskToken: token)
            let autoToRemove = existingForToken.filter { $0.origin == .autoCask }
            if !autoToRemove.isEmpty {
                try stateStore.deleteAutoCaskAliases(forCaskToken: token)
                removed.append(contentsOf: autoToRemove)
            }
        }

        // Reload remaining aliases so collision checks reflect the latest state (including all `.manual` aliases).
        var currentAliases = try stateStore.listLaunchAliases(enabledOnly: false)
        var takenAliasNames = Set(currentAliases.map { $0.alias.lowercased() })

        // 2. Process installed & upgraded Casks (only those with `.app` artifacts).
        var upsertTokens: [String] = []
        var seenTokens: Set<String> = []
        for token in event.installedTokens + event.upgradedTokens where seenTokens.insert(token).inserted {
            upsertTokens.append(token)
        }

        let timestamp = event.timestamp
        for token in upsertTokens {
            let existingAutoForToken = currentAliases.filter { $0.caskToken == token && $0.origin == .autoCask }

            guard let record = try catalogStore.installedRecord(kind: .cask, token: token) else {
                skippedNonAppTokens.append(token)
                continue
            }

            let appPaths = record.appPaths.filter { $0.lowercased().hasSuffix(".app") }
            guard !appPaths.isEmpty else {
                if !existingAutoForToken.isEmpty {
                    try stateStore.deleteAutoCaskAliases(forCaskToken: token)
                    removed.append(contentsOf: existingAutoForToken)
                    currentAliases.removeAll { $0.caskToken == token && $0.origin == .autoCask }
                }
                skippedNonAppTokens.append(token)
                continue
            }

            let resolvedApps = appPaths.map { rawPath in
                Self.readAppBundleRecord(at: URL(fileURLWithPath: rawPath).standardizedFileURL)
            }

            // Reconcile existing `.autoCask` aliases by stable identity:
            // (1) exact normalized targetPath -> (2) matching bundleID -> (3) single-app rename under same caskToken.
            var remainingExisting = existingAutoForToken
            var matchedPairs: [(existing: LaunchAlias, app: InstalledAppRecord)] = []
            var unmatchedApps: [InstalledAppRecord] = []

            for app in resolvedApps {
                if let matchIdx = remainingExisting.firstIndex(where: {
                    URL(fileURLWithPath: $0.targetPath).standardizedFileURL.path == app.path
                }) {
                    matchedPairs.append((remainingExisting.remove(at: matchIdx), app))
                } else {
                    unmatchedApps.append(app)
                }
            }

            var stillUnmatchedApps: [InstalledAppRecord] = []
            for app in unmatchedApps {
                if let bundleID = app.bundleID,
                    !bundleID.isEmpty,
                    let matchIdx = remainingExisting.firstIndex(where: { $0.bundleID == bundleID })
                {
                    matchedPairs.append((remainingExisting.remove(at: matchIdx), app))
                } else {
                    stillUnmatchedApps.append(app)
                }
            }

            if stillUnmatchedApps.count == 1 && remainingExisting.count == 1 {
                matchedPairs.append((remainingExisting.removeFirst(), stillUnmatchedApps.removeFirst()))
            }

            for pair in matchedPairs {
                let existing = pair.existing
                let appRecord = pair.app
                let refreshed = LaunchAlias(
                    id: existing.id,
                    alias: existing.alias,
                    targetPath: appRecord.path,
                    bundleID: appRecord.bundleID ?? existing.bundleID,
                    caskToken: token,
                    origin: .autoCask,
                    enabled: existing.enabled,
                    syncTerminalFunc: existing.syncTerminalFunc,
                    createdAt: existing.createdAt,
                    updatedAt: timestamp
                )
                try stateStore.upsertLaunchAlias(refreshed)
                updated.append(refreshed)
            }

            // Prune retired `.autoCask` aliases no longer present in the upgraded Cask (manual aliases untouched).
            for retired in remainingExisting {
                try stateStore.deleteLaunchAlias(id: retired.id)
                takenAliasNames.remove(retired.alias.lowercased())
                currentAliases.removeAll { $0.id == retired.id }
                removed.append(retired)
            }

            for appRecord in stillUnmatchedApps {
                guard
                    let suggested = Self.suggestAlias(
                        forAppName: appRecord.name,
                        existingAliases: takenAliasNames
                    )
                else {
                    continue
                }

                let newAlias = LaunchAlias(
                    alias: suggested,
                    targetPath: appRecord.path,
                    bundleID: appRecord.bundleID,
                    caskToken: token,
                    origin: .autoCask,
                    enabled: true,
                    syncTerminalFunc: true,
                    createdAt: timestamp,
                    updatedAt: timestamp
                )
                try stateStore.upsertLaunchAlias(newAlias)
                takenAliasNames.insert(suggested.lowercased())
                currentAliases.append(newAlias)
                created.append(newAlias)
            }
        }

        _ = try refreshIndex(rescanApplications: true)

        let hasChanges = !created.isEmpty || !updated.isEmpty || !removed.isEmpty
        if hasChanges {
            pendingShellSync = true
        }
        var shellSynced = false
        if (hasChanges || pendingShellSync) && syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: timestamp)
            pendingShellSync = false
            shellSynced = true
        }

        return CaskAliasSyncSummary(
            created: created,
            updated: updated,
            removed: removed,
            skippedNonAppTokens: skippedNonAppTokens,
            shellSynced: shellSynced
        )
    }

    /// Removes orphaned `.autoCask` aliases whose target `.app` or `Caskroom/<token>` no longer exists,
    /// strictly preserving all `.manual` aliases.
    @discardableResult
    public func pruneOrphanedAutoCaskAliases(
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) -> [LaunchAlias] {
        let autoAliases = try stateStore.listLaunchAliases(origin: .autoCask, enabledOnly: false)
        let fileManager = FileManager.default
        let caskroomExists = fileManager.fileExists(atPath: paths.homebrewCaskroomURL.path)
        var removed: [LaunchAlias] = []

        for alias in autoAliases {
            let appExists = fileManager.fileExists(atPath: alias.targetPath)
            var caskroomMissing = false
            if let token = alias.caskToken, caskroomExists {
                let tokenDir = paths.homebrewCaskroomURL.appendingPathComponent(token, isDirectory: true)
                if !fileManager.fileExists(atPath: tokenDir.path) {
                    caskroomMissing = true
                }
            }

            if !appExists || caskroomMissing {
                try stateStore.deleteLaunchAlias(id: alias.id)
                removed.append(alias)
            }
        }

        if !removed.isEmpty {
            pendingShellSync = true
            _ = try refreshIndex(rescanApplications: false)
        }

        if (!removed.isEmpty || pendingShellSync) && syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }

        return removed
    }

}
