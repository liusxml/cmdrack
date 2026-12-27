import Foundation

extension ProxySyncService {
    // MARK: - Private Helpers

    internal func readStoredProxyMode() throws(RackError) -> ProxyMode? {
        guard let stateStore else { return nil }
        return try stateStore.preference(for: .proxyMode, as: ProxyMode.self)
    }

    internal func queryVfoxProxyState() async -> ObservedVfoxState {
        let listSpec = CommandSpec(
            executablePath: paths.vfoxExecutableURL.path,
            arguments: ["config", "--list"],
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.vfoxCommandTimeout
        )
        guard let output = try? await commandRunner.run(listSpec) else {
            return ObservedVfoxState(available: false, enabled: false, url: nil)
        }
        let parsed = Self.parseVfoxConfigList(output.stdoutString)
        let enabled = parsed["proxy.enable"]?.lowercased() == "true"
        let rawURL = parsed["proxy.url"]
        let url = (rawURL?.isEmpty == false) ? rawURL : nil
        return ObservedVfoxState(available: true, enabled: enabled, url: url)
    }

    internal static func resolveEffectiveConfig(
        storedMode: ProxyMode?,
        brewEnvConfig: ProxyConfig,
        vfoxProxyEnabled: Bool,
        vfoxProxyURL: String?,
        systemProxy: UnsafeDarwinBridge.SystemProxySettings?
    ) -> (mode: ProxyMode, effectiveConfig: ProxyConfig) {
        let resolvedMode: ProxyMode
        if let storedMode {
            resolvedMode = storedMode
        } else if brewEnvConfig.mode == .manual || (vfoxProxyEnabled && vfoxProxyURL != nil) {
            resolvedMode = .manual
        } else {
            resolvedMode = .disabled
        }

        let effectiveConfig: ProxyConfig
        switch resolvedMode {
        case .disabled:
            effectiveConfig = ProxyConfig(mode: .disabled)
        case .system:
            effectiveConfig = proxyConfig(fromSystemSettings: systemProxy)
        case .manual:
            let fallbackHTTP = brewEnvConfig.httpProxy ?? (vfoxProxyEnabled ? vfoxProxyURL : nil)
            let fallbackHTTPS = brewEnvConfig.httpsProxy ?? (vfoxProxyEnabled ? vfoxProxyURL : nil)
            effectiveConfig = ProxyConfig(
                mode: .manual,
                httpProxy: fallbackHTTP,
                httpsProxy: fallbackHTTPS,
                allProxy: brewEnvConfig.allProxy,
                noProxy: brewEnvConfig.noProxy
            )
        }

        return (mode: resolvedMode, effectiveConfig: effectiveConfig)
    }

    internal func validateAndNormalizeManualURL(_ rawURL: String?) throws(RackError) -> String? {
        guard let rawURL else { return nil }
        guard !BrewEnvPatcher.containsForbiddenControlScalars(rawURL) else {
            throw .networkError(detail: "Proxy URL must not contain control characters.")
        }
        let trimmed = rawURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        guard let scheme = BrewEnvPatcher.extractScheme(from: trimmed) else {
            throw .networkError(detail: "Manual proxy URL must include an http:// or https:// scheme.")
        }
        guard Self.supportedManualSchemes.contains(scheme) else {
            throw .proxyProtocolUnsupported(scheme: scheme, target: "vfox")
        }

        return try BrewEnvPatcher.normalizeAndEncodeProxyURL(trimmed)
    }

    internal func normalizeNoProxy(_ raw: String?) throws(RackError) -> String? {
        guard let raw else { return nil }
        guard !BrewEnvPatcher.containsForbiddenControlScalars(raw, allowTab: true) else {
            throw .networkError(detail: "no_proxy must not contain line breaks or control characters.")
        }
        let items =
            raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return items.isEmpty ? nil : items.joined(separator: ",")
    }

    internal func setVfoxProxy(
        url: String,
        requiresPermissionTightening: Bool
    ) async throws -> (didMutate: Bool, permissionsTightened: Bool) {
        do {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.url", url],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: false)
        }

        var tightened = false
        do {
            // Tighten `~/.vfox/config.yaml` immediately after credentials land on disk and BEFORE `proxy.enable`.
            if requiresPermissionTightening {
                try tightenVfoxConfigPermissions()
                tightened = true
            }
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.enable", "true"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            if requiresPermissionTightening {
                try tightenVfoxConfigPermissions()
            }
            return (didMutate: true, permissionsTightened: tightened)
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: true)
        }
    }

    internal func unsetVfoxProxy() async throws -> Bool {
        do {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "--unset", "proxy.url"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: false)
        }

        do {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "--unset", "proxy.enable"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            return true
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: true)
        }
    }

    internal func tightenVfoxConfigPermissions() throws(RackError) {
        let configPath = paths.vfoxConfigFileURL.path
        let status = try UnsafeDarwinBridge.inspectPathStrict(configPath)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configPath)) ?? ""
            throw .configSymlinkDetected(path: configPath, target: target)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o600, atPath: configPath)
    }

    internal func isSystemEnvPriorityEnabled(warnings: [SystemBrewEnvOverrideWarning]) -> Bool {
        paths.environment["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1"
            || warnings.contains { $0.systemEnvTakesPriority }
    }

    internal static func proxyConfig(
        fromSystemSettings settings: UnsafeDarwinBridge.SystemProxySettings?
    ) -> ProxyConfig {
        guard let settings else {
            return ProxyConfig(mode: .system)
        }
        let http = settings.http?.urlString(scheme: "http")
        let https = settings.https?.urlString(scheme: "http")
        let all = settings.socks?.urlString(scheme: "socks5")
        let noProxy = formatSystemNoProxy(settings)
        return ProxyConfig(
            mode: .system,
            httpProxy: http,
            httpsProxy: https,
            allProxy: all,
            noProxy: noProxy
        )
    }

    internal static func runtimeEnvironment(
        fromSystemSettings settings: UnsafeDarwinBridge.SystemProxySettings?
    ) -> [String: String] {
        guard let settings else { return [:] }
        return runtimeEnvironment(
            httpProxy: settings.http?.urlString(scheme: "http"),
            httpsProxy: settings.https?.urlString(scheme: "http"),
            allProxy: settings.socks?.urlString(scheme: "socks5"),
            noProxy: formatSystemNoProxy(settings)
        )
    }

    internal static func formatSystemNoProxy(_ settings: UnsafeDarwinBridge.SystemProxySettings) -> String? {
        var items = settings.exceptionsList
        if settings.excludeSimpleHostnames && !items.contains("localhost") {
            items.append("localhost")
        }
        return items.isEmpty ? nil : items.joined(separator: ",")
    }

    internal static func runtimeEnvironment(
        httpProxy: String?,
        httpsProxy: String?,
        allProxy: String?,
        noProxy: String?
    ) -> [String: String] {
        var env: [String: String] = [:]
        if let httpProxy, !httpProxy.isEmpty {
            env["http_proxy"] = httpProxy
            env["HTTP_PROXY"] = httpProxy
        }
        if let httpsProxy, !httpsProxy.isEmpty {
            env["https_proxy"] = httpsProxy
            env["HTTPS_PROXY"] = httpsProxy
        }
        if let allProxy, !allProxy.isEmpty {
            env["all_proxy"] = allProxy
            env["ALL_PROXY"] = allProxy
        }
        if let noProxy, !noProxy.isEmpty {
            env["no_proxy"] = noProxy
            env["NO_PROXY"] = noProxy
        }
        return env
    }
}
