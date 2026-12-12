import ArgumentParser
import Foundation
import RackCore

@main
struct CmdRackCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cmdrack",
        abstract: "CmdRack read-only CLI and MCP server for Homebrew and vfox.",
        version: RackCoreInfo.version,
        subcommands: [
            StatusCommand.self,
            SearchCommand.self,
            PlanCommand.self,
            SkillCommand.self,
            MCPServerCommand.self,
        ]
    )
}

private func writeJSONLine(_ json: String) {
    if let data = (json + "\n").data(using: .utf8) {
        FileHandle.standardOutput.write(data)
    }
}

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Inspect local Homebrew, vfox, and Zsh environment health."
    )

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        writeJSONLine(#"{"ok":true,"version":"\#(RackCoreInfo.version)","catalog_ready":false,"degraded":true}"#)
    }
}

struct SearchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Search Homebrew and vfox catalogs with runtime guardrail classification."
    )

    @Argument(help: "Query string.")
    var query: String

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        let escaped = query.replacingOccurrences(of: "\"", with: "\\\"")
        writeJSONLine(#"{"ok":true,"query":"\#(escaped)","items":[],"catalog_ready":false,"degraded":true}"#)
    }
}

struct PlanCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plan",
        abstract: "Create a pure-intent dry-run plan and return a cmdrack://review-plan deep link."
    )

    @Option(name: .long, help: "Action type (install|upgrade|uninstall|switch-sdk).")
    var action: String = "install"

    @Option(name: .long, parsing: .upToNextOption, help: "Target package or SDK names.")
    var target: [String] = []

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json: Bool = false

    func run() async throws {
        writeJSONLine(#"{"ok":true,"action":"\#(action)","targets":\#(target.count)}"#)
    }
}

struct SkillCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "skill",
        abstract: "Export Coding Agent SKILL.md rules.",
        subcommands: [Export.self]
    )

    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Write SKILL.md to stdout (or --output path)."
        )

        @Option(name: .long, help: "Optional output file path.")
        var output: String?

        func run() async throws {
            let content = """
                ---
                name: cmdrack
                description: Inspect local macOS Homebrew & vfox state via cmdrack CLI.
                ---
                # CmdRack Guardrails
                - CLI tools & GUI apps: use Homebrew (`brew`).
                - Language SDKs (Node, Python, Java, Go, Rust, Bun, Maven): use `vfox`.
                - Always inspect via `cmdrack status --json` and preview via `cmdrack plan --json`.
                """
            if let output {
                try content.write(toFile: output, atomically: true, encoding: .utf8)
            } else {
                writeJSONLine(content)
            }
        }
    }
}

struct MCPServerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp-server",
        abstract: "Start the stdio Model Context Protocol server."
    )

    func run() async throws {
        let message = "cmdrack mcp-server Phase 3 implementation pending.\n"
        if let data = message.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
