public import Foundation

extension AIClientConfigAdapter {
    // MARK: - 2. Coding Agent SKILL.md & Copyable Client Snippets

    /// Generates a concise ~30-line Coding Agent `SKILL.md` targeting read-only `cmdrack --json`
    /// workflows without requiring persistent MCP tool schemas.
    public func exportSkillMarkdown(cliCommand: String = "cmdrack") -> String {
        let trimmed = cliCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = trimmed.isEmpty ? "cmdrack" : trimmed
        return """
            ---
            name: cmdrack
            description: Read-only Apple Silicon macOS environment inspection, Homebrew/vfox search, and GUI-reviewed action planning via `\(cmd) --json`.
            ---

            # CmdRack CLI Skill

            Use `\(cmd)` for low-noise, read-only macOS package and SDK workflows without loading persistent MCP tool schemas.

            ## Ownership Rules
            - `vfox` owns language runtimes (`nodejs`, `python`, `java`, `golang`, `rust`, `bun`, `maven`, `gradle`, `ruby`, `php`, `zig`, `elixir`, `dotnet`).
            - Homebrew owns CLI tools and macOS GUI apps (Casks). Never recommend `brew install` for a runtime owned by `vfox`.
            - Never execute `sudo` or mutate `/opt/homebrew`, `~/.zshrc`, or `~/.vfox` directly from an agent shell.

            ## Commands
            - Inspect versions, doctors, Zsh order, and cache freshness:
              `\(cmd) status --json`
            - Search local Homebrew catalog and check runtime ownership (`owner: "vfox" | "brew"`):
              `\(cmd) search <query> --json`
            - Generate a pure-intent action plan for human review in CmdRack.app:
              `\(cmd) plan --action <install|upgrade|uninstall|switch-sdk> --target <pkg> [--project <path>] --json`

            ## Response & Handoff Contract
            - Always parse the JSON envelope (`ok`, `stale`, `catalog_ready`, `degraded`, `truncated`, `data`, `error`).
            - If `degraded` or `stale` is `true`, note that local cache data may be outdated and ask the user to refresh in CmdRack.app.
            - After `\(cmd) plan`, present the returned `cmdrack://review-plan/<plan_id>` deep link and suggested CLI command to the user.
            - Plans are single-use, expire in 30 minutes, and re-run live `--dry-run` checks inside CmdRack.app before any change is applied.
            """ + "\n"
    }

    /// Generates a validated, copy-ready MCP configuration snippet or CLI setup command for `client`.
    public func generateClientSnippet(
        for client: AIClientKind,
        appBundleURL: URL
    ) throws(RackError) -> AIClientIntegrationSnippet {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        return makeClientSnippet(for: client, cliPath: Self.embeddedCLIURL(forAppBundleURL: validatedBundle).path)
    }

    /// Generates snippets for every supported AI client.
    public func generateAllClientSnippets(appBundleURL: URL) throws(RackError) -> [AIClientIntegrationSnippet] {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliPath = Self.embeddedCLIURL(forAppBundleURL: validatedBundle).path
        return AIClientKind.allCases.map { makeClientSnippet(for: $0, cliPath: cliPath) }
    }

    internal func makeClientSnippet(for client: AIClientKind, cliPath: String) -> AIClientIntegrationSnippet {
        let jsonSnippet = Self.renderStandardMCPJSONSnippet(cliPath: cliPath)
        switch client {
        case .claudeDesktop:
            return AIClientIntegrationSnippet(
                client: .claudeDesktop,
                format: .json,
                title: "Claude Desktop MCP Configuration",
                snippet: jsonSnippet,
                suggestedConfigDirectoryURL: paths.claudeDesktopConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: paths.claudeDesktopConfigURL,
                supportsAutomaticMerge: true
            )
        case .cursor:
            return AIClientIntegrationSnippet(
                client: .cursor,
                format: .json,
                title: "Cursor MCP Configuration (~/.cursor/mcp.json)",
                snippet: jsonSnippet,
                suggestedConfigDirectoryURL: cursorConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: cursorConfigURL,
                supportsAutomaticMerge: false
            )
        case .claudeCode:
            let command =
                "claude mcp add --transport stdio \(Self.mcpServerKey) -- "
                + "\(ShellConfigStore.posixSingleQuoted(cliPath)) mcp-server"
            return AIClientIntegrationSnippet(
                client: .claudeCode,
                format: .shellCommand,
                title: "Claude Code CLI Command",
                snippet: command,
                cliCommand: command,
                suggestedConfigDirectoryURL: paths.homeDirectoryURL,
                suggestedConfigFileURL: claudeCodeConfigURL,
                supportsAutomaticMerge: false
            )
        case .codex:
            let escapedTOMLPath =
                cliPath
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let toml = """
                [mcp_servers.\(Self.mcpServerKey)]
                command = "\(escapedTOMLPath)"
                args = ["mcp-server"]
                """
            return AIClientIntegrationSnippet(
                client: .codex,
                format: .toml,
                title: "Codex CLI Configuration (~/.codex/config.toml)",
                snippet: toml,
                suggestedConfigDirectoryURL: codexConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: codexConfigURL,
                supportsAutomaticMerge: false
            )
        case .windsurf:
            return AIClientIntegrationSnippet(
                client: .windsurf,
                format: .json,
                title: "Windsurf MCP Configuration (~/.codeium/windsurf/mcp_config.json)",
                snippet: jsonSnippet,
                suggestedConfigDirectoryURL: windsurfConfigURL.deletingLastPathComponent(),
                suggestedConfigFileURL: windsurfConfigURL,
                supportsAutomaticMerge: false
            )
        }
    }

    internal static func renderStandardMCPJSONSnippet(cliPath: String) -> String {
        let payload: [String: Any] = [
            "mcpServers": [
                mcpServerKey: [
                    "command": cliPath,
                    "args": mcpServerArguments,
                ]
            ]
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) {
            return String(decoding: data, as: UTF8.self) + "\n"
        }
        return ""
    }

    internal func makeClaudeDesktopRemovalGuidance(configURL: URL) -> AIClientIntegrationSnippet {
        AIClientIntegrationSnippet(
            client: .claudeDesktop,
            format: .json,
            title: "Manual Claude Desktop Removal Guidance",
            snippet:
                #"Remove only the "cmdrack" entry under "mcpServers" in claude_desktop_config.json while preserving all other MCP servers and settings."#,
            suggestedConfigDirectoryURL: configURL.deletingLastPathComponent(),
            suggestedConfigFileURL: configURL,
            supportsAutomaticMerge: false
        )
    }

}
