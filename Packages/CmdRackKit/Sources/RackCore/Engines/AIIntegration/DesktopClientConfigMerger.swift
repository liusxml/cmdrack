public import Foundation

extension AIClientConfigAdapter {
    // MARK: - 3. Claude Desktop Lossless Standard-JSON Manager

    /// Previews registering `mcpServers.cmdrack` in `paths.claudeDesktopConfigURL`.
    /// Degrades cleanly to copy-snippet guidance when the existing file contains JSONC comments or invalid JSON.
    public func previewClaudeDesktopRegistration(
        appBundleURL: URL
    ) throws(RackError) -> ClaudeDesktopConfigPreview {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliPath = Self.embeddedCLIURL(forAppBundleURL: validatedBundle).path
        return try prepareClaudeDesktopMutation(cliPathToRegister: cliPath)
    }

    /// Previews removing `mcpServers.cmdrack` from `paths.claudeDesktopConfigURL` while preserving all other keys.
    public func previewClaudeDesktopRemoval() throws(RackError) -> ClaudeDesktopConfigPreview {
        try prepareClaudeDesktopMutation(cliPathToRegister: nil)
    }

    /// Losslessly merges `mcpServers.cmdrack` into `paths.claudeDesktopConfigURL` after verifying
    /// the embedded helper binary is executable, backing up the existing file, and validating strict
    /// RFC 8259 JSON. Degrades cleanly without mutating disk if JSONC comments or invalid JSON/UTF-8
    /// are detected.
    public func registerClaudeDesktop(
        appBundleURL: URL,
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        try registerClaudeDesktop(
            appBundleURL: appBundleURL,
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onBeforeCommitForTesting: nil
        )
    }

    internal func registerClaudeDesktop(
        appBundleURL: URL,
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date(),
        onBeforeCommitForTesting: (() -> Void)?
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliURL = Self.embeddedCLIURL(forAppBundleURL: validatedBundle)
        try Self.verifyExecutableHelper(at: cliURL)
        return try applyClaudeDesktopMutation(
            cliPathToRegister: cliURL.path,
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onBeforeCommitForTesting: onBeforeCommitForTesting
        )
    }

    /// Removes `mcpServers.cmdrack` from `paths.claudeDesktopConfigURL` preserving all other keys
    /// and backing up the previous file first.
    public func unregisterClaudeDesktop(
        allowSymlinkTargetWrite: Bool = false,
        expectedSymlinkTarget: String? = nil,
        now: Date = Date()
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        try applyClaudeDesktopMutation(
            cliPathToRegister: nil,
            allowSymlinkTargetWrite: allowSymlinkTargetWrite,
            expectedSymlinkTarget: expectedSymlinkTarget,
            now: now,
            onBeforeCommitForTesting: nil
        )
    }

    // MARK: - Static JSONC Detection & Symlink Classification Helpers

    /// Returns `true` when `text` contains JSONC single-line (`//`) or block (`/*`) comments
    /// outside of double-quoted JSON string literals.
    public static func containsJSONCComments(_ text: String) -> Bool {
        var inString = false
        var escaping = false
        let chars = Array(text)
        var index = 0

        while index < chars.count {
            let char = chars[index]
            if inString {
                if escaping {
                    escaping = false
                } else if char == "\\" {
                    escaping = true
                } else if char == "\"" {
                    inString = false
                }
                index += 1
                continue
            }

            if char == "\"" {
                inString = true
                index += 1
                continue
            }

            if char == "/", index + 1 < chars.count {
                let next = chars[index + 1]
                if next == "/" || next == "*" {
                    return true
                }
            }
            index += 1
        }
        return false
    }

    /// Returns `true` only if `targetPath` points to an embedded `*.app/Contents/Helpers/cmdrack`
    /// (or legacy `*.app/Contents/MacOS/cmdrack`) binary.

    internal func prepareClaudeDesktopMutation(
        cliPathToRegister: String?
    ) throws(RackError) -> ClaudeDesktopConfigPreview {
        try prepareClaudeDesktopMutationWithSnapshot(
            at: paths.claudeDesktopConfigURL,
            cliPathToRegister: cliPathToRegister
        ).preview
    }

    internal func prepareClaudeDesktopMutationWithSnapshot(
        at readURL: URL,
        cliPathToRegister: String?
    ) throws(RackError) -> (preview: ClaudeDesktopConfigPreview, snapshotData: Data?) {
        let configURL = paths.claudeDesktopConfigURL
        let degradationSnippet: AIClientIntegrationSnippet =
            if let cliPathToRegister {
                makeClientSnippet(for: .claudeDesktop, cliPath: cliPathToRegister)
            } else {
                makeClaudeDesktopRemovalGuidance(configURL: configURL)
            }

        let snapshotData: Data?
        let existingText: String
        if FileManager.default.fileExists(atPath: readURL.path) {
            let data: Data
            do {
                data = try Data(contentsOf: readURL)
            } catch {
                throw .ioError(path: readURL.path, detail: error.localizedDescription)
            }
            snapshotData = data
            guard let strictText = String(data: data, encoding: .utf8) else {
                return (
                    .degradedToSnippet(
                        reason: .malformedJSON,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }
            existingText = strictText
        } else {
            snapshotData = nil
            existingText = ""
        }

        let trimmedExisting = existingText.trimmingCharacters(in: .whitespacesAndNewlines)
        var rootObject: [String: Any]

        if trimmedExisting.isEmpty {
            rootObject = [:]
        } else {
            if Self.containsJSONCComments(existingText) {
                return (
                    .degradedToSnippet(
                        reason: .jsoncCommentsDetected,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }

            let parsedObject: Any
            do {
                parsedObject = try JSONSerialization.jsonObject(with: Data(existingText.utf8), options: [])
            } catch {
                return (
                    .degradedToSnippet(
                        reason: .malformedJSON,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }

            guard let dict = parsedObject as? [String: Any] else {
                return (
                    .degradedToSnippet(
                        reason: .nonObjectRoot,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }
            rootObject = dict
        }

        var mcpServers: [String: Any]
        if let existingServers = rootObject["mcpServers"] {
            guard let serversDict = existingServers as? [String: Any] else {
                return (
                    .degradedToSnippet(
                        reason: .invalidMCPServersNode,
                        snippet: degradationSnippet,
                        configURL: configURL
                    ),
                    snapshotData
                )
            }
            mcpServers = serversDict
        } else {
            mcpServers = [:]
        }

        let proposedText: String
        if let cliPathToRegister {
            mcpServers[Self.mcpServerKey] = [
                "command": cliPathToRegister,
                "args": Self.mcpServerArguments,
            ]
            rootObject["mcpServers"] = mcpServers
            proposedText = try Self.encodeStandardJSONObject(rootObject)
        } else {
            guard mcpServers[Self.mcpServerKey] != nil else {
                return (
                    .ready(
                        TextChangePreview(
                            targetPath: configURL.path,
                            previousContent: existingText,
                            proposedContent: existingText,
                            unifiedDiff: "",
                            hasChanges: false
                        )
                    ),
                    snapshotData
                )
            }
            mcpServers.removeValue(forKey: Self.mcpServerKey)
            rootObject["mcpServers"] = mcpServers
            proposedText = try Self.encodeStandardJSONObject(rootObject)
        }

        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: existingText,
            newText: proposedText,
            fileName: configURL.lastPathComponent
        )
        return (
            .ready(
                TextChangePreview(
                    targetPath: configURL.path,
                    previousContent: existingText,
                    proposedContent: proposedText,
                    unifiedDiff: diff,
                    hasChanges: existingText != proposedText
                )
            ),
            snapshotData
        )
    }

    internal func applyClaudeDesktopMutation(
        cliPathToRegister: String?,
        allowSymlinkTargetWrite: Bool,
        expectedSymlinkTarget: String?,
        now: Date,
        onBeforeCommitForTesting: (() -> Void)?
    ) throws(RackError) -> ClaudeDesktopConfigApplyResult {
        let configuredURL = paths.claudeDesktopConfigURL

        return try Self.pathLocks.withLock(for: configuredURL) {
            () throws(RackError) -> ClaudeDesktopConfigApplyResult in
            let writeURL = try ShellConfigStore.resolveAuthorizedConfigWriteURL(
                configuredURL: configuredURL,
                allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                expectedSymlinkTarget: expectedSymlinkTarget
            )
            let prepared = try prepareClaudeDesktopMutationWithSnapshot(
                at: writeURL,
                cliPathToRegister: cliPathToRegister
            )
            switch prepared.preview {
            case let .degradedToSnippet(reason, snippet, configURL):
                return .degradedToSnippet(reason: reason, snippet: snippet, configURL: configURL)
            case let .ready(change):
                guard change.hasChanges else {
                    return .applied(configURL: writeURL, backupURL: nil, unifiedDiff: "", changed: false)
                }

                onBeforeCommitForTesting?()

                // Re-verify symlink target and live bytes right before backup & atomic commit so
                // concurrent symlink retargeting or external edits are never silently overwritten.
                let liveWriteURL = try ShellConfigStore.resolveAuthorizedConfigWriteURL(
                    configuredURL: configuredURL,
                    allowSymlinkTargetWrite: allowSymlinkTargetWrite,
                    expectedSymlinkTarget: expectedSymlinkTarget
                )
                guard liveWriteURL == writeURL else {
                    let currentDestination =
                        (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configuredURL.path))
                        ?? liveWriteURL.path
                    throw .configSymlinkDetected(path: configuredURL.path, target: currentDestination)
                }
                let liveData = try Self.readOptionalFileBytes(at: writeURL)
                guard liveData == prepared.snapshotData else {
                    throw .ioError(
                        path: writeURL.path,
                        detail: "Claude Desktop configuration changed concurrently before commit; retry safely."
                    )
                }

                let parentDir = writeURL.deletingLastPathComponent()
                do {
                    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                } catch {
                    throw .ioError(path: parentDir.path, detail: error.localizedDescription)
                }

                let backupURL: URL?
                if let snapshotBytes = prepared.snapshotData {
                    backupURL = try createBackup(
                        contents: snapshotBytes,
                        filename: configuredURL.lastPathComponent,
                        now: now
                    )
                } else {
                    backupURL = nil
                }

                try UnsafeDarwinBridge.createSecureFileAtomically(
                    atPath: writeURL.path,
                    permissions: 0o600,
                    contents: Data(change.proposedContent.utf8)
                )
                return .applied(
                    configURL: writeURL,
                    backupURL: backupURL,
                    unifiedDiff: change.unifiedDiff,
                    changed: true
                )
            }
        }
    }

    internal static func encodeStandardJSONObject(_ object: [String: Any]) throws(RackError) -> String {
        do {
            let data = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            return String(decoding: data, as: UTF8.self) + "\n"
        } catch {
            throw .jsonDecodeFailed(source: "claude_desktop_config.json", detail: error.localizedDescription)
        }
    }

}
