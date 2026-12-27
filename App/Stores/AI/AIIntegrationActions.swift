import AppKit
import CoreTransferable
import Foundation
import Observation
import RackCore
import UniformTypeIdentifiers

extension AIMCPStore {
    // MARK: - Lifecycle & Event Bus

    func activate(with appState: AppShellState) async {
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

    func bind(to appState: AppShellState) async {
        await activate(with: appState)
    }

    func markDirty() {
        needsRefresh = true
    }

    func resetForCleanup(rebindTo appState: AppShellState) {
        stopListening()
        self.appState = appState
        hasStarted = false
        needsRefresh = true
        cliSymlinkStatus = nil
        auditReport = AIClientAuditReport(entries: [], brewMCPOverlaps: [])
        clientSnippets = [:]
        skillMarkdown = ""
        lastExportedSkillURL = nil
        isSkillExporterPresented = false
        pendingSkillExportFile = nil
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

    func requestSkillMarkdownExport() {
        pendingSkillExportFile = SkillMarkdownExportFile(text: skillMarkdown)
        isSkillExporterPresented = true
    }

    func handleSkillMarkdownExportResult(_ result: Result<URL, any Error>) {
        pendingSkillExportFile = nil
        switch result {
        case let .success(destinationURL):
            lastExportedSkillURL = destinationURL
            statusBannerMessage = String(
                localized: "mcp.status.skill_exported",
                defaultValue: "Exported SKILL.md to \(destinationURL.path).",
                table: "AuxViews"
            )
        case let .failure(error):
            if (error as? CocoaError)?.code == .userCancelled {
                return
            }
            appState?.errorCenter.present(error: error, context: "Export Coding Agent SKILL.md")
        }
    }

    func copyText(_ text: String, confirmationMessage: String) {
        lastExportedSkillURL = nil
        RackPasteboard.copy(text)
        statusBannerMessage = confirmationMessage
    }

    func copyAuditLogEntry(_ item: MCPAuditLogRowItem) {
        let entry = item.entry
        let ts = ISO8601DateFormatter().string(from: entry.timestamp)
        let status = entry.ok ? "ok" : "error(\(entry.errorCode ?? "unknown"))"
        let summary = CredentialRedactor.sanitizeAndRedact(entry.summary, maxLength: 400)
        let line =
            "[\(ts)] \(entry.tool) \(status) \(entry.durationMS)ms cid=\(entry.correlationID.uuidString.lowercased()) \(summary)"
        copyText(
            CredentialRedactor.redact(line),
            confirmationMessage: String(
                localized: "mcp.status.audit_copied",
                defaultValue: "Copied sanitized MCP audit log summary to the clipboard.",
                table: "AuxViews"
            )
        )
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
