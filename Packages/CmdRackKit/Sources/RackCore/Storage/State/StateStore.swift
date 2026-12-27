public import Foundation

/// Thin Strangler facade over `state.db` v2 repositories preserving legacy `StateStore` APIs.
/// All reads degrade gracefully to defaults/empty collections in read-only cold-start mode.
public struct StateStore: Sendable {
    public static let defaultQuickLaunchHotkeyHint = AppPreferencesRepo.defaultQuickLaunchHotkeyHint
    public static let defaultBrewCatalogCooldownSeconds = AppPreferencesRepo.defaultBrewCatalogCooldownSeconds

    public let preferences: AppPreferencesRepo
    public let launchAliases: LaunchAliasRepo
    public let shellEntries: ShellEntryRepo
    public let recentProjects: RecentProjectRepo
    public let vfoxProvenance: VfoxProvenanceRepo

    public init(databaseManager: DatabaseManager) {
        self.preferences = AppPreferencesRepo(databaseManager: databaseManager)
        self.launchAliases = LaunchAliasRepo(databaseManager: databaseManager)
        self.shellEntries = ShellEntryRepo(databaseManager: databaseManager)
        self.recentProjects = RecentProjectRepo(databaseManager: databaseManager)
        self.vfoxProvenance = VfoxProvenanceRepo(databaseManager: databaseManager)
    }

    // MARK: - App Preferences

    public func preference<Value: Codable & Sendable>(
        for key: AppPreferenceKey,
        as type: Value.Type = Value.self
    ) throws(RackError) -> Value? {
        try preferences.preference(for: key, as: type)
    }

    public func setPreference<Value: Codable & Sendable>(
        _ value: Value,
        for key: AppPreferenceKey,
        updatedAt: Date = Date()
    ) throws(RackError) {
        try preferences.setPreference(value, for: key, updatedAt: updatedAt)
    }

    public func removePreference(for key: AppPreferenceKey) throws(RackError) {
        try preferences.removePreference(for: key)
    }

    public func uiViewMode() throws(RackError) -> UIViewMode {
        try preferences.preference(for: .uiViewMode, as: UIViewMode.self) ?? .recommended
    }

    public func setUIViewMode(_ mode: UIViewMode, updatedAt: Date = Date()) throws(RackError) {
        try preferences.setPreference(mode, for: .uiViewMode, updatedAt: updatedAt)
    }

    public func proxyMode() throws(RackError) -> ProxyMode {
        try preferences.preference(for: .proxyMode, as: ProxyMode.self) ?? .disabled
    }

    public func setProxyMode(_ mode: ProxyMode, updatedAt: Date = Date()) throws(RackError) {
        try preferences.setPreference(mode, for: .proxyMode, updatedAt: updatedAt)
    }

    public func isOnboardingCompleted() throws(RackError) -> Bool {
        try preferences.preference(for: .onboardingCompleted, as: Bool.self) ?? false
    }

    public func setOnboardingCompleted(_ completed: Bool, updatedAt: Date = Date()) throws(RackError) {
        try preferences.setPreference(completed, for: .onboardingCompleted, updatedAt: updatedAt)
    }

    public func isQuickLaunchEnabled() throws(RackError) -> Bool {
        try preferences.preference(for: .quickLaunchEnabled, as: Bool.self) ?? true
    }

    public func setQuickLaunchEnabled(_ enabled: Bool, updatedAt: Date = Date()) throws(RackError) {
        try preferences.setPreference(enabled, for: .quickLaunchEnabled, updatedAt: updatedAt)
    }

    public func quickLaunchDefaultHotkeyHint() throws(RackError) -> String {
        try preferences.preference(for: .quickLaunchDefaultHotkeyHint, as: String.self)
            ?? Self.defaultQuickLaunchHotkeyHint
    }

    public func setQuickLaunchDefaultHotkeyHint(_ hint: String, updatedAt: Date = Date()) throws(RackError) {
        try preferences.setPreference(hint, for: .quickLaunchDefaultHotkeyHint, updatedAt: updatedAt)
    }

    public func brewCatalogCooldownSeconds() throws(RackError) -> Int {
        try preferences.preference(for: .brewCatalogCooldownSeconds, as: Int.self)
            ?? Self.defaultBrewCatalogCooldownSeconds
    }

    public func setBrewCatalogCooldownSeconds(_ seconds: Int, updatedAt: Date = Date()) throws(RackError) {
        try preferences.setPreference(seconds, for: .brewCatalogCooldownSeconds, updatedAt: updatedAt)
    }

    // MARK: - Launch Aliases

    public func listLaunchAliases(
        origin: LaunchAliasOrigin? = nil,
        enabledOnly: Bool = false
    ) throws(RackError) -> [LaunchAlias] {
        try launchAliases.list(origin: origin, enabledOnly: enabledOnly)
    }

    public func launchAlias(named alias: String) throws(RackError) -> LaunchAlias? {
        try launchAliases.find(named: alias)
    }

    public func launchAliases(forCaskToken caskToken: String) throws(RackError) -> [LaunchAlias] {
        try launchAliases.find(forCaskToken: caskToken)
    }

    public func upsertLaunchAlias(_ record: LaunchAlias) throws(RackError) {
        try launchAliases.upsert(record)
    }

    public func deleteLaunchAlias(id: String) throws(RackError) {
        try launchAliases.delete(id: id)
    }

    public func deleteAutoCaskAliases(forCaskToken caskToken: String) throws(RackError) {
        try launchAliases.deleteAutoCask(forCaskToken: caskToken)
    }

    public func replaceAutoCaskAliases(_ aliases: [LaunchAlias]) throws(RackError) {
        try launchAliases.replaceAutoCask(aliases)
    }

    // MARK: - Shell Entries

    public func listShellEntries(
        kind: ShellEntryKind? = nil,
        enabledOnly: Bool = false
    ) throws(RackError) -> [ShellEntry] {
        try shellEntries.list(kind: kind, enabledOnly: enabledOnly)
    }

    public func upsertShellEntry(_ entry: ShellEntry) throws(RackError) {
        try shellEntries.upsert(entry)
    }

    public func deleteShellEntry(id: String) throws(RackError) {
        try shellEntries.delete(id: id)
    }

    public func updateShellEntryOrder(_ orderedIDs: [String]) throws(RackError) {
        try shellEntries.updateOrder(orderedIDs)
    }

    // MARK: - Recent Projects

    public func recordRecentProject(path: String, openedAt: Date = Date(), maxCount: Int = 20) throws(RackError) {
        try recentProjects.record(path: path, openedAt: openedAt, maxCount: maxCount)
    }

    public func listRecentProjects(limit: Int = 20) throws(RackError) -> [RecentProjectRecord] {
        try recentProjects.list(limit: limit)
    }

    public func removeRecentProject(path: String) throws(RackError) {
        try recentProjects.remove(path: path)
    }
}
