public import Foundation

extension VfoxService {

    internal func runExclusiveBatchCommand(
        title: String,
        target: String?,
        arguments: [String],
        workingDirectory: String,
        eventPlugin: String?,
        interactiveRunner: (any InteractiveCommandRunning)?,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
    ) async throws(RackError) -> VfoxBatchCommandResult {
        let clock = ContinuousClock()
        let startedAt = clock.now
        let commandLabel = "vfox \(arguments.joined(separator: " "))"

        do throws(RackError) {
            let result = try await engineCoordinator.runExclusive(
                engine: .vfox,
                title: title,
                target: target
            ) { _ throws(RackError) in
                let env = try self.runtimeSubprocessEnvironment()
                if let interactiveRunner {
                    let spec = InteractiveCommandSpec(
                        engine: .vfox,
                        taskTitle: title,
                        executablePath: self.paths.vfoxExecutableURL.path,
                        arguments: arguments,
                        environmentAdditions: env,
                        environmentRemovals: self.proxyEnvironmentRemovals,
                        workingDirectory: workingDirectory,
                        requiresElevationHint: false
                    )
                    let outcome = try await interactiveRunner.run(spec, onEvent: onInteractiveEvent)
                    if outcome.wasCancelled {
                        return VfoxBatchCommandResult(
                            arguments: arguments,
                            wasCancelled: true,
                            durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now))
                        )
                    }
                    if outcome.exitCode != 0 {
                        throw .commandFailed(
                            command: commandLabel,
                            exitCode: outcome.exitCode,
                            stderrSummary: "Interactive \(title) exited with status \(outcome.exitCode)."
                        )
                    }
                } else {
                    _ = try await self.runVfoxCommand(
                        arguments: arguments,
                        extraEnvironment: env,
                        workingDirectory: workingDirectory,
                        timeout: Self.installCommandTimeout
                    )
                }
                return VfoxBatchCommandResult(
                    arguments: arguments,
                    wasCancelled: false,
                    durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now))
                )
            }
            await eventBus.publish(.vfoxInventoryChanged(plugin: eventPlugin, timestamp: nowProvider()))
            return result
        } catch {
            await eventBus.publish(.vfoxInventoryChanged(plugin: eventPlugin, timestamp: nowProvider()))
            throw error
        }
    }

    /// Runs `vfox doctor --adopt [target]` to adopt unmanaged SDK directories into vfox receipts,
    /// then refreshes `doctorReport()` and broadcasts `.vfoxInventoryChanged`. On partial failure,
    /// performs best-effort inventory invalidation and diagnostic refresh before rethrowing the original error.
    @discardableResult
    public func adoptDoctorReceipts(target: String? = nil) async throws(RackError) -> VfoxDoctorReport {
        var mutableArguments = ["doctor", "--adopt"]
        if let rawTarget = Self.nonEmptyTrimmed(target) {
            try Self.validateIdentifier(rawTarget, label: "doctor adopt target")
            mutableArguments.append(rawTarget)
        }
        let arguments = mutableArguments

        do throws(RackError) {
            try await engineCoordinator.runExclusive(
                engine: .vfox,
                title: "vfox \(arguments.joined(separator: " "))",
                target: target
            ) { _ throws(RackError) in
                _ = try await self.runVfoxCommand(arguments: arguments)
            }
        } catch {
            await eventBus.publish(.vfoxInventoryChanged(plugin: nil, timestamp: nowProvider()))
            _ = try? await doctorReport()
            throw error
        }

        await eventBus.publish(.vfoxInventoryChanged(plugin: nil, timestamp: nowProvider()))
        return try await doctorReport()
    }

    /// Snapshot of SDK requirements discovered from `<projectDirectory>/.vfox.toml` (independent of
    /// whether the corresponding vfox plugin is currently installed).
    public struct ProjectManifest: Sendable, Equatable {
        public let hasManifestFile: Bool
        public let tools: [String: String]

        public init(hasManifestFile: Bool = false, tools: [String: String] = [:]) {
            self.hasManifestFile = hasManifestFile
            self.tools = tools
        }
    }

    /// Reads `<projectDirectory>/.vfox.toml` and parses `[tools]` requirements without running Lua hooks.
    public static func readProjectManifest(in projectDirectory: URL) -> ProjectManifest {
        let manifestURL = projectDirectory.standardizedFileURL.appendingPathComponent(".vfox.toml", isDirectory: false)
        let status = UnsafeDarwinBridge.inspectPath(manifestURL.path)
        guard status.exists, !Self.isExistingDirectory(manifestURL) else {
            return ProjectManifest(hasManifestFile: false, tools: [:])
        }
        guard let data = try? Data(contentsOf: manifestURL),
            let content = String(data: data, encoding: .utf8)
        else {
            return ProjectManifest(hasManifestFile: true, tools: [:])
        }
        return ProjectManifest(hasManifestFile: true, tools: parseVfoxTomlTools(from: content))
    }

    /// Parses simple `key = "version"` declarations under the `[tools]` table of a `.vfox.toml` file.
    public static func parseVfoxTomlTools(from contents: String) -> [String: String] {
        var inToolsSection = false
        var tools: [String: String] = [:]

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let trimmed = stripTOMLInlineComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                let header = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                inToolsSection = (header == "tools")
                continue
            }

            guard inToolsSection, let equalsIndex = trimmed.firstIndex(of: "=") else { continue }
            let rawKey = trimmed[..<equalsIndex].trimmingCharacters(in: .whitespaces)
            let rawValue = trimmed[trimmed.index(after: equalsIndex)...].trimmingCharacters(in: .whitespaces)
            let key = unquoteTOMLValue(rawKey)
            let value = unquoteTOMLValue(rawValue)
            guard !key.isEmpty, !value.isEmpty else { continue }
            tools[key] = value
        }

        return tools
    }

    internal static func stripTOMLInlineComment(_ line: String) -> String {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaped = false
        var result = ""
        for ch in line {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDoubleQuotes {
                result.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingleQuotes {
                inDoubleQuotes.toggle()
            } else if ch == "'" && !inDoubleQuotes {
                inSingleQuotes.toggle()
            } else if ch == "#" && !inDoubleQuotes && !inSingleQuotes {
                break
            }
            result.append(ch)
        }
        return result
    }

    internal static func unquoteTOMLValue(_ raw: String) -> String {
        guard raw.count >= 2 else { return raw }
        if (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")) {
            return String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return raw
    }

    /// Generates an executable `0o700` Zsh verification script via `UnsafeDarwinBridge.createSecureFileAtomically`
    /// that verifies the active language runtime in a fresh Terminal session, self-deletes, and drops into an
    /// interactive login shell (`exec "${SHELL:-/bin/zsh}" -l`).
    public func generateVerificationScript(
        for plugin: String,
        expectedVersion: String? = nil,
        projectDirectory: URL? = nil,
        destinationDirectory: URL? = nil
    ) throws(RackError) -> URL {
        try Self.validateIdentifier(plugin, label: "plugin")

        let usesManagedVerifyDir = (destinationDirectory == nil)
        let targetDir = destinationDirectory ?? paths.cachesDirURL.appendingPathComponent("verify", isDirectory: true)
        let dirStatus = UnsafeDarwinBridge.inspectPath(targetDir.path)
        if dirStatus.exists && dirStatus.isSymlink {
            let linkTarget = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: targetDir.path)) ?? ""
            throw .configSymlinkDetected(path: targetDir.path, target: linkTarget)
        }
        if !dirStatus.exists {
            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            } catch {
                throw .ioError(path: targetDir.path, detail: error.localizedDescription)
            }
        }
        // Only tighten directory permissions on CmdRack's own managed verify directory;
        // never mutate permissions on a caller-supplied shared destination directory.
        if usesManagedVerifyDir {
            try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: targetDir.path)
        }

        let scriptName = "verify-\(plugin.lowercased())-\(UUID().uuidString.prefix(8).lowercased()).command"
        let scriptURL = targetDir.appendingPathComponent(scriptName, isDirectory: false)
        let versionCommand = Self.verificationCommand(for: plugin)

        var lines: [String] = [
            "#!/bin/zsh",
            "# CmdRack vfox verification script",
            "rm -f -- \(Self.posixSingleQuote(scriptURL.path))",
            "if [[ -r \"$HOME/.zshrc\" ]]; then",
            "  source \"$HOME/.zshrc\"",
            "fi",
        ]
        if let projectDirectory {
            let normalizedProject = projectDirectory.standardizedFileURL.path
            let quotedDir = Self.posixSingleQuote(normalizedProject)
            lines.append(
                "cd -- \(quotedDir) || { echo 'Failed to enter project directory.' >&2; exit 1; }"
            )
        }
        if let expectedVersion, let trimmedExpected = Self.nonEmptyTrimmed(expectedVersion) {
            lines.append("echo \(Self.posixSingleQuote("Verifying \(plugin) (expected \(trimmedExpected))..."))")
        } else {
            lines.append("echo \(Self.posixSingleQuote("Verifying \(plugin)..."))")
        }
        lines.append(versionCommand)
        lines.append("exec \"${SHELL:-/bin/zsh}\" -l")

        let scriptContent = lines.joined(separator: "\n") + "\n"
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: scriptURL.path,
            permissions: 0o700,
            contents: Data(scriptContent.utf8),
            fsyncBeforeRename: true
        )
        return scriptURL
    }

    /// Maps a `vfox` plugin name to its standard CLI version verification command.
    public static func verificationCommand(for plugin: String) -> String {
        switch plugin.lowercased() {
        case "nodejs", "node":
            "node -v"
        case "python", "python3":
            "python3 --version"
        case "java", "openjdk":
            "java -version"
        case "golang", "go":
            "go version"
        case "rust":
            "rustc --version"
        case "bun":
            "bun --version"
        case "maven":
            "mvn -v"
        case "gradle":
            "gradle --version"
        case "ruby":
            "ruby -v"
        case "php":
            "php -v"
        case "zig":
            "zig version"
        case "elixir":
            "elixir --version"
        case "dotnet":
            "dotnet --version"
        default:
            "vfox current"
        }
    }

}
