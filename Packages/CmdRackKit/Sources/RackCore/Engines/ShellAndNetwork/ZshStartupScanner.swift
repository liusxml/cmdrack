import Foundation

extension ShellConfigStore {
    // MARK: - 1. Subshell-Free Zsh Startup Chain Scanner

    /// Statically scans `$ZDOTDIR/.zshenv` -> `$ZDOTDIR/.zprofile` -> `$ZDOTDIR/.zshrc` without
    /// spawning any interactive or login subshell.
    public func scanStartupChain() throws(RackError) -> ZshStartupChainScanResult {
        let targets: [(ZshStartupFileRole, URL)] = [
            (.zshenv, paths.targetZshenvURL),
            (.zprofile, paths.targetZprofileURL),
            (.zshrc, paths.targetZshrcURL),
        ]

        var snapshots: [ZshStartupFileSnapshot] = []
        var exportedVariables: [DiscoveredEnvVariable] = []
        var effectiveLiteralExports: [String: String] = [:]
        var dynamicExportNames: [String] = []
        var seenDynamicNames: Set<String> = []
        var pathDefinitions: [ShellLineReference] = []
        var brewLocations: [ShellLineReference] = []
        var vfoxLocations: [ShellLineReference] = []
        var orderedBrewLocations: [OrderedInitLocation] = []
        var orderedVfoxLocations: [OrderedInitLocation] = []
        var conflicts: [ShellVersionManagerConflict] = []
        var targetZshrcPreview = ""
        var hasManagedFence = false

        for (role, url) in targets {
            let status = UnsafeDarwinBridge.inspectPath(url.path)
            let symlinkTarget: String? =
                if status.exists && status.isSymlink {
                    try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)
                } else {
                    nil
                }

            let rawContent: String
            let fileExistsOnDisk: Bool
            if status.exists && FileManager.default.fileExists(atPath: url.path) {
                rawContent = try Self.readLossyUTF8File(at: url)
                fileExistsOnDisk = true
            } else {
                rawContent = ""
                fileExistsOnDisk = false
            }

            let lines = Self.splitLinesPreservingEmpty(rawContent)
            let redactedPreview = Self.redactShellPreview(rawContent)
            var zshrcManagedFence: ManagedFenceMatch?

            if role == .zshrc {
                targetZshrcPreview = redactedPreview
                zshrcManagedFence = try? Self.locateManagedFence(in: rawContent)
                hasManagedFence = zshrcManagedFence != nil
            }

            snapshots.append(
                ZshStartupFileSnapshot(
                    role: role,
                    filePath: url.path,
                    exists: status.exists,
                    isSymlink: status.isSymlink,
                    symlinkTarget: symlinkTarget,
                    redactedPreview: redactedPreview,
                    lineCount: fileExistsOnDisk ? lines.count : 0
                )
            )

            guard fileExistsOnDisk else { continue }

            for (index, rawLine) in lines.enumerated() {
                let lineNumber = index + 1
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") {
                    continue
                }

                let codePart = Self.stripInlineComment(trimmed)
                let redactedLine = Self.redactShellPreview(trimmed)

                // Detect PATH / path definitions.
                if Self.isPathDefinitionLine(codePart) {
                    pathDefinitions.append(
                        ShellLineReference(
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineContent: redactedLine
                        )
                    )
                }

                // Extract top-level export / variable definitions (redacting credentials and clearing overwritten literals).
                if let parsed = Self.parseExportStatement(
                    codePart,
                    filePath: url.path,
                    fileRole: role,
                    lineNumber: lineNumber
                ) {
                    exportedVariables.append(parsed.variable)
                    if parsed.containsCredential {
                        effectiveLiteralExports.removeValue(forKey: parsed.variable.name)
                    } else if let literal = parsed.variable.literalValue {
                        effectiveLiteralExports[parsed.variable.name] = literal
                    } else if parsed.variable.isDynamicExpression {
                        effectiveLiteralExports.removeValue(forKey: parsed.variable.name)
                        if seenDynamicNames.insert(parsed.variable.name).inserted {
                            dynamicExportNames.append(parsed.variable.name)
                        }
                    }
                }

                // Detect `brew shellenv`.
                if Self.isBrewShellenvLine(codePart) {
                    let guarded = Self.isConditionalBrewGuardLine(codePart)
                    brewLocations.append(
                        ShellLineReference(
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineContent: redactedLine,
                            isConditionalGuard: guarded
                        )
                    )
                    orderedBrewLocations.append(
                        OrderedInitLocation(
                            fileRole: role,
                            anchorLine: lineNumber,
                            sourcedSubLine: 0,
                            isConditionalGuard: guarded
                        )
                    )
                }

                // Detect `vfox activate zsh`.
                if Self.isVfoxActivateLine(codePart) {
                    vfoxLocations.append(
                        ShellLineReference(
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineContent: redactedLine
                        )
                    )
                    orderedVfoxLocations.append(
                        OrderedInitLocation(
                            fileRole: role,
                            anchorLine: lineNumber,
                            sourcedSubLine: 0,
                            isConditionalGuard: false
                        )
                    )
                }

                // Detect conflicting version managers.
                for manager in Self.detectConflictingVersionManagers(in: codePart) {
                    conflicts.append(
                        ShellVersionManagerConflict(
                            manager: manager,
                            filePath: url.path,
                            fileRole: role,
                            lineNumber: lineNumber,
                            lineSnippet: redactedLine
                        )
                    )
                }
            }

            // Account for Brew / vfox initializers sourced via the managed `.zshrc` fence at its chain position.
            if role == .zshrc,
                let fence = zshrcManagedFence,
                Self.fenceSourcesManagedShell(fence.body),
                FileManager.default.isReadableFile(atPath: paths.managedShellFileURL.path),
                let managedContent = try? Self.readLossyUTF8File(at: paths.managedShellFileURL)
            {
                let managedLines = Self.splitLinesPreservingEmpty(managedContent)
                for (managedIndex, rawManagedLine) in managedLines.enumerated() {
                    let managedLineNumber = managedIndex + 1
                    let trimmed = rawManagedLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed.hasPrefix("#") {
                        continue
                    }
                    let codePart = Self.stripInlineComment(trimmed)
                    let redactedLine = Self.redactShellPreview(trimmed)

                    if Self.isBrewShellenvLine(codePart) {
                        let guarded = Self.isConditionalBrewGuardLine(codePart)
                        brewLocations.append(
                            ShellLineReference(
                                filePath: paths.managedShellFileURL.path,
                                fileRole: .zshrc,
                                lineNumber: managedLineNumber,
                                lineContent: redactedLine,
                                isConditionalGuard: guarded
                            )
                        )
                        orderedBrewLocations.append(
                            OrderedInitLocation(
                                fileRole: .zshrc,
                                anchorLine: fence.startLineNumber,
                                sourcedSubLine: managedLineNumber,
                                isConditionalGuard: guarded
                            )
                        )
                    }

                    if Self.isVfoxActivateLine(codePart) {
                        vfoxLocations.append(
                            ShellLineReference(
                                filePath: paths.managedShellFileURL.path,
                                fileRole: .zshrc,
                                lineNumber: managedLineNumber,
                                lineContent: redactedLine
                            )
                        )
                        orderedVfoxLocations.append(
                            OrderedInitLocation(
                                fileRole: .zshrc,
                                anchorLine: fence.startLineNumber,
                                sourcedSubLine: managedLineNumber,
                                isConditionalGuard: false
                            )
                        )
                    }
                }
            }
        }

        let initOrderStatus = Self.evaluateInitOrder(
            brewLocations: orderedBrewLocations,
            vfoxLocations: orderedVfoxLocations
        )
        let diagnosticSummary = Self.buildDiagnosticSummary(
            initOrderStatus: initOrderStatus,
            conflicts: conflicts,
            dynamicExportNames: dynamicExportNames,
            hasManagedFence: hasManagedFence
        )

        return ZshStartupChainScanResult(
            files: snapshots,
            targetZshrcPreview: targetZshrcPreview,
            exportedVariables: exportedVariables,
            effectiveLiteralExports: effectiveLiteralExports,
            dynamicExportNames: dynamicExportNames,
            pathDefinitions: pathDefinitions,
            brewShellenvLocations: brewLocations,
            vfoxActivateLocations: vfoxLocations,
            initOrderStatus: initOrderStatus,
            conflicts: conflicts,
            hasManagedFence: hasManagedFence,
            diagnosticSummary: diagnosticSummary
        )
    }

}
