public import Foundation

public struct BrewBundlePlan: Sendable, Equatable {
    public let taps: [BrewfileEntry]
    public let caskArgs: [BrewfileEntry]
    public let formulae: [BrewfileEntry]
    public let casks: [BrewfileEntry]
    public let vfoxRedirects: [OwnershipClassification]
    public let strippedExtensions: [BrewfileStrippedExtension]
    public let rejections: [BrewfileSecurityRejection]
    public let sanitizedBrewfileText: String

    public var isSafe: Bool { rejections.isEmpty }
    public var totalBrewInstallCount: Int { taps.count + formulae.count + casks.count }

    public init(
        taps: [BrewfileEntry], caskArgs: [BrewfileEntry], formulae: [BrewfileEntry], casks: [BrewfileEntry],
        vfoxRedirects: [OwnershipClassification], strippedExtensions: [BrewfileStrippedExtension],
        rejections: [BrewfileSecurityRejection], sanitizedBrewfileText: String
    ) {
        (self.taps, self.caskArgs, self.formulae, self.casks) = (taps, caskArgs, formulae, casks)
        (self.vfoxRedirects, self.strippedExtensions, self.rejections) = (vfoxRedirects, strippedExtensions, rejections)
        self.sanitizedBrewfileText = sanitizedBrewfileText
    }
}

public struct BrewBundleExecutionPackage: Sendable, Equatable {
    public let tempBrewfileURL: URL
    public let descriptor: TypedCommandDescriptor
    public let plan: BrewBundlePlan
}

/// Security-first pure-Swift Brewfile orchestrator.
///
/// - Parses exclusively with `BrewfileASTParser` (ZERO `brew bundle list` invocations!).
/// - Hard-rejects dynamic Ruby AST constructs before writing any temp file.
/// - Diverts managed language runtimes to `vfox` via `RuntimeGuardrail`.
/// - Re-emits sanitized entries strictly using Ruby single-quoted literals `'...'` to a `0o600` temp file.
/// - Produces `brew bundle install --file=<tmp>` (**STRICTLY NO `--formula` flag!**).
public struct BrewBundleOrchestrator: Sendable {
    public let paths: AppPaths
    public let runtimeGuardrail: RuntimeGuardrail

    public init(paths: AppPaths, runtimeGuardrail: RuntimeGuardrail = RuntimeGuardrail()) {
        self.paths = paths
        self.runtimeGuardrail = runtimeGuardrail
    }

    public func readAndPlan(from fileURL: URL) throws(RackError) -> BrewBundlePlan {
        let status = try UnsafeDarwinBridge.inspectPathStrict(fileURL.path)
        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: fileURL.path)) ?? ""
            throw .configSymlinkDetected(path: fileURL.path, target: target)
        }
        guard status.exists else {
            throw .ioError(path: fileURL.path, detail: "Brewfile does not exist.")
        }
        let data: Data
        do { data = try Data(contentsOf: fileURL) } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw .ioError(path: fileURL.path, detail: "Brewfile is not valid UTF-8.")
        }
        return plan(brewfileContent: text)
    }

    public func plan(brewfileContent: String) -> BrewBundlePlan {
        let parsed = BrewfileASTParser.parse(brewfileContent)
        var taps: [BrewfileEntry] = []
        var caskArgs: [BrewfileEntry] = []
        var formulae: [BrewfileEntry] = []
        var casks: [BrewfileEntry] = []
        var vfoxRedirects: [OwnershipClassification] = []
        var rejections = parsed.rejections

        for entry in parsed.entries {
            switch entry.kind {
            case .tap:
                taps.append(entry)
            case .caskArgs:
                caskArgs.append(entry)
            case .brew:
                let token = entry.name.split(separator: "/").last.map(String.init) ?? entry.name
                let classification =
                    (try? runtimeGuardrail.classify(formulaToken: token, isDirectUserRequest: true))
                    ?? RuntimeGuardrail.classify(formulaToken: token, isDirectUserRequest: true)
                if classification.shouldRedirectToVfox {
                    vfoxRedirects.append(classification)
                } else {
                    formulae.append(entry)
                }
            case .cask:
                let token = (entry.name.split(separator: "/").last.map(String.init) ?? entry.name).lowercased()
                if token == "cmdrack" {
                    rejections.append(
                        BrewfileSecurityRejection(
                            reason: "In-place self-upgrade of cask 'cmdrack' is blocked (ADR-5).",
                            lineNumber: entry.lineNumber,
                            snippet: CredentialRedactor.sanitizeUntrustedText("cask \"\(entry.name)\"", maxLength: 120)
                        )
                    )
                } else {
                    casks.append(entry)
                }
            }
        }

        let sanitizedText =
            rejections.isEmpty
            ? Self.renderSanitizedBrewfile(taps: taps, caskArgs: caskArgs, formulae: formulae, casks: casks)
            : ""
        return BrewBundlePlan(
            taps: taps, caskArgs: caskArgs, formulae: formulae, casks: casks,
            vfoxRedirects: vfoxRedirects, strippedExtensions: parsed.strippedExtensions,
            rejections: rejections, sanitizedBrewfileText: sanitizedText
        )
    }

    /// Writes the sanitized Brewfile atomically (`0o600` in a `0o700` temp dir) and constructs
    /// `brew bundle install --file=<tmp>` (strictly no `--formula`, zero `brew bundle list`).
    public func prepareExecution(for plan: BrewBundlePlan) throws(RackError) -> BrewBundleExecutionPackage {
        guard plan.isSafe else {
            let summary = plan.rejections.prefix(3)
                .map { "line \($0.lineNumber): \($0.reason)" }.joined(separator: "; ")
            throw .commandFailed(
                command: "brew bundle install",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary: "Blocked unsafe Brewfile: \(summary)"
            )
        }
        let tempDir = paths.downloadsDirURL
            .appendingPathComponent("brewfile-\(UUID().uuidString.lowercased())", isDirectory: true)
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: paths.cachesDirURL)
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: paths.downloadsDirURL)
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: tempDir, permissions: 0o700)

        let tempFile = tempDir.appendingPathComponent("Brewfile", isDirectory: false)
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: tempFile.path,
            permissions: 0o600,
            contents: Data(plan.sanitizedBrewfileText.utf8)
        )
        let descriptor = makeBundleInstallDescriptor(tempBrewfileURL: tempFile)
        return BrewBundleExecutionPackage(tempBrewfileURL: tempFile, descriptor: descriptor, plan: plan)
    }

    public func makeBundleInstallDescriptor(tempBrewfileURL: URL) -> TypedCommandDescriptor {
        TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneBPTY,
            executable: paths.homebrewExecutableURL.path,
            arguments: ["bundle", "install", "--file=\(tempBrewfileURL.path)"],
            dryRunCapability: .unsupported,
            externalLocks: [.brewUpdate],
            mandatoryEnvFlags: [.homebrewNoAutoUpdate],
            autoYesFlag: false,
            reconcileTargets: [.brewInstalledDAG, .quickLaunchAliases],
            workingDirectory: paths.homeDirectoryURL.path,
            requiresElevationHint: false
        )
    }

    public static func cleanupTempBrewfile(at url: URL) {
        let dir = url.deletingLastPathComponent()
        if dir.lastPathComponent.hasPrefix("brewfile-") {
            try? FileManager.default.removeItem(at: dir)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public static func renderSanitizedBrewfile(
        taps: [BrewfileEntry], caskArgs: [BrewfileEntry], formulae: [BrewfileEntry], casks: [BrewfileEntry]
    ) -> String {
        var lines: [String] = []
        for entry in taps {
            var line = "tap \(BrewfileASTParser.rubySingleQuoted(entry.name))"
            if case let .string(remote)? = entry.options["remote_url"],
                BrewfileASTParser.isSafeTapRemoteURL(remote)
            {
                line += ", \(BrewfileASTParser.rubySingleQuoted(remote))"
            }
            lines.append(line)
        }
        for entry in caskArgs where !entry.options.isEmpty {
            let renderedOpts = renderOptions(entry.options)
            lines.append("cask_args \(renderedOpts)")
        }
        for entry in formulae {
            lines.append(renderNamedEntry(entry))
        }
        for entry in casks {
            lines.append(renderNamedEntry(entry))
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    private static func renderNamedEntry(_ entry: BrewfileEntry) -> String {
        var line = "\(entry.kind.rawValue) \(BrewfileASTParser.rubySingleQuoted(entry.name))"
        if !entry.options.isEmpty {
            line += ", \(renderOptions(entry.options))"
        }
        return line
    }

    private static func renderOptions(_ options: [String: BrewfileLiteralValue]) -> String {
        options.keys.sorted().compactMap { key in
            guard let value = options[key] else { return nil }
            let renderedKey =
                BrewfileASTParser.isSafeOptionKey(key)
                ? "\(key):"
                : "\(BrewfileASTParser.rubySingleQuoted(key)) =>"
            return "\(renderedKey) \(renderLiteral(value))"
        }.joined(separator: ", ")
    }

    private static func renderLiteral(_ value: BrewfileLiteralValue) -> String {
        switch value {
        case let .string(s): BrewfileASTParser.rubySingleQuoted(s)
        case let .symbol(s):
            BrewfileASTParser.isSafeOptionKey(s) ? ":\(s)" : ":\(BrewfileASTParser.rubySingleQuoted(s))"
        case let .bool(b): b ? "true" : "false"
        case let .int(n): String(n)
        case let .array(items): "[" + items.map(renderLiteral).joined(separator: ", ") + "]"
        case let .hash(dict): "{ \(renderOptions(dict)) }"
        }
    }
}
