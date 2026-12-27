import AppKit
import CoreTransferable
import Foundation
import Observation
import RackCore
import UniformTypeIdentifiers

struct SkillMarkdownExportFile: Transferable, Sendable {
    static let markdownType: UTType = UTType(filenameExtension: "md") ?? .plainText

    let text: String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: markdownType) { file in
            Data(file.text.utf8)
        }
        DataRepresentation(exportedContentType: .plainText) { file in
            Data(file.text.utf8)
        }
    }
}

struct MCPAuditLogRowItem: Identifiable, Sendable, Equatable {
    let id: String
    let entry: MCPLogEntry
    let redactedSummary: String
}

enum ClaudeDesktopMutationKind: String, Sendable, Equatable {
    case register
    case unregister
}

struct PendingClaudeDesktopSheet: Identifiable, Sendable, Equatable {
    let id = UUID()
    let kind: ClaudeDesktopMutationKind
    let preview: ClaudeDesktopConfigPreview
    let symlinkPath: String?
    let symlinkTarget: String?

    var isSymlinkTarget: Bool {
        symlinkPath != nil
    }
}

enum MCPAuditStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case okOnly
    case errorsOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            String(localized: "mcp.audit.filter.all", defaultValue: "All", table: "AuxViews")
        case .okOnly:
            String(localized: "mcp.audit.filter.ok", defaultValue: "Succeeded", table: "AuxViews")
        case .errorsOnly:
            String(localized: "mcp.audit.filter.errors", defaultValue: "Errors", table: "AuxViews")
        }
    }
}

struct MCPToolDocSpec: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let parametersSummary: String
    let readOnlyHint: Bool
    let destructiveHint: Bool
    let idempotentHint: Bool
    let description: String
    let outputContract: String
}

@Observable
@MainActor
final class AIMCPStore {
    static let manualSnippetClients: [AIClientKind] = [.cursor, .claudeCode, .codex, .windsurf]

    // MARK: - Published State

    var currentHostBundleURL: URL = Bundle.main.bundleURL
    var validatedHostBundleURL: URL?
    var isInstallLocationSupported = false
    var usesIsolatedTestBundleFallback = false

    var cliSymlinkStatus: CLISymlinkStatus?
    var auditReport = AIClientAuditReport(entries: [], brewMCPOverlaps: [])
    var clientSnippets: [AIClientKind: AIClientIntegrationSnippet] = [:]
    var selectedManualClient: AIClientKind = .cursor

    var skillMarkdown = ""
    var lastExportedSkillURL: URL?
    var isSkillExporterPresented = false
    var pendingSkillExportFile: SkillMarkdownExportFile?

    // Claude Desktop Mutation Sheet
    var pendingClaudeSheet: PendingClaudeDesktopSheet?
    var allowClaudeSymlinkTargetWrite = false
    var isMutatingClaudeDesktop = false
    var lastClaudeBackupURL: URL?

    // MCP Audit Log
    var auditLogEntries: [MCPLogEntry] = [] {
        didSet {
            recomputeFilteredAuditLogEntries()
        }
    }
    var filteredAuditLogEntries: [MCPLogEntry] = []
    var filteredAuditLogItems: [MCPAuditLogRowItem] = []
    var redactedAuditSummariesByKey: [String: String] = [:]
    var auditLogErrorMessage: String?
    var auditToolFilter = "all" {
        didSet {
            guard auditToolFilter != oldValue else { return }
            recomputeFilteredAuditLogEntries()
        }
    }
    var auditStatusFilter: MCPAuditStatusFilter = .all {
        didSet {
            guard auditStatusFilter != oldValue else { return }
            recomputeFilteredAuditLogEntries()
        }
    }

    // Cached Static Tool Docs
    let mcpToolDocs: [MCPToolDocSpec] = AIMCPStore.makeToolDocs()

    // General UI State
    var isLoading = false
    var isUpdatingSymlink = false
    var statusBannerMessage: String?
    var errorBannerMessage: String?

    // MARK: - Internal Handles

    @ObservationIgnored internal weak var appState: AppShellState?
    @ObservationIgnored internal let eventSubscription = RackEventBusSubscription()
    @ObservationIgnored internal var hasStarted = false
    @ObservationIgnored internal var needsRefresh = false

    // MARK: - Computed Properties

    var effectiveBundleURLForRegistration: URL? {
        if let validatedHostBundleURL {
            return validatedHostBundleURL
        }
        if usesIsolatedTestBundleFallback, let appState {
            return appState.paths.homeDirectoryURL
                .appendingPathComponent("Applications", isDirectory: true)
                .appendingPathComponent("CmdRack.app", isDirectory: true)
        }
        return nil
    }

    var canPerformHostRegistration: Bool {
        effectiveBundleURLForRegistration != nil
    }

    var isCLISymlinkActive: Bool {
        cliSymlinkStatus?.activeManagedSymlinkURL != nil
    }

    var effectiveSkillCLICommand: String {
        if isCLISymlinkActive {
            return "cmdrack"
        }
        if let bundle = effectiveBundleURLForRegistration {
            return ShellConfigStore.posixSingleQuoted(
                AIClientConfigAdapter.embeddedCLIURL(forAppBundleURL: bundle).path
            )
        }
        return "cmdrack"
    }

    var claudeDesktopAuditEntry: RegisteredClientAuditEntry? {
        auditReport.entries.first { $0.client == .claudeDesktop }
    }

    var isClaudeDesktopRegistered: Bool {
        guard let entry = claudeDesktopAuditEntry else { return false }
        return entry.registeredCommandPath != nil
    }

    var selectedManualSnippet: AIClientIntegrationSnippet? {
        clientSnippets[selectedManualClient]
    }

    var mcpLogFilePath: String {
        appState?.paths.mcpLogFileURL.path ?? "~/Library/Logs/CmdRack/mcp.jsonl"
    }

    static func auditEntryCacheKey(for entry: MCPLogEntry) -> String {
        "\(entry.correlationID.uuidString.lowercased())|\(entry.timestamp.timeIntervalSince1970)|\(entry.tool)|\(entry.durationMS)|\(entry.ok)"
    }

    func redactedSummary(for entry: MCPLogEntry) -> String {
        if let cached = redactedAuditSummariesByKey[Self.auditEntryCacheKey(for: entry)] {
            return cached
        }
        return CredentialRedactor.redact(entry.summary)
    }

    internal func recomputeFilteredAuditLogEntries() {
        let filtered = auditLogEntries.filter { entry in
            if auditToolFilter != "all" && entry.tool != auditToolFilter {
                return false
            }
            switch auditStatusFilter {
            case .all:
                return true
            case .okOnly:
                return entry.ok
            case .errorsOnly:
                return !entry.ok
            }
        }
        filteredAuditLogEntries = filtered

        var seenCounts: [String: Int] = [:]
        seenCounts.reserveCapacity(filtered.count)
        filteredAuditLogItems = filtered.map { entry in
            let baseKey = Self.auditEntryCacheKey(for: entry)
            let occurrence = seenCounts[baseKey, default: 0]
            seenCounts[baseKey] = occurrence + 1
            let stableID = occurrence == 0 ? baseKey : "\(baseKey)#\(occurrence)"
            let summary = redactedAuditSummariesByKey[baseKey] ?? CredentialRedactor.redact(entry.summary)
            return MCPAuditLogRowItem(id: stableID, entry: entry, redactedSummary: summary)
        }
    }

    var canApplyPendingClaudeMutation: Bool {
        guard let pending = pendingClaudeSheet, !isMutatingClaudeDesktop else { return false }
        if pending.isSymlinkTarget && !allowClaudeSymlinkTargetWrite {
            return false
        }
        if case let .ready(change) = pending.preview {
            return change.hasChanges
        }
        return false
    }

    internal static func makeToolDocs() -> [MCPToolDocSpec] {
        [
            MCPToolDocSpec(
                id: "rack_inspect_env",
                name: "rack_inspect_env",
                parametersSummary: "include_vulns?: Bool",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                description: String(
                    localized: "mcp.tool.inspect_env.desc",
                    defaultValue:
                        "Returns Homebrew and vfox versions, doctor summaries, cached high-severity fixable vulnerability summary, Zsh startup order, and sync_state freshness.",
                    table: "AuxViews"
                ),
                outputContract: String(
                    localized: "mcp.tool.inspect_env.contract",
                    defaultValue: "Read-only · Stale-While-Revalidate cache · JSON <= 8 KB",
                    table: "AuxViews"
                )
            ),
            MCPToolDocSpec(
                id: "rack_search_and_classify",
                name: "rack_search_and_classify",
                parametersSummary: "query: String, limit?: Int (default 10, max 20)",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                description: String(
                    localized: "mcp.tool.search_classify.desc",
                    defaultValue:
                        "Searches local catalog.db FTS5 (degrading cleanly if absent) and classifies ownership as vfox vs Homebrew with guardrail reasoning.",
                    table: "AuxViews"
                ),
                outputContract: String(
                    localized: "mcp.tool.search_classify.contract",
                    defaultValue: "Read-only · Control-char stripped descriptions <= 200 chars",
                    table: "AuxViews"
                )
            ),
            MCPToolDocSpec(
                id: "rack_inventory",
                name: "rack_inventory",
                parametersSummary: "scope?: all|brew|vfox|aliases, filter?: String, limit?: Int, offset?: Int",
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                description: String(
                    localized: "mcp.tool.inventory.desc",
                    defaultValue:
                        "Returns paginated summaries of installed Formulae/Casks, active vfox plugins/versions, and short launch aliases without dumping raw brew info.",
                    table: "AuxViews"
                ),
                outputContract: String(
                    localized: "mcp.tool.inventory.contract",
                    defaultValue: "Read-only · Default 30 / max 50 items per page",
                    table: "AuxViews"
                )
            ),
            MCPToolDocSpec(
                id: "rack_plan_action",
                name: "rack_plan_action",
                parametersSummary:
                    "action: install|upgrade|uninstall|switch_sdk, targets: [String], project_path?: String",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: false,
                description: String(
                    localized: "mcp.tool.plan_action.desc",
                    defaultValue:
                        "Classifies targets across Homebrew and vfox, writes a pure-intent 0600 plan file (30 min TTL, 50-file LRU), and returns a cmdrack://review-plan/<id> deep link.",
                    table: "AuxViews"
                ),
                outputContract: String(
                    localized: "mcp.tool.plan_action.contract",
                    defaultValue: "No host mutations · Single-use GUI re-verification with live --dry-run",
                    table: "AuxViews"
                )
            ),
        ]
    }

}
