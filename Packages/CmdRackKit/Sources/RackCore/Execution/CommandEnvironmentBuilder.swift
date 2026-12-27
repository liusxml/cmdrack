public import Foundation

public enum BrewEnvOverrideScope: String, Sendable, Equatable {
    case system
    case user
}

public struct BrewEnvOverrideFinding: Sendable, Equatable {
    public let scope: BrewEnvOverrideScope
    public let fileURL: URL
    public let key: String
    public let value: String

    public init(scope: BrewEnvOverrideScope, fileURL: URL, key: String, value: String) {
        self.scope = scope
        self.fileURL = fileURL
        self.key = key
        self.value = value
    }
}

public struct PreparedCommandEnvironment: Sendable, Equatable {
    public let environment: [String: String]
    public let removals: Set<String>
    public let transientDirectoryURL: URL?
    public let brewEnvWarnings: [BrewEnvOverrideFinding]

    public init(
        environment: [String: String],
        removals: Set<String>,
        transientDirectoryURL: URL? = nil,
        brewEnvWarnings: [BrewEnvOverrideFinding] = []
    ) {
        self.environment = environment
        self.removals = removals
        self.transientDirectoryURL = transientDirectoryURL
        self.brewEnvWarnings = brewEnvWarnings
    }

    /// Removes the transient `0o700` `__VFOX_CURTMPPATH` directory if one was allocated.
    public func cleanup() {
        guard let dirURL = transientDirectoryURL else { return }
        try? FileManager.default.removeItem(at: dirURL)
    }
}

/// Single clean-room environment builder for `Homebrew` and `vfox` subprocesses.
/// Handles deterministic `PATH` ordering, `XDG_CONFIG_HOME` preservation, dual-case proxy dialects
/// (blocking `socks5://` strictly for `vfox`), `__VFOX_*` hook scoping, and `brew.env` override auditing.
public enum CommandEnvironmentBuilder: Sendable {
    public typealias SystemProxyProvider = @Sendable () -> UnsafeDarwinBridge.SystemProxySettings?

    private static let falsyValues: Set<String> = ["0", "false", "no", "off"]
    private static let inheritedVfoxSessionKeys: [String] = [
        "__VFOX_ORIG_PATH",
        "__VFOX_INITIALIZED",
        "__VFOX_EXEC_VERSIONS",
    ]

    /// Prepares a scoped command environment and guarantees cleanup of any transient `0o700`
    /// `__VFOX_CURTMPPATH` directory on normal return, thrown error, or cancellation.
    public static func withPreparedEnvironment<T: Sendable>(
        for descriptor: TypedCommandDescriptor,
        paths: AppPaths,
        processRole: ProcessRole = .gui,
        proxyConfig: ProxyConfig? = nil,
        extraEnvironment: [String: String] = [:],
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        correlationID: UUID = UUID(),
        systemProxyProvider: SystemProxyProvider = UnsafeDarwinBridge.readSystemProxySettings,
        operation: (PreparedCommandEnvironment) async throws(RackError) -> T
    ) async throws(RackError) -> T {
        let prepared = try prepare(
            for: descriptor,
            paths: paths,
            processRole: processRole,
            proxyConfig: proxyConfig,
            extraEnvironment: extraEnvironment,
            baseEnvironment: baseEnvironment,
            correlationID: correlationID,
            systemProxyProvider: systemProxyProvider
        )
        defer { prepared.cleanup() }
        return try await operation(prepared)
    }

    /// Builds the clean-room environment dictionary and removal set for `descriptor`.
    /// Callers allocating a transient directory MUST invoke `PreparedCommandEnvironment.cleanup()`.
    public static func prepare(
        for descriptor: TypedCommandDescriptor,
        paths: AppPaths,
        processRole: ProcessRole = .gui,
        proxyConfig: ProxyConfig? = nil,
        extraEnvironment: [String: String] = [:],
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        correlationID: UUID = UUID(),
        systemProxyProvider: SystemProxyProvider = UnsafeDarwinBridge.readSystemProxySettings
    ) throws(RackError) -> PreparedCommandEnvironment {
        var env = baseEnvironment
        for (key, value) in paths.environment {
            env[key] = value
        }
        // Merge caller extras BEFORE brew.env auditing, proxy enforcement, and mandatory safety flags.
        for (key, value) in extraEnvironment {
            env[key] = value
        }

        // Preserve XDG config roots explicitly so audit & child tools match user terminal config discovery.
        for xdgKey in ["XDG_CONFIG_HOME", "HOMEBREW_XDG_CONFIG_HOME"] {
            if let value = nonEmptyTrimmed(env[xdgKey]) {
                env[xdgKey] = value
            }
        }

        let auditPaths = AppPaths(
            homeDirectoryURL: paths.homeDirectoryURL,
            homebrewPrefixURL: paths.homebrewPrefixURL,
            defaultApplicationsDirectoryURL: paths.defaultApplicationsDirectoryURL,
            systemEtcBrewEnvURL: paths.systemEtcBrewEnvURL,
            environment: env
        )
        let warnings = try enforceBrewEnvAuditIfNeeded(
            paths: auditPaths,
            processRole: processRole,
            engine: descriptor.engine
        )

        // Deterministic Homebrew PATH ordering without duplicates.
        env["PATH"] = buildOrderedPATH(prefixURL: paths.homebrewPrefixURL, existing: env["PATH"])

        // Strip stale proxy keys first so disabled or changed configs never leak old values.
        var removals: Set<String> = EnvironmentParsing.managedProxyEnvironmentKeys
        for key in EnvironmentParsing.managedProxyEnvironmentKeys {
            env.removeValue(forKey: key)
        }

        if let proxyConfig {
            let proxyEnv = try buildProxyEnvironment(
                for: proxyConfig,
                engine: descriptor.engine,
                systemProxyProvider: systemProxyProvider
            )
            for (key, value) in proxyEnv {
                env[key] = value
            }
        }

        // Homebrew mandatory safety flags.
        if descriptor.engine == .brew {
            let pid = ProcessInfo.processInfo.processIdentifier
            env["HOMEBREW_LOCK_CONTEXT"] =
                "CmdRack(\(processRole.rawValue), pid=\(pid), req=\(correlationID.uuidString.lowercased()))"
            if descriptor.mandatoryEnvFlags.contains(.homebrewNoAutoUpdate) {
                env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            }
            if descriptor.mandatoryEnvFlags.contains(.homebrewNoAutoremove) {
                env["HOMEBREW_NO_AUTOREMOVE"] = "1"
            }
            if descriptor.mandatoryEnvFlags.contains(.homebrewDevCmdRun) {
                env["HOMEBREW_DEV_CMD_RUN"] = "1"
            }
            if descriptor.mandatoryEnvFlags.contains(.homebrewNoSudo)
                || processRole != .gui
                || descriptor.lane == .laneARead
            {
                env["HOMEBREW_NO_SUDO"] = "1"
            }
            if env["HOMEBREW_NO_SUDO"] == "1" {
                env.removeValue(forKey: "SUDO_ASKPASS")
                removals.insert("SUDO_ASKPASS")
            }
        }

        // Always strip parent-shell vfox activation state variables.
        for key in inheritedVfoxSessionKeys {
            env.removeValue(forKey: key)
            removals.insert(key)
        }

        var transientDir: URL?
        if descriptor.mandatoryEnvFlags.contains(.vfoxStripInheritedHooks) {
            let hookKeys = env.keys.filter { $0.hasPrefix("__VFOX_") }
            for key in hookKeys {
                env.removeValue(forKey: key)
                removals.insert(key)
            }
            removals.formUnion(["__VFOX_CURTMPPATH", "__VFOX_PID", "__VFOX_SHELL"])
        } else if descriptor.mandatoryEnvFlags.contains(.vfoxTransientHookTriad), processRole == .gui {
            let dirURL = try createTransientVfoxHookDirectory()
            transientDir = dirURL
            env["__VFOX_CURTMPPATH"] = dirURL.path
            env["__VFOX_PID"] = String(ProcessInfo.processInfo.processIdentifier)
            env["__VFOX_SHELL"] = "zsh"
            removals.subtract(["__VFOX_CURTMPPATH", "__VFOX_PID", "__VFOX_SHELL"])
        }

        return PreparedCommandEnvironment(
            environment: env,
            removals: removals,
            transientDirectoryURL: transientDir,
            brewEnvWarnings: warnings
        )
    }

    /// Audits system and user `brew.env` files read-only for overrides that defeat
    /// `HOMEBREW_NO_SUDO=1`, `HOMEBREW_NO_AUTOREMOVE=1`, or inject `SUDO_ASKPASS`.
    public static func auditBrewEnvOverrides(paths: AppPaths) -> [BrewEnvOverrideFinding] {
        var findings: [BrewEnvOverrideFinding] = []
        for sysURL in paths.systemBrewEnvURLs {
            findings.append(contentsOf: scanBrewEnvFile(at: sysURL, scope: .system))
        }
        findings.append(contentsOf: scanBrewEnvFile(at: paths.authoritativeBrewEnvURL, scope: .user))
        return findings
    }

    /// Enforces `brew.env` preflight audit: CLI/MCP roles fail closed on any dangerous override,
    /// while GUI returns structured findings for user-facing warnings.
    @discardableResult
    public static func enforceBrewEnvAuditIfNeeded(
        paths: AppPaths,
        processRole: ProcessRole,
        engine: EngineKind
    ) throws(RackError) -> [BrewEnvOverrideFinding] {
        guard engine == .brew else { return [] }
        let findings = auditBrewEnvOverrides(paths: paths)
        if processRole != .gui, let first = findings.first {
            throw .forbiddenEnvVarOverwrite(name: first.key)
        }
        return findings
    }

    // MARK: - Private Helpers

    private static func buildOrderedPATH(prefixURL: URL, existing: String?) -> String {
        let brewBin = prefixURL.appendingPathComponent("bin", isDirectory: true).path
        let brewSbin = prefixURL.appendingPathComponent("sbin", isDirectory: true).path
        let current = existing ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        var ordered = [brewBin, brewSbin]
        for component in current.split(separator: ":") {
            let entry = String(component)
            if !ordered.contains(entry) {
                ordered.append(entry)
            }
        }
        return ordered.joined(separator: ":")
    }

    private static func buildProxyEnvironment(
        for config: ProxyConfig,
        engine: EngineKind,
        systemProxyProvider: SystemProxyProvider
    ) throws(RackError) -> [String: String] {
        switch config.mode {
        case .disabled:
            return [:]
        case .manual:
            let http = nonEmptyTrimmed(config.httpProxy)
            let https = nonEmptyTrimmed(config.httpsProxy)
            let all = nonEmptyTrimmed(config.allProxy)
            let noProxy = nonEmptyTrimmed(config.noProxy)
            if engine == .vfox {
                try rejectUnsupportedVfoxSchemes(in: [http, https, all])
            }
            return dualCaseProxyMap(http: http, https: https, all: all, noProxy: noProxy)
        case .system:
            guard let settings = systemProxyProvider() else {
                return [:]
            }
            let http = settings.http?.urlString(scheme: "http")
            let https = settings.https?.urlString(scheme: "http")
            let all = settings.socks?.urlString(scheme: "socks5")
            var exceptions = settings.exceptionsList
            if settings.excludeSimpleHostnames && !exceptions.contains("localhost") {
                exceptions.append("localhost")
            }
            let noProxy = exceptions.isEmpty ? nil : exceptions.joined(separator: ",")
            if engine == .vfox {
                try rejectUnsupportedVfoxSchemes(in: [http, https, all])
            }
            return dualCaseProxyMap(http: http, https: https, all: all, noProxy: noProxy)
        }
    }

    private static func rejectUnsupportedVfoxSchemes(in candidates: [String?]) throws(RackError) {
        for raw in candidates {
            guard let value = nonEmptyTrimmed(raw) else {
                continue
            }
            guard let scheme = EnvironmentParsing.extractScheme(from: value) else {
                throw .proxyProtocolUnsupported(scheme: "unknown", target: "vfox")
            }
            if scheme != "http" && scheme != "https" {
                throw .proxyProtocolUnsupported(scheme: scheme, target: "vfox")
            }
        }
    }

    private static func dualCaseProxyMap(
        http: String?,
        https: String?,
        all: String?,
        noProxy: String?
    ) -> [String: String] {
        var env: [String: String] = [:]
        if let http {
            env["http_proxy"] = http
            env["HTTP_PROXY"] = http
        }
        if let https {
            env["https_proxy"] = https
            env["HTTPS_PROXY"] = https
        }
        if let all {
            env["all_proxy"] = all
            env["ALL_PROXY"] = all
        }
        if let noProxy {
            env["no_proxy"] = noProxy
            env["NO_PROXY"] = noProxy
        }
        return env
    }

    private static func createTransientVfoxHookDirectory() throws(RackError) -> URL {
        let dirURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-vfox-hook-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw .ioError(path: dirURL.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: dirURL.path)
        return dirURL
    }

    private static func scanBrewEnvFile(at url: URL, scope: BrewEnvOverrideScope) -> [BrewEnvOverrideFinding] {
        let status: UnsafeDarwinBridge.SymlinkStatus
        do {
            status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
        } catch {
            return [
                BrewEnvOverrideFinding(
                    scope: scope, fileURL: url, key: "BREW_ENV_UNREADABLE", value: error.localizedDescription
                )
            ]
        }
        guard status.exists else {
            return []
        }
        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
            return [BrewEnvOverrideFinding(scope: scope, fileURL: url, key: "BREW_ENV_SYMLINK", value: target)]
        }
        guard let data = try? Data(contentsOf: url) else {
            return [BrewEnvOverrideFinding(scope: scope, fileURL: url, key: "BREW_ENV_UNREADABLE", value: "unreadable")]
        }
        guard let content = String(data: data, encoding: .utf8) else {
            return [
                BrewEnvOverrideFinding(scope: scope, fileURL: url, key: "BREW_ENV_INVALID_UTF8", value: "non-utf8")
            ]
        }

        let entries = EnvironmentParsing.parseBrewEnv(content: content)
        var findings: [BrewEnvOverrideFinding] = []
        if let val = entries["HOMEBREW_NO_SUDO"] {
            let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty || falsyValues.contains(trimmed) {
                findings.append(BrewEnvOverrideFinding(scope: scope, fileURL: url, key: "HOMEBREW_NO_SUDO", value: val))
            }
        }
        if let val = entries["HOMEBREW_NO_AUTOREMOVE"] {
            let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty || falsyValues.contains(trimmed) {
                findings.append(
                    BrewEnvOverrideFinding(scope: scope, fileURL: url, key: "HOMEBREW_NO_AUTOREMOVE", value: val)
                )
            }
        }
        if let val = entries["SUDO_ASKPASS"], nonEmptyTrimmed(val) != nil {
            findings.append(BrewEnvOverrideFinding(scope: scope, fileURL: url, key: "SUDO_ASKPASS", value: val))
        }
        return findings
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
