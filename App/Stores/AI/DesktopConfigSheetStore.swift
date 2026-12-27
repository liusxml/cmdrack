import AppKit
import CoreTransferable
import Foundation
import Observation
import RackCore
import UniformTypeIdentifiers

extension AIMCPStore {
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

}
