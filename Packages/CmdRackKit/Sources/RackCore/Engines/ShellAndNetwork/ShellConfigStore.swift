public import Foundation

// MARK: - ShellConfigStore

/// Manages subshell-free Zsh startup chain scanning, safe `$HOME/.config/cmdrack/shell.zsh`
/// rendering with `/bin/zsh -n` validation, idempotent `.zshrc` fenced-block injection/removal,
/// and modern terminal/CLI preset delegation.
public struct ShellConfigStore: Sendable {
    public static let fenceStartMarker = "# >>> cmdrack initialize >>>"
    public static let fenceEndMarker = "# <<< cmdrack initialize <<<"

    /// Protected environment variables that cannot be overwritten by managed custom env entries.
    public static let forbiddenEnvVarNames: Set<String> = ["PATH", "HOME", "SHELL"]

    /// Managed 4-line fenced block injected into target `.zshrc`.
    public static let managedFencedBlockLines: [String] = [
        fenceStartMarker,
        "# Managed by CmdRack — edit managed entries in CmdRack instead of this block.",
        #"[ -f "$HOME/.config/cmdrack/shell.zsh" ] && [ -r "$HOME/.config/cmdrack/shell.zsh" ] && source "$HOME/.config/cmdrack/shell.zsh""#,
        fenceEndMarker,
    ]

    public static var managedFencedBlock: String {
        managedFencedBlockLines.joined(separator: "\n")
    }

    public let paths: AppPaths
    public let commandRunner: any CommandRunning
    public let eventBus: RackEventBus?
    public let stateStore: StateStore?

    internal static let pathSerializers = PathAsyncFIFOSerializerTable()

    public init(
        paths: AppPaths = .live(),
        commandRunner: any CommandRunning = StructuredPipeRunner(),
        eventBus: RackEventBus? = nil,
        stateStore: StateStore? = nil
    ) {
        self.paths = paths
        self.commandRunner = commandRunner
        self.eventBus = eventBus
        self.stateStore = stateStore
    }

    // MARK: - 4. Target `.zshrc` Fenced-Block Injection & Removal

    /// Computes the proposed `.zshrc` content and unified diff preview for inserting/updating
    /// the CmdRack 4-line managed fence without mutating disk.
    public func previewManagedFenceInjection() throws(RackError) -> TextChangePreview {
        let targetURL = paths.targetZshrcURL
        let previous: String
        if FileManager.default.fileExists(atPath: targetURL.path) {
            previous = try Self.readStrictUTF8File(at: targetURL).text
        } else {
            previous = ""
        }
        let proposed = try Self.applyManagedFence(to: previous)
        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: previous,
            newText: proposed,
            fileName: targetURL.lastPathComponent
        )
        return TextChangePreview(
            targetPath: targetURL.path,
            previousContent: previous,
            proposedContent: proposed,
            unifiedDiff: diff,
            hasChanges: previous != proposed
        )
    }

    /// Computes the proposed `.zshrc` content and unified diff preview for cleanly removing
    /// the CmdRack managed fence without mutating disk.
    public func previewManagedFenceRemoval() throws(RackError) -> TextChangePreview {
        let targetURL = paths.targetZshrcURL
        let previous: String
        if FileManager.default.fileExists(atPath: targetURL.path) {
            previous = try Self.readStrictUTF8File(at: targetURL).text
        } else {
            previous = ""
        }
        let proposed = try Self.removeManagedFence(from: previous)
        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: previous,
            newText: proposed,
            fileName: targetURL.lastPathComponent
        )
        return TextChangePreview(
            targetPath: targetURL.path,
            previousContent: previous,
            proposedContent: proposed,
            unifiedDiff: diff,
            hasChanges: previous != proposed
        )
    }

    /// Idempotently injects or updates the CmdRack fenced block inside `paths.targetZshrcURL`.
    /// Guards symlinks via `lstat`, validates via `/bin/zsh -n`, backs up existing `.zshrc`,
    /// writes atomically, and publishes `.shellConfigChanged`.
    @discardableResult
    public func injectManagedFenceIntoZshrc(
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        try await mutateTargetZshrc(
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onAfterSyntaxCheckForTesting: nil,
            transform: Self.applyManagedFence(to:)
        )
    }

    /// Cleanly removes the CmdRack fenced block from `paths.targetZshrcURL` while leaving
    /// all user configuration outside the fence intact.
    @discardableResult
    public func removeManagedFenceFromZshrc(
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) async throws(RackError) -> ShellConfigWriteResult {
        try await mutateTargetZshrc(
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onAfterSyntaxCheckForTesting: nil,
            transform: Self.removeManagedFence(from:)
        )
    }

    // MARK: - Private Implementation Helpers

    internal func defaultManagedBrewPrefixPath() -> String {
        paths.homebrewPrefixURL.path
    }

    internal func mutateTargetZshrc(
        allowSymlinkTargetWrite: Bool,
        expectedSymlinkTarget: String? = nil,
        now: Date,
        onAfterSyntaxCheckForTesting: (@Sendable () -> Void)?,
        transform: @Sendable (String) throws(RackError) -> String
    ) async throws(RackError) -> ShellConfigWriteResult {
        let configuredURL = paths.targetZshrcURL

        return try await Self.pathSerializers.withLock(for: configuredURL) {
            () async throws(RackError) -> ShellConfigWriteResult in
            let writeURL = try Self.resolveAuthorizedConfigWriteURL(
                configuredURL: configuredURL,
                allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                expectedSymlinkTarget: expectedSymlinkTarget
            )
            let targetExists = FileManager.default.fileExists(atPath: writeURL.path)
            let originalData: Data?
            let previousContent: String
            if targetExists {
                let strict = try Self.readStrictUTF8File(at: writeURL)
                originalData = strict.data
                previousContent = strict.text
            } else {
                originalData = nil
                previousContent = ""
            }

            let proposedContent = try transform(previousContent)
            let diff = UnifiedDiffBuilder.makeUnifiedDiff(
                oldText: previousContent,
                newText: proposedContent,
                fileName: configuredURL.lastPathComponent
            )

            guard proposedContent != previousContent else {
                return ShellConfigWriteResult(
                    fileURL: writeURL,
                    backupURL: nil,
                    renderedContent: proposedContent,
                    unifiedDiff: diff,
                    changed: false
                )
            }

            let parentDir = writeURL.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            } catch {
                throw .ioError(path: parentDir.path, detail: error.localizedDescription)
            }

            try await self.validateZshSyntax(of: proposedContent, inDirectory: parentDir)

            onAfterSyntaxCheckForTesting?()

            // Re-verify symlink target and live bytes match the validated snapshot before backup & commit.
            let liveWriteURL = try Self.resolveAuthorizedConfigWriteURL(
                configuredURL: configuredURL,
                allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                expectedSymlinkTarget: expectedSymlinkTarget
            )
            guard liveWriteURL == writeURL else {
                let currentDestination =
                    (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configuredURL.path)) ?? liveWriteURL.path
                throw .configSymlinkDetected(path: configuredURL.path, target: currentDestination)
            }
            let liveData = try Self.readOptionalBytes(at: writeURL)
            guard liveData == originalData else {
                throw .ioError(
                    path: writeURL.path,
                    detail:
                        "Target .zshrc was modified concurrently during validation; retry to preserve external edits."
                )
            }

            let backupURL: URL? =
                if let originalData {
                    try self.createBackup(
                        contents: originalData,
                        filename: configuredURL.lastPathComponent,
                        now: now
                    )
                } else {
                    nil
                }

            let targetStat = UnsafeDarwinBridge.inspectPath(writeURL.path)
            let permissions = targetStat.permissions ?? 0o644

            try UnsafeDarwinBridge.createSecureFileAtomically(
                atPath: writeURL.path,
                permissions: permissions,
                contents: Data(proposedContent.utf8)
            )

            await self.eventBus?.publish(.shellConfigChanged(timestamp: now))

            return ShellConfigWriteResult(
                fileURL: writeURL,
                backupURL: backupURL,
                renderedContent: proposedContent,
                unifiedDiff: diff,
                changed: true
            )
        }
    }

    internal static func resolveAuthorizedConfigWriteURL(
        configuredURL: URL,
        allowSymlinkTargetWrite: Bool,
        expectedSymlinkTarget: String?
    ) throws(RackError) -> URL {
        let status = UnsafeDarwinBridge.inspectPath(configuredURL.path)
        guard status.exists && status.isSymlink else {
            return configuredURL
        }
        let destination =
            (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configuredURL.path)) ?? "<unknown>"
        guard allowSymlinkTargetWrite else {
            throw .configSymlinkDetected(path: configuredURL.path, target: destination)
        }
        let resolvedURL = configuredURL.resolvingSymlinksInPath().standardizedFileURL
        if let expectedSymlinkTarget {
            let expectedCanonical = URL(fileURLWithPath: expectedSymlinkTarget)
                .resolvingSymlinksInPath().standardizedFileURL.path
            if destination != expectedSymlinkTarget && resolvedURL.path != expectedCanonical {
                throw .configSymlinkDetected(path: configuredURL.path, target: destination)
            }
        }
        return resolvedURL
    }

    internal func validateZshSyntax(of script: String, inDirectory directoryURL: URL) async throws(RackError) {
        let candidateName = ".cmdrack.zshcheck.\(UUID().uuidString).zsh"
        let candidateURL = directoryURL.appendingPathComponent(candidateName, isDirectory: false)

        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: candidateURL.path,
            permissions: 0o600,
            contents: Data(script.utf8),
            fsyncBeforeRename: false
        )
        defer {
            try? FileManager.default.removeItem(at: candidateURL)
        }

        // Explicitly invoke `/bin/zsh` with `["-n", candidatePath]` for static syntax validation only.
        let spec = CommandSpec(
            executablePath: "/bin/zsh",
            arguments: ["-n", candidateURL.path],
            timeout: .seconds(10),
            acceptedExitCodes: [0]
        )

        do throws(RackError) {
            let output = try await commandRunner.run(spec)
            if output.exitCode != 0 {
                if Self.isValidatorRunnerFailureExitCode(output.exitCode) {
                    let detail = Self.formatSyntaxErrorDetail(output.stderrString, exitCode: output.exitCode)
                    throw .commandFailed(
                        command: "/bin/zsh -n",
                        exitCode: output.exitCode,
                        stderrSummary: detail
                    )
                }
                let detail = Self.formatSyntaxErrorDetail(output.stderrString, exitCode: output.exitCode)
                throw .shellSyntaxInvalid(stderr: detail)
            }
        } catch {
            switch error {
            case .shellSyntaxInvalid:
                throw error
            case let .commandFailed(_, exitCode, stderrSummary):
                if Self.isValidatorRunnerFailureExitCode(exitCode) {
                    throw error
                }
                let detail = Self.formatSyntaxErrorDetail(stderrSummary, exitCode: exitCode)
                throw .shellSyntaxInvalid(stderr: detail)
            default:
                throw error
            }
        }
    }

    internal static func isValidatorRunnerFailureExitCode(_ exitCode: Int32) -> Bool {
        exitCode == StructuredPipeRunner.timeoutExitCode
            || exitCode < 0
            || exitCode == 126
            || exitCode == 127
    }

    internal static func formatSyntaxErrorDetail(_ raw: String, exitCode: Int32) -> String {
        let trimmed = CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(raw),
            maxLength: 400
        )
        return trimmed.isEmpty ? "zsh -n exited with status \(exitCode)." : trimmed
    }

    internal static func readLossyUTF8File(at url: URL) throws(RackError) -> String {
        do {
            let data = try Data(contentsOf: url)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    internal static func readStrictUTF8File(at url: URL) throws(RackError) -> (data: Data, text: String) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw .ioError(path: url.path, detail: "File is not valid UTF-8 and cannot be safely rewritten.")
        }
        return (data, text)
    }

    internal static func readOptionalBytes(at url: URL) throws(RackError) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

}
