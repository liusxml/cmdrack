import AppKit
import Foundation
import Observation
import RackCore
import UniformTypeIdentifiers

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

    private(set) var currentHostBundleURL: URL = Bundle.main.bundleURL
    private(set) var validatedHostBundleURL: URL?
    private(set) var isInstallLocationSupported = false
    private(set) var usesIsolatedTestBundleFallback = false

    private(set) var cliSymlinkStatus: CLISymlinkStatus?
    private(set) var auditReport = AIClientAuditReport(entries: [], brewMCPOverlaps: [])
    private(set) var clientSnippets: [AIClientKind: AIClientIntegrationSnippet] = [:]
    var selectedManualClient: AIClientKind = .cursor

    private(set) var skillMarkdown = ""
    private(set) var lastExportedSkillURL: URL?

    // Claude Desktop Mutation Sheet
    var pendingClaudeSheet: PendingClaudeDesktopSheet?
    var allowClaudeSymlinkTargetWrite = false
    private(set) var isMutatingClaudeDesktop = false
    private(set) var lastClaudeBackupURL: URL?

    // MCP Audit Log
    private(set) var auditLogEntries: [MCPLogEntry] = [] {
        didSet {
            recomputeFilteredAuditLogEntries()
        }
    }
    private(set) var filteredAuditLogEntries: [MCPLogEntry] = []
    private(set) var redactedAuditSummariesByKey: [String: String] = [:]
    private(set) var auditLogErrorMessage: String?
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
    private(set) var isLoading = false
    private(set) var isUpdatingSymlink = false
    private(set) var statusBannerMessage: String?
    private(set) var errorBannerMessage: String?

    // MARK: - Internal Handles

    @ObservationIgnored private weak var appState: AppState?
    @ObservationIgnored private let eventSubscription = RackEventBusSubscription()
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var needsRefresh = false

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

    private func recomputeFilteredAuditLogEntries() {
        filteredAuditLogEntries = auditLogEntries.filter { entry in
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

    private static func makeToolDocs() -> [MCPToolDocSpec] {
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

    // MARK: - Lifecycle & Event Bus

    func activate(with appState: AppState) async {
        let needsBind = self.appState !== appState || !eventSubscription.isActive
        self.appState = appState
        eventSubscription.ensureStarted(on: appState.eventBus, force: needsBind) { [weak self] event in
            guard let self else { return }
            switch event {
            case .diagnosticsUpdated, .brewInventoryChanged, .vfoxInventoryChanged, .shellConfigChanged:
                if self.appState?.selectedSection == .aiMCP {
                    await self.refresh()
                } else {
                    self.needsRefresh = true
                }
            default:
                break
            }
        }
        // Always revalidate disk-backed MCP logs and AI client config files on activation
        // (external MCP clients can append to mcp.jsonl or edit configs without a GUI event)
        // while preserving retained filter selections.
        needsRefresh = false
        await refresh()
        if !Task.isCancelled {
            hasStarted = true
        } else {
            needsRefresh = true
        }
    }

    func bind(to appState: AppState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

    func resetForCleanup(rebindTo appState: AppState) {
        stopListening()
        self.appState = appState
        hasStarted = false
        needsRefresh = true
        cliSymlinkStatus = nil
        auditReport = AIClientAuditReport(entries: [], brewMCPOverlaps: [])
        clientSnippets = [:]
        skillMarkdown = ""
        lastExportedSkillURL = nil
        pendingClaudeSheet = nil
        allowClaudeSymlinkTargetWrite = false
        lastClaudeBackupURL = nil
        auditLogEntries = []
        redactedAuditSummariesByKey = [:]
        auditLogErrorMessage = nil
        auditToolFilter = "all"
        auditStatusFilter = .all
        statusBannerMessage = nil
        errorBannerMessage = nil
        eventSubscription.start(on: appState.eventBus) { [weak self] event in
            guard let self else { return }
            switch event {
            case .diagnosticsUpdated, .brewInventoryChanged, .vfoxInventoryChanged, .shellConfigChanged:
                if self.appState?.selectedSection == .aiMCP {
                    await self.refresh()
                } else {
                    self.needsRefresh = true
                }
            default:
                break
            }
        }
    }

    func stopListening() {
        eventSubscription.stop()
    }

    // MARK: - Refresh Audit, Symlink, Snippets & MCP Log

    func refresh() async {
        guard let appState else { return }
        isLoading = true
        errorBannerMessage = nil
        defer { isLoading = false }

        let adapter = appState.aiClientConfigAdapter
        currentHostBundleURL = Bundle.main.bundleURL

        if let validated = try? adapter.validateHostAppBundleURL(from: currentHostBundleURL) {
            validatedHostBundleURL = validated
            isInstallLocationSupported = true
            usesIsolatedTestBundleFallback = false
        } else {
            validatedHostBundleURL = nil
            isInstallLocationSupported = false
            usesIsolatedTestBundleFallback = appState.isUITestMode || appState.isPreviewMode
        }

        let expectedBundle = effectiveBundleURLForRegistration
        cliSymlinkStatus = adapter.cliSymlinkStatus(expectedAppBundleURL: expectedBundle)
        auditReport = adapter.auditRegisteredConfigurations(expectedAppBundleURL: expectedBundle)

        // Generate snippets using validated bundle, falling back to canonical /Applications/CmdRack.app for read-only display.
        let snippetBundleURL =
            expectedBundle ?? URL(fileURLWithPath: "/Applications/CmdRack.app", isDirectory: true)
        if let snippets = try? adapter.generateAllClientSnippets(appBundleURL: snippetBundleURL) {
            clientSnippets = Dictionary(uniqueKeysWithValues: snippets.map { ($0.client, $0) })
        }

        skillMarkdown = adapter.exportSkillMarkdown(cliCommand: effectiveSkillCLICommand)
        let needsAttention =
            (!isInstallLocationSupported && !usesIsolatedTestBundleFallback)
            || !auditReport.brewMCPOverlaps.isEmpty
        appState.updateSidebarBadges(hasMCPAttention: needsAttention)
        refreshAuditLogOnly()
    }

    func refreshAuditLogOnly() {
        guard let appState else { return }
        do {
            let entries = try appState.diagnosticsLogger.readMCPAuditEntries(limit: 200)
            let reversedEntries = Array(entries.reversed())
            var redactedMap: [String: String] = [:]
            redactedMap.reserveCapacity(reversedEntries.count)
            for entry in reversedEntries {
                redactedMap[Self.auditEntryCacheKey(for: entry)] = CredentialRedactor.redact(entry.summary)
            }
            redactedAuditSummariesByKey = redactedMap
            auditLogEntries = reversedEntries
            auditLogErrorMessage = nil
        } catch {
            auditLogErrorMessage = error.localizedDescription()
        }
    }

    // MARK: - CLI Symlink Toggle

    func setCLISymlinkEnabled(_ enabled: Bool) async {
        guard let appState else { return }
        isUpdatingSymlink = true
        errorBannerMessage = nil
        defer { isUpdatingSymlink = false }

        do throws(RackError) {
            if enabled {
                guard let bundleURL = effectiveBundleURLForRegistration else {
                    throw RackError.invalidAppInstallLocation(currentPath: currentHostBundleURL.path)
                }
                let result = try appState.aiClientConfigAdapter.installCLISymlink(appBundleURL: bundleURL)
                if result.usedFallbackLocation {
                    statusBannerMessage = String(
                        localized: "mcp.status.symlink_installed_fallback",
                        defaultValue:
                            "Installed CLI symlink at \(result.symlinkURL.path) (fallback because Homebrew bin/ was not writable). Ensure ~/.local/bin is in PATH.",
                        table: "AuxViews"
                    )
                } else {
                    statusBannerMessage = String(
                        localized: "mcp.status.symlink_installed",
                        defaultValue: "Installed CLI symlink at \(result.symlinkURL.path).",
                        table: "AuxViews"
                    )
                }
            } else {
                let removed = try appState.aiClientConfigAdapter.removeCLISymlink()
                if removed.isEmpty {
                    statusBannerMessage = String(
                        localized: "mcp.status.symlink_none_removed",
                        defaultValue: "No CmdRack-managed CLI symlink was present.",
                        table: "AuxViews"
                    )
                } else {
                    statusBannerMessage = String(
                        localized: "mcp.status.symlink_removed",
                        defaultValue: "Removed CmdRack CLI symlink.",
                        table: "AuxViews"
                    )
                }
            }
            await refresh()
        } catch {
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Manage cmdrack CLI Symlink")
        }
    }

    // MARK: - SKILL.md Copy & Export

    func copySkillMarkdown() {
        lastExportedSkillURL = nil
        RackPasteboard.copy(skillMarkdown)
        statusBannerMessage = String(
            localized: "mcp.status.skill_copied",
            defaultValue: "Copied Coding Agent SKILL.md to the clipboard.",
            table: "AuxViews"
        )
    }

    func exportSkillMarkdownWithSavePanel() {
        guard let appState else { return }
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        let markdownType = UTType(filenameExtension: "md") ?? .plainText
        savePanel.allowedContentTypes = [markdownType, .plainText]
        savePanel.nameFieldStringValue = "SKILL.md"
        savePanel.prompt = String(
            localized: "mcp.skill.save_prompt", defaultValue: "Export SKILL.md", table: "AuxViews")

        guard savePanel.runModal() == .OK, let destinationURL = savePanel.url else {
            return
        }

        do {
            try Data(skillMarkdown.utf8).write(to: destinationURL, options: .atomic)
            lastExportedSkillURL = destinationURL
            statusBannerMessage = String(
                localized: "mcp.status.skill_exported",
                defaultValue: "Exported SKILL.md to \(destinationURL.path).",
                table: "AuxViews"
            )
        } catch {
            appState.errorCenter.present(error: error, context: "Export Coding Agent SKILL.md")
        }
    }

    // MARK: - Claude Desktop Registration & Unregistration

    func requestClaudeDesktopPreview(kind: ClaudeDesktopMutationKind) {
        guard let appState else { return }
        errorBannerMessage = nil
        allowClaudeSymlinkTargetWrite = false

        do throws(RackError) {
            let preview: ClaudeDesktopConfigPreview
            switch kind {
            case .register:
                guard let bundleURL = effectiveBundleURLForRegistration else {
                    throw RackError.invalidAppInstallLocation(currentPath: currentHostBundleURL.path)
                }
                preview = try appState.aiClientConfigAdapter.previewClaudeDesktopRegistration(
                    appBundleURL: bundleURL
                )
            case .unregister:
                preview = try appState.aiClientConfigAdapter.previewClaudeDesktopRemoval()
            }

            let configURL = appState.paths.claudeDesktopConfigURL
            let isSymlink = (try? configURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
            let resolvedTarget =
                isSymlink ? configURL.resolvingSymlinksInPath().standardizedFileURL.path : nil

            pendingClaudeSheet = PendingClaudeDesktopSheet(
                kind: kind,
                preview: preview,
                symlinkPath: isSymlink ? configURL.path : nil,
                symlinkTarget: resolvedTarget
            )
        } catch {
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Preview Claude Desktop MCP Config")
        }
    }

    func confirmPendingClaudeMutation() async {
        guard let appState, let pending = pendingClaudeSheet else { return }
        isMutatingClaudeDesktop = true
        errorBannerMessage = nil
        defer { isMutatingClaudeDesktop = false }

        do throws(RackError) {
            let result: ClaudeDesktopConfigApplyResult
            switch pending.kind {
            case .register:
                guard let bundleURL = effectiveBundleURLForRegistration else {
                    throw RackError.invalidAppInstallLocation(currentPath: currentHostBundleURL.path)
                }
                result = try appState.aiClientConfigAdapter.registerClaudeDesktop(
                    appBundleURL: bundleURL,
                    allowSymlinkTargetWrite: allowClaudeSymlinkTargetWrite,
                    expectedSymlinkTarget: pending.symlinkTarget
                )
            case .unregister:
                result = try appState.aiClientConfigAdapter.unregisterClaudeDesktop(
                    allowSymlinkTargetWrite: allowClaudeSymlinkTargetWrite,
                    expectedSymlinkTarget: pending.symlinkTarget
                )
            }

            switch result {
            case let .applied(_, backupURL, _, changed):
                lastClaudeBackupURL = backupURL
                pendingClaudeSheet = nil
                allowClaudeSymlinkTargetWrite = false
                if changed {
                    statusBannerMessage =
                        pending.kind == .register
                        ? String(
                            localized: "mcp.status.claude_registered",
                            defaultValue:
                                "Registered CmdRack MCP server in Claude Desktop config (backup created). Restart Claude Desktop to load.",
                            table: "AuxViews"
                        )
                        : String(
                            localized: "mcp.status.claude_unregistered",
                            defaultValue:
                                "Removed 'cmdrack' from Claude Desktop config while preserving other servers.",
                            table: "AuxViews"
                        )
                } else {
                    statusBannerMessage = String(
                        localized: "mcp.status.claude_unchanged",
                        defaultValue: "Claude Desktop configuration is already up to date.",
                        table: "AuxViews"
                    )
                }
                await refresh()

            case let .degradedToSnippet(reason, snippet, configURL):
                pendingClaudeSheet = PendingClaudeDesktopSheet(
                    kind: pending.kind,
                    preview: .degradedToSnippet(reason: reason, snippet: snippet, configURL: configURL),
                    symlinkPath: pending.symlinkPath,
                    symlinkTarget: pending.symlinkTarget
                )
            }
        } catch {
            if case let .configSymlinkDetected(path, target) = error {
                allowClaudeSymlinkTargetWrite = false
                let refreshedPreview: ClaudeDesktopConfigPreview
                switch pending.kind {
                case .register:
                    if let bundleURL = effectiveBundleURLForRegistration,
                        let updatedPreview = try? appState.aiClientConfigAdapter.previewClaudeDesktopRegistration(
                            appBundleURL: bundleURL
                        )
                    {
                        refreshedPreview = updatedPreview
                    } else {
                        refreshedPreview = pending.preview
                    }
                case .unregister:
                    if let updatedPreview = try? appState.aiClientConfigAdapter.previewClaudeDesktopRemoval() {
                        refreshedPreview = updatedPreview
                    } else {
                        refreshedPreview = pending.preview
                    }
                }
                pendingClaudeSheet = PendingClaudeDesktopSheet(
                    kind: pending.kind,
                    preview: refreshedPreview,
                    symlinkPath: path,
                    symlinkTarget: target
                )
            } else {
                errorBannerMessage = error.localizedDescription()
                appState.errorCenter.present(error, context: "Update Claude Desktop MCP Config")
            }
        }
    }

    // MARK: - Copy & Finder Utilities

    func copySnippet(_ text: String, clientName: String) {
        lastExportedSkillURL = nil
        RackPasteboard.copy(text)
        statusBannerMessage = String(
            localized: "mcp.status.snippet_copied",
            defaultValue: "Copied \(clientName) MCP configuration snippet to the clipboard.",
            table: "AuxViews"
        )
    }

    func copyAuditLogSummary() {
        lastExportedSkillURL = nil
        let lines = filteredAuditLogEntries.map { entry in
            let ts = ISO8601DateFormatter().string(from: entry.timestamp)
            let status = entry.ok ? "ok" : "error(\(entry.errorCode ?? "unknown"))"
            let summary = CredentialRedactor.sanitizeAndRedact(entry.summary, maxLength: 400)
            return
                "[\(ts)] \(entry.tool) \(status) \(entry.durationMS)ms cid=\(entry.correlationID.uuidString.lowercased()) \(summary)"
        }
        let payload = CredentialRedactor.redact(lines.joined(separator: "\n"))
        RackPasteboard.copy(payload)
        statusBannerMessage = String(
            localized: "mcp.status.audit_copied",
            defaultValue: "Copied sanitized MCP audit log summary to the clipboard.",
            table: "AuxViews"
        )
    }

    func revealPathOrDirectoryInFinder(fileURL: URL?, directoryURL: URL) {
        if let fileURL, (try? fileURL.checkResourceIsReachable()) == true {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return
        }
        if (try? directoryURL.checkResourceIsReachable()) == true {
            NSWorkspace.shared.activateFileViewerSelecting([directoryURL])
            return
        }
        let parent = directoryURL.deletingLastPathComponent()
        if (try? parent.checkResourceIsReachable()) == true {
            NSWorkspace.shared.open(parent)
        }
    }

    func openApplicationsFolder() {
        guard let appState else { return }
        NSWorkspace.shared.open(appState.paths.defaultApplicationsDirectoryURL)
    }

    func revealMCPLogInFinder() {
        guard let appState else { return }
        revealPathOrDirectoryInFinder(fileURL: appState.paths.mcpLogFileURL, directoryURL: appState.paths.logsDirURL)
    }

    func dismissStatusBanner() {
        statusBannerMessage = nil
        lastExportedSkillURL = nil
    }
}
