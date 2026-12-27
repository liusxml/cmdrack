public import Foundation

// MARK: - QuickLaunchEngine

/// Headless L2 engine for `.app` bundle scanning, Cask-linked auto-alias lifecycle management,
/// collision-free short alias generation, and `< 5 ms` in-memory ranking for `QuickLauncher`.
public actor QuickLaunchEngine {
    /// Phase 0 locked guardrail (#7): Spotlight alias folder backend is permanently disabled.
    public static let enableSpotlightAliasBackend = false

    /// English 2-letter stop-words blocked from auto-generated short aliases.
    public static let englishStopWords: Set<String> = [
        "an", "as", "at", "be", "by", "do", "go", "he", "if", "in",
        "is", "it", "me", "my", "no", "of", "ok", "on", "or", "so",
        "to", "up", "us", "we",
    ]

    /// Common 2-4 letter POSIX utilities, shells, and developer CLI tools protected from shadowing.
    public static let reservedCLICommands: Set<String> = [
        // 2-letter POSIX & CLI commands
        "ar", "as", "bc", "bg", "cc", "cd", "cp", "dc", "dd", "df",
        "du", "ed", "ex", "fc", "fd", "fg", "go", "id", "jq", "ld",
        "ln", "lp", "ls", "m4", "mv", "nl", "nm", "od", "pr", "ps",
        "rg", "rm", "sh", "su", "tr", "ul", "uv", "vi", "wc", "xz",
        // 3-letter POSIX & CLI commands
        "ag", "awk", "bat", "bun", "cat", "cmp", "col", "cut", "dig", "dir",
        "env", "eza", "fmt", "ftp", "fzf", "gcc", "gdb", "gem", "gh", "git",
        "gpg", "jar", "ksh", "log", "lua", "man", "mvn", "nc", "nix", "npm",
        "npx", "nvm", "obj", "php", "pip", "pkg", "pod", "pop", "pwd", "rev",
        "rpm", "scp", "sed", "seq", "set", "ssh", "sum", "tar", "tee", "tex",
        "top", "tty", "vim", "who", "yes", "zip", "zsh",
        // Common 4-letter dev & shell commands
        "asdf", "brew", "code", "curl", "deno", "diff", "echo", "exit", "find",
        "grep", "head", "java", "kill", "less", "make", "mise", "more", "node",
        "open", "pnpm", "ruby", "rust", "sort", "sudo", "tail", "tmux", "uniq",
        "vfox", "wget", "yarn",
    ]

    /// Combined denylist enforced for auto-generated aliases and terminal function safety.
    public static let reservedAliases: Set<String> = englishStopWords.union(reservedCLICommands)

    public let paths: AppPaths
    public let stateStore: StateStore
    public let catalogStore: CatalogStore
    public let shellConfigStore: ShellConfigStore?

    internal var scannedApps: [InstalledAppRecord] = []
    internal var cachedIndex: QuickLaunchIndex = QuickLaunchIndex(apps: [], aliases: [])
    internal var pendingShellSync = false

    /// Indicates whether a recent alias change has not yet been successfully flushed to `shell.zsh`.
    public var hasPendingShellSync: Bool { pendingShellSync }

    public init(
        paths: AppPaths = .live(),
        stateStore: StateStore,
        catalogStore: CatalogStore,
        shellConfigStore: ShellConfigStore? = nil
    ) {
        self.paths = paths
        self.stateStore = stateStore
        self.catalogStore = catalogStore
        self.shellConfigStore = shellConfigStore
    }

    /// Refreshes both scanned `.app` bundles and `StateStore` launch aliases into the in-memory index.
    @discardableResult
    public func refreshIndex(rescanApplications: Bool = true) throws(RackError) -> QuickLaunchIndex {
        if rescanApplications {
            _ = scanInstalledApplications()
        }
        let aliases = try stateStore.listLaunchAliases(enabledOnly: false)
        let index = QuickLaunchIndex(apps: scannedApps, aliases: aliases)
        self.cachedIndex = index
        return index
    }

    /// Allows seeding pre-built app records and aliases into memory (useful for benchmarks & UI previews).
    public func loadIndex(apps: [InstalledAppRecord], aliases: [LaunchAlias]) {
        self.scannedApps = apps
        self.cachedIndex = QuickLaunchIndex(apps: apps, aliases: aliases)
    }

    /// Returns the current immutable `QuickLaunchIndex` snapshot.
    public func currentIndex() -> QuickLaunchIndex {
        cachedIndex
    }

    /// Performs fast in-memory ranked search over the cached `.app` and `LaunchAlias` index.
    public func search(query: String, limit: Int = 20) -> [QuickLaunchSearchItem] {
        cachedIndex.search(query: query, limit: limit)
    }

    // MARK: - 3. Manual Alias CRUD & Validation

    public func listAliases(origin: LaunchAliasOrigin? = nil, enabledOnly: Bool = false) throws(RackError)
        -> [LaunchAlias]
    {
        try stateStore.listLaunchAliases(origin: origin, enabledOnly: enabledOnly)
    }

    /// Validates a proposed alias name against format rules, POSIX/CLI denylist, and uniqueness.
    public func validateAlias(_ rawAlias: String, excludingID: String? = nil) throws(RackError) -> AliasValidationIssue?
    {
        let normalized = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            return .empty
        }
        guard Self.isValidAliasFormat(normalized) else {
            return .invalidFormat
        }
        if Self.isReservedAlias(normalized) {
            return .reservedCommand(normalized)
        }
        if let existing = try stateStore.launchAlias(named: normalized), existing.id != excludingID {
            return .alreadyInUse(existingTargetPath: existing.targetPath)
        }
        return nil
    }

    @discardableResult
    public func createManualAlias(
        alias rawAlias: String,
        targetPath: String,
        bundleID: String? = nil,
        caskToken: String? = nil,
        syncTerminalFunc: Bool = true,
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) -> LaunchAlias {
        let normalized = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try enforceValidAlias(normalized, excludingID: nil)

        let normalizedTarget = URL(fileURLWithPath: targetPath).standardizedFileURL
        let resolvedBundleID = bundleID ?? Self.readAppBundleRecord(at: normalizedTarget).bundleID

        let record = LaunchAlias(
            alias: normalized,
            targetPath: normalizedTarget.path,
            bundleID: resolvedBundleID,
            caskToken: caskToken,
            origin: .manual,
            enabled: true,
            syncTerminalFunc: syncTerminalFunc,
            createdAt: now,
            updatedAt: now
        )
        try stateStore.upsertLaunchAlias(record)
        _ = try refreshIndex(rescanApplications: false)
        pendingShellSync = true

        if syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }
        return record
    }

    @discardableResult
    public func updateAlias(
        id: String,
        newAlias: String? = nil,
        enabled: Bool? = nil,
        syncTerminalFunc: Bool? = nil,
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) -> LaunchAlias {
        let all = try stateStore.listLaunchAliases(enabledOnly: false)
        guard let existing = all.first(where: { $0.id == id }) else {
            throw .databaseError(detail: "Launch alias '\(id)' not found.")
        }

        let resolvedAlias: String
        if let newAlias {
            let normalized = newAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            try enforceValidAlias(normalized, excludingID: id)
            resolvedAlias = normalized
        } else {
            resolvedAlias = existing.alias
        }

        let updated = LaunchAlias(
            id: existing.id,
            alias: resolvedAlias,
            targetPath: existing.targetPath,
            bundleID: existing.bundleID,
            caskToken: existing.caskToken,
            origin: existing.origin,
            enabled: enabled ?? existing.enabled,
            syncTerminalFunc: syncTerminalFunc ?? existing.syncTerminalFunc,
            createdAt: existing.createdAt,
            updatedAt: now
        )
        try stateStore.upsertLaunchAlias(updated)
        _ = try refreshIndex(rescanApplications: false)
        pendingShellSync = true

        if syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }
        return updated
    }

    public func deleteAlias(
        id: String,
        syncShellConfig: Bool = true,
        now: Date = Date()
    ) async throws(RackError) {
        try stateStore.deleteLaunchAlias(id: id)
        _ = try refreshIndex(rescanApplications: false)
        pendingShellSync = true

        if syncShellConfig, let shellConfigStore {
            try await syncShellFunctions(using: shellConfigStore, now: now)
            pendingShellSync = false
        }
    }

    /// Retries syncing quick-launch Zsh functions to `$HOME/.config/cmdrack/shell.zsh` and clears
    /// `hasPendingShellSync` only when the write succeeds.
    @discardableResult
    public func retryPendingShellSync(now: Date = Date()) async throws(RackError) -> Bool {
        guard let shellConfigStore else {
            pendingShellSync = false
            return false
        }
        try await syncShellFunctions(using: shellConfigStore, now: now)
        pendingShellSync = false
        return true
    }

    // MARK: - Private Helpers

    internal func enforceValidAlias(_ normalized: String, excludingID: String?) throws(RackError) {
        if let issue = try validateAlias(normalized, excludingID: excludingID) {
            switch issue {
            case .empty, .invalidFormat:
                throw .shellSyntaxInvalid(
                    stderr:
                        "Invalid quick-launch alias '\(normalized)'. Use 2-16 lowercase letters, digits, '-', or '_' starting with a letter."
                )
            case let .reservedCommand(cmd):
                throw .shellSyntaxInvalid(
                    stderr: "Alias '\(cmd)' conflicts with a reserved POSIX/CLI command or stop-word."
                )
            case let .alreadyInUse(existingPath):
                throw .shellSyntaxInvalid(
                    stderr: "Alias '\(normalized)' is already assigned to \(existingPath)."
                )
            }
        }
    }

    internal func syncShellFunctions(using store: ShellConfigStore, now: Date) async throws(RackError) {
        _ = try await store.syncManagedShell(from: stateStore, now: now)
    }

    internal static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
