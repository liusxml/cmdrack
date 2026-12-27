public import Foundation

extension ProxySyncService {
    // MARK: - Private Serialized Apply & Rollback

    internal struct PreMutationBrewEnvState {
        let existed: Bool
        let rawData: Data
        let permissions: UInt16
    }

    internal struct ObservedVfoxState {
        let available: Bool
        let enabled: Bool
        let url: String?
    }

    internal func applySerialized(
        _ config: ProxyConfig,
        syncVfox: Bool
    ) async throws(RackError) -> ProxyApplyResult {
        let now = nowProvider()
        let warnings = detectSystemOverrideWarnings()

        switch config.mode {
        case .disabled:
            return try await applyDisabled(syncVfox: syncVfox, warnings: warnings, now: now)

        case .system:
            let systemSettings = systemProxyProvider()
            let env = Self.runtimeEnvironment(fromSystemSettings: systemSettings)
            let effectiveConfig = Self.proxyConfig(fromSystemSettings: systemSettings)

            try stateStore?.setProxyMode(.system, updatedAt: now)
            await eventBus?.publish(.proxyConfigChanged(mode: .system, timestamp: now))

            return ProxyApplyResult(
                mode: .system,
                appliedConfig: effectiveConfig,
                runtimeEnvironment: env,
                runtimeEnvironmentRemovals: Self.managedProxyEnvironmentKeys,
                brewEnvBackupURL: nil,
                vfoxConfigPermissionsTightened: false,
                systemOverrideWarnings: warnings
            )

        case .manual:
            return try await applyManual(config, syncVfox: syncVfox, warnings: warnings, now: now)
        }
    }

    internal func applyDisabled(
        syncVfox: Bool,
        warnings: [SystemBrewEnvOverrideWarning],
        now: Date
    ) async throws(RackError) -> ProxyApplyResult {
        let preBrewEnv = try capturePreMutationBrewEnvState()
        let preVfox: ObservedVfoxState? = syncVfox ? await queryVfoxProxyState() : nil

        let patchResult = try BrewEnvPatcher.apply(
            updates: [
                "http_proxy": nil,
                "https_proxy": nil,
                "all_proxy": nil,
                "no_proxy": nil,
            ],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            createIfMissing: false,
            now: now
        )

        var vfoxMutated = false
        do {
            if syncVfox {
                vfoxMutated = try await unsetVfoxProxy()
            }
            try stateStore?.setProxyMode(.disabled, updatedAt: now)
        } catch let failure as VfoxMutationFailure {
            try await rollbackAfterApplyFailure(
                originalError: failure.underlying,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: failure.didMutate,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw failure.underlying
        } catch let rackError as RackError {
            try await rollbackAfterApplyFailure(
                originalError: rackError,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw rackError
        } catch {
            let wrapped = RackError.ioError(
                path: paths.authoritativeBrewEnvURL.path, detail: error.localizedDescription)
            try await rollbackAfterApplyFailure(
                originalError: wrapped,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw wrapped
        }

        if syncVfox {
            vfoxProxyCache.update(enabled: false, url: nil)
        }
        await eventBus?.publish(.proxyConfigChanged(mode: .disabled, timestamp: now))

        return ProxyApplyResult(
            mode: .disabled,
            appliedConfig: ProxyConfig(mode: .disabled),
            runtimeEnvironment: [:],
            runtimeEnvironmentRemovals: Self.managedProxyEnvironmentKeys,
            brewEnvBackupURL: patchResult.backupURL,
            vfoxConfigPermissionsTightened: false,
            systemOverrideWarnings: warnings
        )
    }

    internal func applyManual(
        _ config: ProxyConfig,
        syncVfox: Bool,
        warnings: [SystemBrewEnvOverrideWarning],
        now: Date
    ) async throws(RackError) -> ProxyApplyResult {
        // Validate and normalize ALL manual proxy fields BEFORE mutating either `brew.env` or `vfox`.
        let normalizedHTTP = try validateAndNormalizeManualURL(config.httpProxy)
        let normalizedHTTPS = try validateAndNormalizeManualURL(config.httpsProxy)
        let normalizedAll = try validateAndNormalizeManualURL(config.allProxy)
        let normalizedNoProxy = try normalizeNoProxy(config.noProxy)

        let appliedConfig = ProxyConfig(
            mode: .manual,
            httpProxy: normalizedHTTP,
            httpsProxy: normalizedHTTPS,
            allProxy: normalizedAll,
            noProxy: normalizedNoProxy
        )

        let preBrewEnv = try capturePreMutationBrewEnvState()
        let preVfox: ObservedVfoxState? = syncVfox ? await queryVfoxProxyState() : nil

        let patchResult = try BrewEnvPatcher.apply(
            updates: [
                "http_proxy": normalizedHTTP,
                "https_proxy": normalizedHTTPS,
                "all_proxy": normalizedAll,
                "no_proxy": normalizedNoProxy,
            ],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            createIfMissing: true,
            now: now
        )

        let effectiveVfoxURL = normalizedHTTPS ?? normalizedHTTP ?? normalizedAll
        var tightenedVfoxPermissions = false
        var vfoxMutated = false

        do {
            if syncVfox {
                if let effectiveVfoxURL {
                    let requiresTightening = BrewEnvPatcher.containsCredentials(in: effectiveVfoxURL)
                    let outcome = try await setVfoxProxy(
                        url: effectiveVfoxURL,
                        requiresPermissionTightening: requiresTightening
                    )
                    vfoxMutated = outcome.didMutate
                    tightenedVfoxPermissions = outcome.permissionsTightened
                } else {
                    vfoxMutated = try await unsetVfoxProxy()
                }
            }
            try stateStore?.setProxyMode(.manual, updatedAt: now)
        } catch let failure as VfoxMutationFailure {
            try await rollbackAfterApplyFailure(
                originalError: failure.underlying,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: failure.didMutate,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw failure.underlying
        } catch let rackError as RackError {
            try await rollbackAfterApplyFailure(
                originalError: rackError,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw rackError
        } catch {
            let wrapped = RackError.ioError(
                path: paths.authoritativeBrewEnvURL.path, detail: error.localizedDescription)
            try await rollbackAfterApplyFailure(
                originalError: wrapped,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw wrapped
        }

        if syncVfox {
            if let effectiveVfoxURL {
                vfoxProxyCache.update(enabled: true, url: effectiveVfoxURL)
            } else {
                vfoxProxyCache.update(enabled: false, url: nil)
            }
        }
        await eventBus?.publish(.proxyConfigChanged(mode: .manual, timestamp: now))

        let runtimeEnv = Self.runtimeEnvironment(
            httpProxy: normalizedHTTP,
            httpsProxy: normalizedHTTPS,
            allProxy: normalizedAll,
            noProxy: normalizedNoProxy
        )

        return ProxyApplyResult(
            mode: .manual,
            appliedConfig: appliedConfig,
            runtimeEnvironment: runtimeEnv,
            runtimeEnvironmentRemovals: Self.managedProxyEnvironmentKeys,
            brewEnvBackupURL: patchResult.backupURL,
            vfoxConfigPermissionsTightened: tightenedVfoxPermissions,
            systemOverrideWarnings: warnings
        )
    }

    internal struct VfoxMutationFailure: Error {
        let underlying: RackError
        let didMutate: Bool
    }

    internal func capturePreMutationBrewEnvState() throws(RackError) -> PreMutationBrewEnvState {
        let url = paths.authoritativeBrewEnvURL
        return try BrewEnvPatcher.withLockedFile(at: url) { () throws(RackError) in
            let status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
            guard status.exists else {
                return PreMutationBrewEnvState(existed: false, rawData: Data(), permissions: 0o600)
            }
            if status.isSymlink {
                let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
                throw .configSymlinkDetected(path: url.path, target: target)
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw .ioError(path: url.path, detail: error.localizedDescription)
            }
            return PreMutationBrewEnvState(
                existed: true,
                rawData: data,
                permissions: status.permissions ?? 0o600
            )
        }
    }

    internal func rollbackAfterApplyFailure(
        originalError: RackError,
        brewEnvDidModify: Bool,
        preBrewEnv: PreMutationBrewEnvState,
        vfoxMutated: Bool,
        preVfox: ObservedVfoxState?,
        backupURL: URL?
    ) async throws(RackError) {
        var rollbackFailures: [String] = []

        if vfoxMutated, let preVfox {
            do {
                try await restoreVfoxProxyState(preVfox)
            } catch {
                rollbackFailures.append(
                    "vfox restore failed: \(CredentialRedactor.redact(error.errorDescription ?? error.code))"
                )
            }
        }

        if brewEnvDidModify {
            do {
                try restoreBrewEnvState(preBrewEnv)
            } catch {
                rollbackFailures.append(
                    "brew.env restore failed: \(CredentialRedactor.redact(error.errorDescription ?? error.code))"
                )
            }
        }

        if !rollbackFailures.isEmpty {
            let originalSummary = CredentialRedactor.redact(originalError.errorDescription ?? originalError.code)
            let backupHint = backupURL?.path ?? "none"
            throw .ioError(
                path: paths.authoritativeBrewEnvURL.path,
                detail:
                    "Proxy apply failed (\(originalSummary)) and rollback failed (\(rollbackFailures.joined(separator: "; "))). Backup: \(backupHint)."
            )
        }
    }

    internal func restoreBrewEnvState(_ preBrewEnv: PreMutationBrewEnvState) throws(RackError) {
        let url = paths.authoritativeBrewEnvURL
        try BrewEnvPatcher.withLockedFile(at: url) { () throws(RackError) in
            if preBrewEnv.existed {
                try UnsafeDarwinBridge.createSecureFileAtomically(
                    atPath: url.path,
                    permissions: preBrewEnv.permissions,
                    contents: preBrewEnv.rawData,
                    fsyncBeforeRename: true
                )
            } else if FileManager.default.fileExists(atPath: url.path) {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    throw .ioError(path: url.path, detail: error.localizedDescription)
                }
            }
        }
    }

    internal func restoreVfoxProxyState(_ previous: ObservedVfoxState) async throws(RackError) {
        guard previous.available else {
            try await runUnsetVfoxProxyCommands()
            return
        }
        if let previousURL = previous.url, !previousURL.isEmpty {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.url", previousURL],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            if BrewEnvPatcher.containsCredentials(in: previousURL) {
                try tightenVfoxConfigPermissions()
            }
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.enable", previous.enabled ? "true" : "false"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            if BrewEnvPatcher.containsCredentials(in: previousURL) {
                try tightenVfoxConfigPermissions()
            }
        } else {
            try await runUnsetVfoxProxyCommands()
        }
    }

    internal func runUnsetVfoxProxyCommands() async throws(RackError) {
        _ = try await commandRunner.run(
            CommandSpec(
                executablePath: paths.vfoxExecutableURL.path,
                arguments: ["config", "--unset", "proxy.url"],
                workingDirectory: paths.homeDirectoryURL.path,
                timeout: Self.vfoxCommandTimeout
            )
        )
        _ = try await commandRunner.run(
            CommandSpec(
                executablePath: paths.vfoxExecutableURL.path,
                arguments: ["config", "--unset", "proxy.enable"],
                workingDirectory: paths.homeDirectoryURL.path,
                timeout: Self.vfoxCommandTimeout
            )
        )
    }

}
