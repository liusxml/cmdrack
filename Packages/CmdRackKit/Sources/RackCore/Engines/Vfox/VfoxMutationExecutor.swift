public import Foundation

extension VfoxService {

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

                // Fail-closed provenance gate BEFORE plugin-loading `list`, `install`, or `use -g`.
                try self.provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)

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
                    try self.provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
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
            try self.provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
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
            try self.provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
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
            try self.provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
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
            try self.provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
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
            try self.provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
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

        try provenanceVerifier.verifyAllInstalledPlugins()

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
        try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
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

}
