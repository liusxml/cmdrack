import AppKit
import Foundation
import Observation
import RackCore

extension TerminalStore {
    // MARK: - Environment Variable Editor

    func beginNewEnvEntry() {
        envDraftRevision &+= 1
        editingEnvEntryID = nil
        envNameDraft = ""
        envValueDraft = ""
        envValidationMessage = nil
    }

    func beginEditingEnvEntry(_ entry: ShellEntry) {
        envDraftRevision &+= 1
        editingEnvEntryID = entry.id
        envNameDraft = entry.name
        envValueDraft = entry.value
        validateEnvNameDraft()
    }

    func validateEnvNameDraft() {
        let trimmed = envNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            envValidationMessage = nil
            return
        }

        do {
            try ShellConfigStore.validateEnvVarName(trimmed)
            if let conflict = envEntries.first(where: { $0.name == trimmed && $0.id != editingEnvEntryID }) {
                envValidationMessage = String(
                    localized: "terminal.validation.env_duplicate",
                    defaultValue: "Environment variable '\(conflict.name)' already exists.",
                    table: "AuxViews"
                )
                return
            }
            envValidationMessage = nil
        } catch {
            switch error {
            case let .forbiddenEnvVarOverwrite(name):
                envValidationMessage = String(
                    localized: "terminal.validation.env_forbidden",
                    defaultValue: "Overwriting protected variable '\(name)' (PATH/HOME/SHELL) is blocked.",
                    table: "AuxViews"
                )
            case let .invalidEnvVarName(name):
                envValidationMessage = String(
                    localized: "terminal.validation.env_invalid",
                    defaultValue:
                        "'\(name)' is not a valid POSIX identifier (use letters, digits, and '_' starting with a letter or '_').",
                    table: "AuxViews"
                )
            default:
                envValidationMessage = error.localizedDescription()
            }
        }
    }

    func saveEnvDraft() async {
        guard let appState, !isSavingShell else { return }
        validateEnvNameDraft()
        let trimmedName = envNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, envValidationMessage == nil else {
            if trimmedName.isEmpty {
                envValidationMessage = String(
                    localized: "terminal.validation.env_empty",
                    defaultValue: "Enter an environment variable name.",
                    table: "AuxViews"
                )
            }
            return
        }

        let savedRevision = envDraftRevision
        let existing = editingEnvEntryID.flatMap { id in shellEntries.first(where: { $0.id == id }) }
        let entry = ShellEntry(
            id: existing?.id ?? UUID().uuidString,
            kind: .env,
            name: trimmedName,
            value: envValueDraft,
            presetID: nil,
            enabled: existing?.enabled ?? true,
            sortOrder: existing?.sortOrder ?? nextSortOrder(for: .env)
        )

        let succeeded = await commitShellEntryMutation(
            entry,
            deleteID: nil,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.env_saved",
                defaultValue: "Saved environment variable '\(entry.name)' and verified shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
        )
        if succeeded && envDraftRevision == savedRevision {
            beginNewEnvEntry()
        }
    }

    // MARK: - Alias Editor

    func beginNewAliasEntry() {
        aliasDraftRevision &+= 1
        editingAliasEntryID = nil
        aliasNameDraft = ""
        aliasValueDraft = ""
        aliasValidationMessage = nil
    }

    func beginEditingAliasEntry(_ entry: ShellEntry) {
        aliasDraftRevision &+= 1
        editingAliasEntryID = entry.id
        aliasNameDraft = entry.name
        aliasValueDraft = entry.value
        validateAliasNameDraft()
    }

    func validateAliasNameDraft() {
        let trimmed = aliasNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            aliasValidationMessage = nil
            return
        }

        guard ShellConfigStore.isValidZshAliasOrFunctionName(trimmed) else {
            aliasValidationMessage = String(
                localized: "terminal.validation.alias_invalid",
                defaultValue:
                    "'\(trimmed)' is not a valid Zsh alias name (start with a letter or '_', use letters, digits, '_', '-', or '.').",
                table: "AuxViews"
            )
            return
        }

        if let conflict = aliasEntries.first(where: { $0.name == trimmed && $0.id != editingAliasEntryID }) {
            aliasValidationMessage = String(
                localized: "terminal.validation.alias_duplicate",
                defaultValue: "Alias '\(conflict.name)' already exists.",
                table: "AuxViews"
            )
            return
        }
        aliasValidationMessage = nil
    }

    func saveAliasDraft() async {
        guard let appState, !isSavingShell else { return }
        validateAliasNameDraft()
        let trimmedName = aliasNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = aliasValueDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedName.isEmpty, !trimmedValue.isEmpty, aliasValidationMessage == nil else {
            if trimmedName.isEmpty || trimmedValue.isEmpty {
                aliasValidationMessage = String(
                    localized: "terminal.validation.alias_empty",
                    defaultValue: "Enter both an alias name and target command.",
                    table: "AuxViews"
                )
            }
            return
        }

        let savedRevision = aliasDraftRevision
        let existing = editingAliasEntryID.flatMap { id in shellEntries.first(where: { $0.id == id }) }
        let entry = ShellEntry(
            id: existing?.id ?? UUID().uuidString,
            kind: .alias,
            name: trimmedName,
            value: trimmedValue,
            presetID: nil,
            enabled: existing?.enabled ?? true,
            sortOrder: existing?.sortOrder ?? nextSortOrder(for: .alias)
        )

        let succeeded = await commitShellEntryMutation(
            entry,
            deleteID: nil,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.alias_saved",
                defaultValue: "Saved alias '\(entry.name)' and verified shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
        )
        if succeeded && aliasDraftRevision == savedRevision {
            beginNewAliasEntry()
        }
    }

    // MARK: - Toggle, Delete & Explicit Sync (`shell.zsh`)

    func setEntryEnabled(_ entry: ShellEntry, enabled: Bool) async {
        guard let appState else { return }
        let updated = ShellEntry(
            id: entry.id,
            kind: entry.kind,
            name: entry.name,
            value: entry.value,
            presetID: entry.presetID,
            enabled: enabled,
            sortOrder: entry.sortOrder
        )
        await commitShellEntryMutation(
            updated,
            deleteID: nil,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.shell_synced",
                defaultValue: "Validated and updated ~/.config/cmdrack/shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
        )
    }

    func deleteEntry(_ entry: ShellEntry) async {
        guard let appState, !isSavingShell else { return }
        let succeeded = await commitShellEntryMutation(
            nil,
            deleteID: entry.id,
            appState: appState,
            successMessage: String(
                localized: "terminal.status.entry_deleted",
                defaultValue: "Removed '\(entry.name)' and updated shell.zsh.",
                table: "AuxViews"
            )
        )
        if succeeded {
            if editingEnvEntryID == entry.id {
                beginNewEnvEntry()
            }
            if editingAliasEntryID == entry.id {
                beginNewAliasEntry()
            }
        }
    }

    func syncManagedShellNow() async {
        guard let appState else { return }
        isSavingShell = true
        errorBannerMessage = nil
        syntaxValidationError = nil
        defer { isSavingShell = false }

        do {
            let result = try await appState.shellConfigStore.syncManagedShellFromStateStore()
            lastBackupURL = result.backupURL
            syntaxValidationSucceededAt = Date()
            statusBannerMessage = String(
                localized: "terminal.status.shell_synced",
                defaultValue: "Validated and updated ~/.config/cmdrack/shell.zsh via /bin/zsh -n.",
                table: "AuxViews"
            )
            await refresh()
        } catch {
            handleShellWriteError(error, appState: appState)
        }
    }

    func dismissStatusBanner() {
        statusBannerMessage = nil
        lastBackupURL = nil
    }

    func dismissSyntaxError() {
        syntaxValidationError = nil
    }

    func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        let reachable = (try? url.checkResourceIsReachable()) == true
        if reachable {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let parent = url.deletingLastPathComponent()
            NSWorkspace.shared.open(parent)
        }
    }

    // MARK: - Display Redaction Helpers

    internal static let sensitiveEnvVarExactNames: Set<String> = [
        "HOMEBREW_GITHUB_API_TOKEN",
        "HOMEBREW_DOCKER_REGISTRY_TOKEN",
        "HOMEBREW_GITHUB_PACKAGES_TOKEN",
        "GITHUB_TOKEN",
    ]

    internal static let sensitiveEnvVarSuffixes: [String] = [
        "_TOKEN",
        "_SECRET",
        "_PASSWORD",
        "_PASSWD",
        "_API_KEY",
        "_PRIVATE_KEY",
        "_ACCESS_KEY",
        "_AUTH_KEY",
    ]

    static func isSensitiveEnvVarName(_ name: String) -> Bool {
        let upper = name.uppercased()
        if sensitiveEnvVarExactNames.contains(upper) {
            return true
        }
        return sensitiveEnvVarSuffixes.contains { upper.hasSuffix($0) }
    }

    /// Masks sensitive environment variable values BEFORE POSIX single-quoting so values containing
    /// apostrophes (`'`) can never break downstream single-quote redaction regexes.
    static func formatDisplayLine(for entry: ShellEntry, prefix: String) -> String {
        if entry.kind == .env && isSensitiveEnvVarName(entry.name) {
            return "\(prefix)\(entry.name)='[REDACTED]'"
        }
        let safeValue = CredentialRedactor.redact(entry.value)
        return CredentialRedactor.redact(
            "\(prefix)\(entry.name)=\(ShellConfigStore.posixSingleQuoted(safeValue))"
        )
    }

    // MARK: - Private Atomic Write & Validation Helpers

    /// Delegates validation (`/bin/zsh -n`), atomic `shell.zsh` write, `state.db` commit, and rollback
    /// to `ShellConfigStore.applyManagedShellEntryMutation` inside its per-path FIFO serializer.
    @discardableResult
    internal func commitShellEntryMutation(
        _ upsertEntry: ShellEntry?,
        deleteID: String?,
        appState: AppShellState,
        successMessage: String
    ) async -> Bool {
        guard !isSavingShell else { return false }
        isSavingShell = true
        errorBannerMessage = nil
        syntaxValidationError = nil
        defer { isSavingShell = false }

        do {
            let writeResult = try await appState.shellConfigStore.applyManagedShellEntryMutation(
                upsert: upsertEntry,
                deleteID: deleteID
            )
            lastBackupURL = writeResult.backupURL
            syntaxValidationSucceededAt = Date()
            statusBannerMessage = successMessage
            await refresh()
            return true
        } catch {
            handleShellWriteError(error, appState: appState)
            return false
        }
    }

    internal func handleShellWriteError(_ error: RackError, appState: AppShellState) {
        switch error {
        case let .shellSyntaxInvalid(stderr):
            syntaxValidationErrorTarget = .managedShellScript
            syntaxValidationError = stderr
        case .invalidEnvVarName, .forbiddenEnvVarOverwrite:
            envValidationMessage = error.localizedDescription()
        default:
            errorBannerMessage = error.localizedDescription()
            appState.errorCenter.present(error, context: "Validate & Write shell.zsh")
        }
    }

    internal func nextSortOrder(for kind: ShellEntryKind) -> Int {
        let maxOrder = shellEntries.filter { $0.kind == kind }.map(\.sortOrder).max() ?? -1
        return maxOrder + 1
    }
}
