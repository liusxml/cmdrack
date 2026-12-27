import Foundation

extension BrewService {

    // MARK: - Private Command & Parsing Helpers

    internal static func preflightAuditBrewEnv(paths: AppPaths) throws(RackError) {
        let findings = CommandEnvironmentBuilder.auditBrewEnvOverrides(paths: paths)
        if let first = findings.first {
            throw .forbiddenEnvVarOverwrite(name: first.key)
        }
    }

    internal func makeInteractiveBrewCommandSpec(
        taskTitle: String,
        arguments: [String],
        baseEnvironment: [String: String],
        requiresElevationHint: Bool
    ) throws(RackError) -> InteractiveCommandSpec {
        try Self.preflightAuditBrewEnv(paths: paths)
        var env = Self.enforcedEnvironmentAdditions(for: arguments, base: baseEnvironment)
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        return InteractiveCommandSpec(
            engine: .brew,
            taskTitle: taskTitle,
            executablePath: paths.homebrewExecutableURL.path,
            arguments: arguments,
            environmentAdditions: env,
            environmentRemovals: proxyEnvironmentRemovals,
            workingDirectory: paths.homeDirectoryURL.path,
            requiresElevationHint: requiresElevationHint
        )
    }

    internal func runBrewCommand(
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        acceptedExitCodes: Set<Int32> = [0],
        timeout: Duration = BrewService.standardCommandTimeout,
        outputByteLimit: Int = CommandSpec.defaultOutputByteLimit
    ) async throws(RackError) -> CommandOutput {
        try Self.preflightAuditBrewEnv(paths: paths)
        var env = try runtimeProxyEnvironment()
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        env = Self.enforcedEnvironmentAdditions(for: arguments, base: env)
        let spec = CommandSpec(
            executablePath: paths.homebrewExecutableURL.path,
            arguments: arguments,
            environmentAdditions: env,
            environmentRemovals: proxyEnvironmentRemovals,
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: timeout,
            acceptedExitCodes: acceptedExitCodes,
            outputByteLimit: outputByteLimit
        )
        return try await commandRunner.run(spec)
    }

    internal var proxyEnvironmentRemovals: Set<String> {
        proxySyncService == nil ? [] : ProxySyncService.managedProxyEnvironmentKeys
    }

    internal func resolveProxyConfig(explicit: ProxyConfig?) throws(RackError) -> ProxyConfig? {
        if let explicit {
            return explicit
        }
        guard let proxySyncService else {
            return nil
        }
        return try proxySyncService.currentEffectiveProxyConfig()
    }

    internal func runtimeProxyEnvironment() throws(RackError) -> [String: String] {
        guard let proxySyncService else {
            return [:]
        }
        let config = try proxySyncService.currentEffectiveProxyConfig()
        return proxySyncService.runtimeEnvironment(for: config)
    }

    internal func detectCaskElevationReasons(token: String, action: BrewMutationAction) async -> [String] {
        if let output = try? await runBrewCommand(arguments: ["info", "--cask", token, "--json=v2"]),
            let payload = try? Self.decodeBrewInfoPayload(from: output.stdout, source: "brew info --cask --json=v2"),
            let cask = payload.casks.first
        {
            return Self.elevationReasons(forCaskArtifacts: cask.artifacts ?? [])
        }

        var reasons: [String] = []
        if let record = try? catalogStore.catalogRecord(kind: .cask, token: token), record.hasPkgArtifact {
            reasons.append("cask_pkg_artifact")
        }
        // Catalog records do not store `uninstall.sudo` metadata; conservatively require elevation on
        // uninstall/reinstall whenever live cask metadata cannot be verified.
        if action == .uninstall || action == .reinstall {
            reasons.append("cask_uninstall_elevation_unverified")
        }
        return reasons
    }

    internal static func elevationReasons(forCaskArtifacts artifacts: [JSONValue]) -> [String] {
        var reasons: [String] = []
        for artifact in artifacts {
            guard case let .object(dict) = artifact else { continue }
            if dict["pkg"] != nil, !reasons.contains("cask_pkg_artifact") {
                reasons.append("cask_pkg_artifact")
            }
            if dict["installer"] != nil, !reasons.contains("cask_installer_artifact") {
                reasons.append("cask_installer_artifact")
            }
            if let uninstall = dict["uninstall"], containsSudoFlag(in: uninstall),
                !reasons.contains("cask_uninstall_sudo")
            {
                reasons.append("cask_uninstall_sudo")
            }
        }
        return reasons
    }

    internal static func hasPkgOrInstallerArtifact(in artifacts: [JSONValue]) -> Bool {
        artifacts.contains { artifact in
            guard case let .object(dict) = artifact else { return false }
            return dict["pkg"] != nil || dict["installer"] != nil
        }
    }

    internal static func extractCaskAppPaths(from artifacts: [JSONValue], paths: AppPaths) -> [String] {
        let appDir = paths.homebrewCaskAppDirURL
        let defaultSystemAppPrefix = AppPaths.defaultApplicationsPath + "/"
        var resolvedPaths: [String] = []

        for artifact in artifacts {
            guard case let .object(dict) = artifact,
                let appValue = dict["app"]
            else {
                continue
            }

            let siblingTarget: String? =
                if case let .string(targetString) = dict["target"] {
                    targetString
                } else {
                    nil
                }

            var sourceName: String?
            var explicitEntryTarget: String?
            if case let .array(items) = appValue {
                for item in items {
                    switch item {
                    case let .string(name) where sourceName == nil:
                        sourceName = name
                    case let .object(options):
                        if case let .string(targetOpt) = options["target"] {
                            explicitEntryTarget = targetOpt
                        }
                    default:
                        break
                    }
                }
            } else if case let .string(singleName) = appValue {
                sourceName = singleName
            }

            let resolvedPath: String?
            if let explicitEntryTarget, !explicitEntryTarget.isEmpty {
                resolvedPath = resolveAppTarget(
                    explicitEntryTarget,
                    appDir: appDir,
                    homeDir: paths.homeDirectoryURL,
                    defaultSystemAppPrefix: defaultSystemAppPrefix
                )
            } else if let siblingTarget, !siblingTarget.isEmpty {
                resolvedPath = resolveAppTarget(
                    siblingTarget,
                    appDir: appDir,
                    homeDir: paths.homeDirectoryURL,
                    defaultSystemAppPrefix: defaultSystemAppPrefix
                )
            } else if let sourceName, !sourceName.isEmpty {
                let bundleName = URL(fileURLWithPath: sourceName).lastPathComponent
                resolvedPath = appDir.appendingPathComponent(bundleName, isDirectory: true).standardizedFileURL.path
            } else {
                resolvedPath = nil
            }

            if let resolvedPath,
                resolvedPath.lowercased().hasSuffix(".app"),
                !resolvedPaths.contains(resolvedPath)
            {
                resolvedPaths.append(resolvedPath)
            }
        }

        return resolvedPaths
    }

    internal static func resolveAppTarget(
        _ rawTarget: String,
        appDir: URL,
        homeDir: URL,
        defaultSystemAppPrefix: String
    ) -> String {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("~/") || trimmed == "~" {
            return AppPaths.expandTilde(trimmed, homeDirectoryURL: homeDir).path
        }
        if trimmed.hasPrefix("/") {
            if trimmed.hasPrefix(defaultSystemAppPrefix)
                && appDir.standardizedFileURL.path != AppPaths.defaultApplicationsPath
            {
                let relativeBundle = String(trimmed.dropFirst(defaultSystemAppPrefix.count))
                return appDir.appendingPathComponent(relativeBundle, isDirectory: true).standardizedFileURL.path
            }
            return URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
        return appDir.appendingPathComponent(trimmed, isDirectory: true).standardizedFileURL.path
    }

    internal static func containsSudoFlag(in value: JSONValue) -> Bool {
        switch value {
        case let .object(dict):
            if case let .bool(flag) = dict["sudo"], flag {
                return true
            }
            return dict.values.contains { containsSudoFlag(in: $0) }
        case let .array(items):
            return items.contains { containsSudoFlag(in: $0) }
        case .string, .number, .bool, .null:
            return false
        }
    }

    internal static func parsePlainTextDoctorOutput(_ output: CommandOutput, updatedAt: Date) -> BrewDoctorReport {
        let combined = [output.stdoutString, output.stderrString]
            .map { Self.stripANSIAndRedact($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        if output.exitCode == 0
            && (combined.isEmpty || combined.localizedCaseInsensitiveContains("your system is ready to brew"))
        {
            return BrewDoctorReport(
                ok: true,
                tier: 1,
                findings: [],
                usedPlainTextFallback: true,
                updatedAt: updatedAt
            )
        }

        var findings: [BrewDoctorFinding] = []
        let lines = combined.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var currentBlock: [String] = []

        func flushBlock() {
            let text = currentBlock.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                findings.append(BrewDoctorFinding(text: text, tier: 1))
            }
            currentBlock.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if line.hasPrefix("Warning:") {
                flushBlock()
                let remainder = String(line.dropFirst("Warning:".count)).trimmingCharacters(in: .whitespaces)
                if !remainder.isEmpty {
                    currentBlock.append(remainder)
                }
            } else if !currentBlock.isEmpty || !line.trimmingCharacters(in: .whitespaces).isEmpty {
                currentBlock.append(line)
            }
        }
        flushBlock()

        return BrewDoctorReport(
            ok: output.exitCode == 0 && findings.isEmpty,
            tier: 1,
            findings: findings,
            usedPlainTextFallback: true,
            updatedAt: updatedAt
        )
    }

}
