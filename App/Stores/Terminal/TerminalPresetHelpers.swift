import AppKit
import Foundation
import Observation
import RackCore

extension TerminalStore {
    // MARK: - Refresh

    func refresh() async {
        guard let appState else { return }
        isLoading = true
        errorBannerMessage = nil
        defer { isLoading = false }

        do {
            let chain = try appState.shellConfigStore.scanStartupChain()
            let entries = try appState.stateStore.listShellEntries(enabledOnly: false)
            let launchAliases = try appState.stateStore.listLaunchAliases(enabledOnly: true)
            let installed = try appState.catalogStore.listInstalledInventory()

            scanResult = chain
            shellEntries = entries
            installedFormulaTokens = Set(installed.filter { $0.kind == .formula }.map(\.token))
            installedCaskTokens = Set(installed.filter { $0.kind == .cask }.map(\.token))

            let shellFileURL = appState.paths.managedShellFileURL
            managedShellExistsOnDisk =
                (try? shellFileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true

            let preview = try appState.shellConfigStore.previewManagedShellScript(
                entries: entries,
                launchAliases: launchAliases
            )
            managedShellHasPendingChanges = preview.hasChanges
            let maskedEntries = entries.map { entry in
                let safeValue: String =
                    if entry.kind == .env && Self.isSensitiveEnvVarName(entry.name) {
                        "[REDACTED]"
                    } else {
                        CredentialRedactor.redact(entry.value)
                    }
                return ShellEntry(
                    id: entry.id,
                    kind: entry.kind,
                    name: entry.name,
                    value: safeValue,
                    presetID: entry.presetID,
                    enabled: entry.enabled,
                    sortOrder: entry.sortOrder
                )
            }
            let displayScript = try appState.shellConfigStore.renderManagedShellScript(
                entries: maskedEntries,
                launchAliases: launchAliases
            )
            managedShellPreview = CredentialRedactor.redact(displayScript)
        } catch {
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Inspect Terminal Configuration") { [weak self] in
                await self?.refresh()
            }
        }
    }

    func retryInventoryRefreshOnly() async {
        guard let appState, !isRefreshingInventory else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.brew.rawValue, activeTask: busyTask),
                context: "Refresh Homebrew Inventory"
            )
            return
        }

        isRefreshingInventory = true
        errorBannerMessage = nil
        defer { isRefreshingInventory = false }

        do {
            _ = try await appState.brewService.refreshInstalledInventory()
            inventoryRefreshWarningMessage = nil
            statusBannerMessage = String(
                localized: "terminal.status.inventory_refreshed",
                defaultValue: "Refreshed Homebrew installed inventory.",
                table: "AuxViews"
            )
            await refresh()
        } catch {
            inventoryRefreshWarningMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Refresh Homebrew Inventory") { [weak self] in
                await self?.retryInventoryRefreshOnly()
            }
        }
    }

    func dismissInventoryRefreshWarning() {
        inventoryRefreshWarningMessage = nil
    }

    func togglePresetInitEntry(for preset: ShellToolPreset, enabled: Bool) async {
        guard let appState, let snippet = preset.shellInitSnippet else { return }
        let existing = presetInitEntriesByPresetID[preset.id]
        let sortOrder =
            existing?.sortOrder
            ?? (ShellConfigStore.builtInPresets.firstIndex(where: { $0.id == preset.id }) ?? 0)
        let updatedEntry = ShellEntry(
            id: existing?.id ?? "preset:\(preset.id)",
            kind: .presetInit,
            name: preset.id,
            value: existing?.value ?? snippet,
            presetID: preset.id,
            enabled: enabled,
            sortOrder: sortOrder
        )

        await commitShellEntryMutation(
            updatedEntry,
            deleteID: nil,
            appState: appState,
            successMessage: enabled
                ? String(
                    localized: "terminal.status.preset_init_on",
                    defaultValue: "Enabled \(preset.displayName) initialization in shell.zsh.",
                    table: "AuxViews"
                )
                : String(
                    localized: "terminal.status.preset_init_off",
                    defaultValue: "Disabled \(preset.displayName) initialization in shell.zsh.",
                    table: "AuxViews"
                )
        )
    }

    internal func applyStarshipPlainTextPresetIfSafe(paths: AppPaths) throws(RackError) {
        let configDir = paths.homeDirectoryURL.appendingPathComponent(".config", isDirectory: true)
        let starshipConfigURL = configDir.appendingPathComponent("starship.toml", isDirectory: false)

        if let dirValues = try? configDir.resourceValues(forKeys: [.isSymbolicLinkKey]),
            dirValues.isSymbolicLink == true
        {
            throw .configSymlinkDetected(
                path: configDir.path,
                target: configDir.resolvingSymlinksInPath().path
            )
        }

        if let values = try? starshipConfigURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
            values.isSymbolicLink == true
        {
            throw .configSymlinkDetected(
                path: starshipConfigURL.path,
                target: starshipConfigURL.resolvingSymlinksInPath().path
            )
        }

        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: configDir, withIntermediateDirectories: true)

            if (try? starshipConfigURL.checkResourceIsReachable()) == true {
                let existingData = try Data(contentsOf: starshipConfigURL)
                let backupDir = paths.backupsDirURL.appendingPathComponent(
                    "starship-\(Int(Date().timeIntervalSince1970))",
                    isDirectory: true
                )
                try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)
                let backupFile = backupDir.appendingPathComponent("starship.toml", isDirectory: false)
                try existingData.write(to: backupFile, options: .atomic)
            }

            let plainTextPreset = """
                # CmdRack Plain Text Starship Preset (no Nerd Font glyphs required)
                add_newline = false

                [character]
                success_symbol = "[>](bold green)"
                error_symbol = "[x](bold red)"

                [git_branch]
                symbol = "git:"

                [nodejs]
                symbol = "node "

                [python]
                symbol = "py "

                [golang]
                symbol = "go "

                [rust]
                symbol = "rs "
                """
            try Data(plainTextPreset.utf8).write(to: starshipConfigURL, options: .atomic)
        } catch {
            throw .ioError(path: starshipConfigURL.path, detail: error.localizedDescription)
        }
    }
}
