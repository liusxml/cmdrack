public import Foundation

extension AIClientConfigAdapter {
    // MARK: - 4. Registered Config Audit & `brew mcp-server` Overlap Detection

    /// Read-only audit across known AI client config files (and optional additional files)
    /// checking registered `cmdrack` binary path health and `brew mcp-server` overlap risk.
    public func auditRegisteredConfigurations(
        expectedAppBundleURL: URL? = nil,
        additionalTargets: [(client: AIClientKind, url: URL)] = []
    ) -> AIClientAuditReport {
        var targets: [(AIClientKind, URL)] = [
            (.claudeDesktop, paths.claudeDesktopConfigURL),
            (.cursor, cursorConfigURL),
            (.claudeCode, claudeCodeConfigURL),
            (.windsurf, windsurfConfigURL),
            (.codex, codexConfigURL),
        ]
        targets.append(contentsOf: additionalTargets)

        let expectedCLIPath = expectedAppBundleURL.map {
            Self.embeddedCLIURL(forAppBundleURL: $0.resolvingSymlinksInPath().standardizedFileURL).path
        }

        var entries: [RegisteredClientAuditEntry] = []
        var overlaps: [BrewMCPOverlapFinding] = []
        var visitedPaths: Set<String> = []

        for (client, url) in targets {
            let normalizedPath = url.standardizedFileURL.path
            guard visitedPaths.insert(normalizedPath).inserted else { continue }
            guard FileManager.default.fileExists(atPath: normalizedPath) else { continue }

            guard let rawData = try? Data(contentsOf: url) else {
                entries.append(
                    RegisteredClientAuditEntry(
                        client: client,
                        configPath: normalizedPath,
                        registeredCommandPath: nil,
                        health: .unparseableConfig,
                        detail: "Unable to read configuration file."
                    )
                )
                continue
            }

            if client == .codex || url.pathExtension.lowercased() == "toml" {
                guard let text = String(data: rawData, encoding: .utf8) else {
                    entries.append(
                        RegisteredClientAuditEntry(
                            client: client,
                            configPath: normalizedPath,
                            registeredCommandPath: nil,
                            health: .unparseableConfig,
                            detail: "Configuration file is not valid UTF-8."
                        )
                    )
                    continue
                }
                let (entry, foundOverlaps) = auditTOMLConfig(
                    text: text,
                    client: client,
                    configPath: normalizedPath,
                    expectedCLIPath: expectedCLIPath
                )
                entries.append(entry)
                overlaps.append(contentsOf: foundOverlaps)
            } else {
                let (entry, foundOverlaps) = auditJSONConfig(
                    data: rawData,
                    client: client,
                    configPath: normalizedPath,
                    expectedCLIPath: expectedCLIPath
                )
                entries.append(entry)
                overlaps.append(contentsOf: foundOverlaps)
            }
        }

        return AIClientAuditReport(
            entries: entries,
            brewMCPOverlaps: overlaps,
            cliSymlinkDrifts: auditCLISymlinkDrift(expectedAppBundleURL: expectedAppBundleURL)
        )
    }

    // MARK: - Audit Helpers

    internal func auditJSONConfig(
        data: Data,
        client: AIClientKind,
        configPath: String,
        expectedCLIPath: String?
    ) -> (RegisteredClientAuditEntry, [BrewMCPOverlapFinding]) {
        guard let rawText = String(data: data, encoding: .utf8) else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .unparseableConfig,
                detail: "Configuration file is not valid UTF-8."
            )
            return (entry, [])
        }
        if Self.containsJSONCComments(rawText) {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .unparseableConfig,
                detail: "Configuration contains JSONC comments and requires manual verification."
            )
            return (entry, [])
        }

        guard
            let root = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]
        else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .unparseableConfig,
                detail: "Configuration file is not a valid JSON object."
            )
            return (entry, [])
        }

        let servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        var overlaps: [BrewMCPOverlapFinding] = []
        for (serverName, rawDef) in servers {
            guard let def = rawDef as? [String: Any] else { continue }
            let cmd = (def["command"] as? String) ?? ""
            let args = (def["args"] as? [String]) ?? []
            if Self.isBrewMCPServerEntry(command: cmd, args: args) {
                overlaps.append(
                    BrewMCPOverlapFinding(client: client, configPath: configPath, serverName: serverName)
                )
            }
        }
        overlaps.sort { $0.serverName < $1.serverName }

        guard
            let cmdrackDef = servers[Self.mcpServerKey] as? [String: Any],
            let commandPath = cmdrackDef["command"] as? String,
            !commandPath.isEmpty
        else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .notConfigured,
                detail: "CmdRack MCP server is not registered in this client."
            )
            return (entry, overlaps)
        }

        let entry = evaluateRegisteredCommandPath(
            commandPath,
            client: client,
            configPath: configPath,
            expectedCLIPath: expectedCLIPath
        )
        return (entry, overlaps)
    }

    internal func auditTOMLConfig(
        text: String,
        client: AIClientKind,
        configPath: String,
        expectedCLIPath: String?
    ) -> (RegisteredClientAuditEntry, [BrewMCPOverlapFinding]) {
        var currentSection: String?
        var cmdrackCommand: String?
        var currentSectionCommand: String?
        var currentSectionHasMCPServerArg = false
        var overlaps: [BrewMCPOverlapFinding] = []

        func finalizeSection() {
            guard let section = currentSection, let cmd = currentSectionCommand else { return }
            if section == "mcp_servers.\(Self.mcpServerKey)" {
                cmdrackCommand = cmd
            }
            if section.hasPrefix("mcp_servers."),
                currentSectionHasMCPServerArg,
                Self.isBrewExecutableCommand(cmd)
            {
                let name = String(section.dropFirst("mcp_servers.".count))
                overlaps.append(BrewMCPOverlapFinding(client: client, configPath: configPath, serverName: name))
            }
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                finalizeSection()
                currentSection = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                currentSectionCommand = nil
                currentSectionHasMCPServerArg = false
                continue
            }
            if let match = trimmed.firstMatch(of: #/^command\s*=\s*(.+)$/#) {
                currentSectionCommand = Self.parseTOMLStringValue(String(match.output.1))
            } else if trimmed.hasPrefix("args"),
                trimmed.contains("\"mcp-server\"") || trimmed.contains("'mcp-server'")
            {
                currentSectionHasMCPServerArg = true
            }
        }
        finalizeSection()
        overlaps.sort { $0.serverName < $1.serverName }

        guard let cmdrackCommand else {
            let entry = RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: nil,
                health: .notConfigured,
                detail: "CmdRack MCP server is not registered in this TOML config."
            )
            return (entry, overlaps)
        }

        let entry = evaluateRegisteredCommandPath(
            cmdrackCommand,
            client: client,
            configPath: configPath,
            expectedCLIPath: expectedCLIPath
        )
        return (entry, overlaps)
    }

    internal static func parseTOMLStringValue(_ rawRHS: String) -> String? {
        let trimmed = rawRHS.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return nil }

        // TOML literal string ('...') — no escape sequences.
        if first == "'" {
            let afterOpen = trimmed.index(after: trimmed.startIndex)
            guard let closeIndex = trimmed[afterOpen...].firstIndex(of: "'") else {
                return nil
            }
            return String(trimmed[afterOpen..<closeIndex])
        }

        // TOML basic string ("...") — decode standard escape sequences.
        guard first == "\"" else { return nil }
        var result = ""
        var index = trimmed.index(after: trimmed.startIndex)
        while index < trimmed.endIndex {
            let ch = trimmed[index]
            if ch == "\"" {
                return result
            }
            if ch == "\\" {
                let next = trimmed.index(after: index)
                guard next < trimmed.endIndex else { return nil }
                let esc = trimmed[next]
                switch esc {
                case "\"":
                    result.append("\"")
                    index = trimmed.index(after: next)
                case "\\":
                    result.append("\\")
                    index = trimmed.index(after: next)
                case "n":
                    result.append("\n")
                    index = trimmed.index(after: next)
                case "r":
                    result.append("\r")
                    index = trimmed.index(after: next)
                case "t":
                    result.append("\t")
                    index = trimmed.index(after: next)
                case "b":
                    result.append("\u{08}")
                    index = trimmed.index(after: next)
                case "f":
                    result.append("\u{0C}")
                    index = trimmed.index(after: next)
                case "u", "U":
                    let hexLen = (esc == "u") ? 4 : 8
                    let hexStart = trimmed.index(after: next)
                    guard let hexEnd = trimmed.index(hexStart, offsetBy: hexLen, limitedBy: trimmed.endIndex),
                        let codePoint = UInt32(trimmed[hexStart..<hexEnd], radix: 16),
                        let scalar = UnicodeScalar(codePoint)
                    else {
                        return nil
                    }
                    result.unicodeScalars.append(scalar)
                    index = hexEnd
                default:
                    return nil
                }
            } else {
                result.append(ch)
                index = trimmed.index(after: index)
            }
        }
        return nil
    }

    internal func evaluateRegisteredCommandPath(
        _ commandPath: String,
        client: AIClientKind,
        configPath: String,
        expectedCLIPath: String?
    ) -> RegisteredClientAuditEntry {
        let commandURL = URL(fileURLWithPath: commandPath)
        let resolvedCommandURL = commandURL.resolvingSymlinksInPath().standardizedFileURL
        if Self.isAppTranslocationPath(commandPath) || Self.isAppTranslocationPath(resolvedCommandURL.path) {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .unsupportedInstallLocation,
                detail: "Registered cmdrack executable runs from a macOS App Translocation temporary path."
            )
        }
        let isRegular = (try? resolvedCommandURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        guard isRegular && FileManager.default.isExecutableFile(atPath: resolvedCommandURL.path) else {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .missingBinary,
                detail: "Registered cmdrack executable does not exist or is not executable."
            )
        }

        // Require embedded `cmdrack` helper path (`Contents/Helpers/cmdrack` or legacy `Contents/MacOS/cmdrack`).
        guard
            Self.isCmdRackManagedSymlinkTarget(resolvedCommandURL.path),
            let bundleURL = AppPaths.resolveHostAppBundleURL(from: resolvedCommandURL)
        else {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .unsupportedInstallLocation,
                detail: "Registered command path does not resolve to an embedded CmdRack.app cmdrack helper."
            )
        }

        guard paths.isSupportedAppInstallLocation(bundleURL) else {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .unsupportedInstallLocation,
                detail: "Registered CmdRack.app is outside /Applications or ~/Applications."
            )
        }

        let resolvedCommandPath = resolvedCommandURL.path
        if let expectedCLIPath, resolvedCommandPath != expectedCLIPath {
            return RegisteredClientAuditEntry(
                client: client,
                configPath: configPath,
                registeredCommandPath: commandPath,
                health: .staleBundlePath,
                detail: "Registered cmdrack path points to a different CmdRack.app location."
            )
        }

        return RegisteredClientAuditEntry(
            client: client,
            configPath: configPath,
            registeredCommandPath: commandPath,
            health: .healthy,
            detail: "Registered cmdrack MCP server path is valid and executable."
        )
    }

    internal static func isBrewMCPServerEntry(command: String, args: [String]) -> Bool {
        isBrewExecutableCommand(command) && args.contains("mcp-server")
    }

    internal static func isBrewExecutableCommand(_ command: String) -> Bool {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "brew" || trimmed.hasSuffix("/brew")
    }

}
