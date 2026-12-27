public import Foundation

public struct VfoxEnvSnapshot: Codable, Sendable, Equatable {
    public let isHookEnv: Bool
    public let pathEntries: [String]
    public let envVars: [String: String]
    public let activeSDKs: [String: String]
    public let includePaths: [String]
    public let libraryPaths: [String]

    public var cpathExportSnippet: String {
        Self.exportSnippet(variable: "CPATH", paths: includePaths)
    }

    public var libraryPathExportSnippet: String {
        Self.exportSnippet(variable: "LIBRARY_PATH", paths: libraryPaths)
    }

    public init(
        isHookEnv: Bool = false,
        pathEntries: [String] = [],
        envVars: [String: String] = [:],
        activeSDKs: [String: String] = [:],
        includePaths: [String] = [],
        libraryPaths: [String] = []
    ) {
        self.isHookEnv = isHookEnv
        self.pathEntries = pathEntries
        self.envVars = envVars
        self.activeSDKs = activeSDKs
        self.includePaths = includePaths
        self.libraryPaths = libraryPaths
    }

    private static func exportSnippet(variable: String, paths: [String]) -> String {
        let cleaned = paths.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }
        let joined = cleaned.joined(separator: ":")
        return "export \(variable)=\(VfoxService.posixSingleQuote(joined))"
    }
}

/// Fail-closed inspector for `vfox env --json [--full]`, `vfox include-path`, and `vfox lib-path`.
///
/// Every subprocess call is gated behind `VfoxProvenanceVerifier` before `vfox` executes plugin Lua hooks.
public struct VfoxEnvInspector: Sendable {
    private static let strippedVfoxEnvKeys: Set<String> = [
        "__VFOX_ORIG_PATH",
        "__VFOX_INITIALIZED",
        "__VFOX_EXEC_VERSIONS",
    ]

    public let paths: AppPaths
    public let provenanceVerifier: VfoxProvenanceVerifier
    public let processRole: ProcessRole
    private let commandRunner: any CommandRunning

    public init(
        paths: AppPaths,
        provenanceVerifier: VfoxProvenanceVerifier,
        commandRunner: any CommandRunning,
        processRole: ProcessRole = .gui
    ) {
        self.paths = paths
        self.provenanceVerifier = provenanceVerifier
        self.commandRunner = commandRunner
        self.processRole = processRole
    }

    /// Inspects effective `vfox env --json [--full]` plus `include-path` and `lib-path` for `plugin`.
    public func inspect(
        plugin: String,
        version: String? = nil,
        workingDirectory: URL? = nil,
        full: Bool = false
    ) async throws(RackError) -> VfoxEnvSnapshot {
        try VfoxService.validateIdentifier(plugin, label: "plugin")
        if let version {
            try VfoxService.validateIdentifier(version, label: "version")
        }
        // Fail-closed provenance check BEFORE any plugin-loading subprocess runs.
        try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
        try provenanceVerifier.verifyAllInstalledPlugins()

        let envWorkingDir: URL
        let transientDir: URL?
        if let version {
            let dir = try Self.createTransientVersionDirectory(plugin: plugin, version: version)
            envWorkingDir = dir
            transientDir = dir
        } else {
            envWorkingDir = workingDirectory ?? paths.homeDirectoryURL
            transientDir = nil
        }
        defer {
            if let transientDir {
                try? FileManager.default.removeItem(at: transientDir)
            }
        }

        let envSnapshot = try await runEnvJSON(workingDirectory: envWorkingDir, full: full)
        let includePaths = try await runPathQuery(
            subcommand: "include-path",
            plugin: plugin,
            version: version,
            workingDirectory: workingDirectory
        )
        let libraryPaths = try await runPathQuery(
            subcommand: "lib-path",
            plugin: plugin,
            version: version,
            workingDirectory: workingDirectory
        )
        return VfoxEnvSnapshot(
            isHookEnv: envSnapshot.isHookEnv,
            pathEntries: envSnapshot.pathEntries,
            envVars: envSnapshot.envVars,
            activeSDKs: envSnapshot.activeSDKs,
            includePaths: includePaths,
            libraryPaths: libraryPaths
        )
    }

    /// Evaluates `vfox env --json [--full]` after Fail-Closed provenance verification.
    public func inspectEnvJSON(
        plugin: String? = nil,
        workingDirectory: URL? = nil,
        full: Bool = false
    ) async throws(RackError) -> VfoxEnvSnapshot {
        if let plugin {
            try VfoxService.validateIdentifier(plugin, label: "plugin")
            try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
        }
        try provenanceVerifier.verifyAllInstalledPlugins()
        return try await runEnvJSON(workingDirectory: workingDirectory, full: full)
    }

    /// Queries `vfox include-path <sdk>[@<version>]` after Fail-Closed provenance verification.
    public func inspectIncludePaths(
        plugin: String,
        version: String? = nil,
        workingDirectory: URL? = nil
    ) async throws(RackError) -> [String] {
        try VfoxService.validateIdentifier(plugin, label: "plugin")
        if let version {
            try VfoxService.validateIdentifier(version, label: "version")
        }
        try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
        return try await runPathQuery(
            subcommand: "include-path",
            plugin: plugin,
            version: version,
            workingDirectory: workingDirectory
        )
    }

    /// Queries `vfox lib-path <sdk>[@<version>]` after Fail-Closed provenance verification.
    public func inspectLibraryPaths(
        plugin: String,
        version: String? = nil,
        workingDirectory: URL? = nil
    ) async throws(RackError) -> [String] {
        try VfoxService.validateIdentifier(plugin, label: "plugin")
        if let version {
            try VfoxService.validateIdentifier(version, label: "version")
        }
        try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
        return try await runPathQuery(
            subcommand: "lib-path",
            plugin: plugin,
            version: version,
            workingDirectory: workingDirectory
        )
    }

    // MARK: - Subprocess Helpers

    private func runEnvJSON(workingDirectory: URL?, full: Bool) async throws(RackError) -> VfoxEnvSnapshot {
        var args = ["env", "--json"]
        if full { args.append("--full") }
        let descriptor = TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .readOnly,
            lane: .laneARead,
            executable: paths.vfoxExecutableURL.path,
            arguments: args,
            mandatoryEnvFlags: [.vfoxStripInheritedHooks],
            workingDirectory: workingDirectory?.path ?? paths.homeDirectoryURL.path,
            timeout: VfoxService.standardCommandTimeout
        )
        let output = try await executeReadOnly(descriptor)
        return try Self.parseEnvJSON(output.stdout)
    }

    private func runPathQuery(
        subcommand: String,
        plugin: String,
        version: String?,
        workingDirectory: URL?
    ) async throws(RackError) -> [String] {
        let target = version.map { "\(plugin)@\($0)" } ?? plugin
        let descriptor = TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .readOnly,
            lane: .laneARead,
            executable: paths.vfoxExecutableURL.path,
            arguments: [subcommand, target],
            mandatoryEnvFlags: [.vfoxStripInheritedHooks],
            workingDirectory: workingDirectory?.path ?? paths.homeDirectoryURL.path,
            acceptedExitCodes: [0, 1],
            timeout: VfoxService.standardCommandTimeout
        )
        let output = try await executeReadOnly(descriptor)
        guard output.exitCode == 0 else { return [] }
        return Self.parsePathListOutput(output.stdoutString)
    }

    private func executeReadOnly(_ descriptor: TypedCommandDescriptor) async throws(RackError) -> CommandOutput {
        let prepared = try CommandEnvironmentBuilder.prepare(
            for: descriptor,
            paths: paths,
            processRole: processRole,
            proxyConfig: nil,
            baseEnvironment: paths.environment
        )
        defer { prepared.cleanup() }
        let spec = descriptor.toCommandSpec(
            environmentAdditions: prepared.environment,
            environmentRemovals: prepared.removals.union(Self.strippedVfoxEnvKeys)
        )
        return try await commandRunner.run(spec)
    }

    private static func createTransientVersionDirectory(plugin: String, version: String) throws(RackError) -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-vfox-env-\(UUID().uuidString.lowercased())", isDirectory: true)
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: tempDir, permissions: 0o700)
        do throws(RackError) {
            let tomlURL = tempDir.appendingPathComponent(".vfox.toml", isDirectory: false)
            let content = VfoxTerminalSessionBuilder.renderTransientVfoxTOML(plugin: plugin, version: version)
            try UnsafeDarwinBridge.createSecureFileAtomically(
                atPath: tomlURL.path,
                permissions: 0o600,
                contents: Data(content.utf8)
            )
            return tempDir
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            throw error
        }
    }

    // MARK: - Parsers (Internal/Public for Deterministic Unit Testing)

    public static func parseEnvJSON(_ data: Data) throws(RackError) -> VfoxEnvSnapshot {
        let cleanedText = VfoxService.stripANSI(String(decoding: data, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else {
            return VfoxEnvSnapshot()
        }
        let rawObject: Any
        do {
            rawObject = try JSONSerialization.jsonObject(with: Data(cleanedText.utf8), options: [])
        } catch {
            throw .jsonDecodeFailed(source: "vfox env --json", detail: error.localizedDescription)
        }
        guard let root = rawObject as? [String: Any] else {
            throw .jsonDecodeFailed(source: "vfox env --json", detail: "Expected top-level JSON object.")
        }

        let isHookEnv = (root["is_hook_env"] as? Bool) ?? false
        var pathEntries: [String] = []
        if let rawPaths = root["paths"] as? [String] {
            pathEntries = VfoxService.mergeUniqueOrdered([], rawPaths.filter { !$0.isEmpty })
        }

        var envVars: [String: String] = [:]
        var activeSDKs: [String: String] = [:]

        extractEnvMappings(from: root["env"], pathEntries: &pathEntries, envVars: &envVars)
        extractEnvMappings(from: root["env_vars"], pathEntries: &pathEntries, envVars: &envVars)
        extractEnvKeyArray(from: root["env_keys"], pathEntries: &pathEntries, envVars: &envVars)

        if let sdks = root["sdks"] as? [String: Any] {
            for sdkName in sdks.keys.sorted() {
                guard let value = sdks[sdkName] else { continue }
                if let version = value as? String {
                    activeSDKs[sdkName] = version
                } else if let obj = value as? [String: Any] {
                    if let version = obj["version"] as? String, !version.isEmpty {
                        activeSDKs[sdkName] = version
                    }
                    extractEnvMappings(from: obj["env"], pathEntries: &pathEntries, envVars: &envVars)
                    extractEnvMappings(from: obj["env_vars"], pathEntries: &pathEntries, envVars: &envVars)
                    extractEnvKeyArray(from: obj["env_keys"], pathEntries: &pathEntries, envVars: &envVars)
                    // vfox `env --json` commonly maps each SDK directly to its exported env key/value dict.
                    let metadataKeys: Set<String> = ["name", "version", "path", "env", "env_vars", "env_keys"]
                    for (k, v) in obj where !metadataKeys.contains(k) {
                        if let str = v as? String {
                            applyEnvEntry(key: k, value: str, pathEntries: &pathEntries, envVars: &envVars)
                        }
                    }
                }
            }
        }

        return VfoxEnvSnapshot(
            isHookEnv: isHookEnv,
            pathEntries: pathEntries,
            envVars: envVars,
            activeSDKs: activeSDKs
        )
    }

    public static func parsePathListOutput(_ raw: String) -> [String] {
        let stripped = VfoxService.stripANSI(raw)
        var results: [String] = []
        for line in stripped.split(whereSeparator: \.isNewline) {
            let trimmed = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { continue }
            for segment in trimmed.split(separator: ":") {
                let candidate = String(segment).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.hasPrefix("/"), !results.contains(candidate) {
                    results.append(candidate)
                }
            }
        }
        return results
    }

    public static func isSafePOSIXEnvKey(_ key: String) -> Bool {
        guard let first = key.utf8.first else { return false }
        let isStart = (0x41...0x5A).contains(first) || (0x61...0x7A).contains(first) || first == 0x5F
        guard isStart else { return false }
        return key.utf8.dropFirst().allSatisfy { b in
            (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || (0x30...0x39).contains(b) || b == 0x5F
        }
    }

    private static func applyEnvEntry(
        key: String,
        value: String,
        pathEntries: inout [String],
        envVars: inout [String: String]
    ) {
        guard isSafePOSIXEnvKey(key), !strippedVfoxEnvKeys.contains(key), !key.hasPrefix("__VFOX_") else { return }
        if key == "PATH" {
            let parts = value.split(separator: ":").map(String.init).filter { !$0.isEmpty }
            pathEntries = VfoxService.mergeUniqueOrdered(pathEntries, parts)
        } else {
            envVars[key] = value
        }
    }

    private static func extractEnvMappings(
        from raw: Any?,
        pathEntries: inout [String],
        envVars: inout [String: String]
    ) {
        guard let dict = raw as? [String: Any] else { return }
        for key in dict.keys.sorted() {
            if let str = dict[key] as? String {
                applyEnvEntry(key: key, value: str, pathEntries: &pathEntries, envVars: &envVars)
            }
        }
    }

    private static func extractEnvKeyArray(
        from raw: Any?,
        pathEntries: inout [String],
        envVars: inout [String: String]
    ) {
        guard let items = raw as? [[String: Any]] else { return }
        for item in items {
            guard let key = item["key"] as? String, let value = item["value"] as? String else { continue }
            applyEnvEntry(key: key, value: value, pathEntries: &pathEntries, envVars: &envVars)
        }
    }
}
