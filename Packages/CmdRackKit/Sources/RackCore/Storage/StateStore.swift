public import Foundation
import GRDB

/// Locked preference keys stored in `state.db` (`app_preferences`).
/// Aligned strictly with `docs/designs/cmdrack-v0.1-design.md` Section 1 (`state.db` DDL).
public enum AppPreferenceKey: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case uiViewMode = "ui.viewMode"
    case proxyMode = "proxy.mode"
    case onboardingCompleted = "onboarding.completed"
    case quickLaunchEnabled = "quickLaunch.enabled"
    case quickLaunchDefaultHotkeyHint = "quickLaunch.defaultHotkeyHint"
    case brewCatalogCooldownSeconds = "brew.catalogCooldownSeconds"
}

/// Strongly-typed persistence store backed by `state.db`.
/// All reads degrade gracefully to defaults or empty collections when `statePool` is `nil`
/// in read-only cold-start mode.
public struct StateStore: Sendable {
    public static let defaultQuickLaunchHotkeyHint = "⌥Space"
    public static let defaultBrewCatalogCooldownSeconds = 21_600

    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    // MARK: - App Preferences

    public func preference<Value: Codable & Sendable>(
        for key: AppPreferenceKey,
        as type: Value.Type = Value.self
    ) throws(RackError) -> Value? {
        let rawJSON: String? =
            try databaseManager.readState { db in
                try String.fetchOne(
                    db,
                    sql: "SELECT value_json FROM app_preferences WHERE key = ?",
                    arguments: [key.rawValue]
                )
            } ?? nil

        guard let rawJSON else {
            return nil
        }

        do {
            return try JSONDecoder().decode(Value.self, from: Data(rawJSON.utf8))
        } catch {
            throw .jsonDecodeFailed(source: "app_preferences[\(key.rawValue)]", detail: error.localizedDescription)
        }
    }

    public func setPreference<Value: Codable & Sendable>(
        _ value: Value,
        for key: AppPreferenceKey,
        updatedAt: Date = Date()
    ) throws(RackError) {
        let encodedString: String
        do {
            let data = try JSONEncoder().encode(value)
            encodedString = String(decoding: data, as: UTF8.self)
        } catch {
            throw .jsonDecodeFailed(source: "app_preferences[\(key.rawValue)]", detail: error.localizedDescription)
        }

        try databaseManager.writeState { db in
            try db.execute(
                sql: """
                    INSERT INTO app_preferences (key, value_json, updated_at)
                    VALUES (?, ?, ?)
                    ON CONFLICT(key) DO UPDATE SET
                        value_json = excluded.value_json,
                        updated_at = excluded.updated_at
                    """,
                arguments: [key.rawValue, encodedString, updatedAt.timeIntervalSince1970]
            )
        }
    }

    public func removePreference(for key: AppPreferenceKey) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(
                sql: "DELETE FROM app_preferences WHERE key = ?",
                arguments: [key.rawValue]
            )
        }
    }

    public func uiViewMode() throws(RackError) -> UIViewMode {
        try preference(for: .uiViewMode, as: UIViewMode.self) ?? .recommended
    }

    public func setUIViewMode(_ mode: UIViewMode, updatedAt: Date = Date()) throws(RackError) {
        try setPreference(mode, for: .uiViewMode, updatedAt: updatedAt)
    }

    public func proxyMode() throws(RackError) -> ProxyMode {
        try preference(for: .proxyMode, as: ProxyMode.self) ?? .disabled
    }

    public func setProxyMode(_ mode: ProxyMode, updatedAt: Date = Date()) throws(RackError) {
        try setPreference(mode, for: .proxyMode, updatedAt: updatedAt)
    }

    public func isOnboardingCompleted() throws(RackError) -> Bool {
        try preference(for: .onboardingCompleted, as: Bool.self) ?? false
    }

    public func setOnboardingCompleted(_ completed: Bool, updatedAt: Date = Date()) throws(RackError) {
        try setPreference(completed, for: .onboardingCompleted, updatedAt: updatedAt)
    }

    public func isQuickLaunchEnabled() throws(RackError) -> Bool {
        try preference(for: .quickLaunchEnabled, as: Bool.self) ?? true
    }

    public func setQuickLaunchEnabled(_ enabled: Bool, updatedAt: Date = Date()) throws(RackError) {
        try setPreference(enabled, for: .quickLaunchEnabled, updatedAt: updatedAt)
    }

    public func quickLaunchDefaultHotkeyHint() throws(RackError) -> String {
        try preference(for: .quickLaunchDefaultHotkeyHint, as: String.self) ?? Self.defaultQuickLaunchHotkeyHint
    }

    public func setQuickLaunchDefaultHotkeyHint(_ hint: String, updatedAt: Date = Date()) throws(RackError) {
        try setPreference(hint, for: .quickLaunchDefaultHotkeyHint, updatedAt: updatedAt)
    }

    public func brewCatalogCooldownSeconds() throws(RackError) -> Int {
        try preference(for: .brewCatalogCooldownSeconds, as: Int.self) ?? Self.defaultBrewCatalogCooldownSeconds
    }

    public func setBrewCatalogCooldownSeconds(_ seconds: Int, updatedAt: Date = Date()) throws(RackError) {
        try setPreference(seconds, for: .brewCatalogCooldownSeconds, updatedAt: updatedAt)
    }

    // MARK: - Launch Aliases

    public func listLaunchAliases(
        origin: LaunchAliasOrigin? = nil,
        enabledOnly: Bool = false
    ) throws(RackError) -> [LaunchAlias] {
        try databaseManager.readState { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let origin {
                clauses.append("origin = ?")
                arguments.append(origin.rawValue)
            }
            if enabledOnly {
                clauses.append("enabled = 1")
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, alias, target_path, bundle_id, cask_token, origin,
                           enabled, sync_terminal_func, created_at, updated_at
                    FROM launch_aliases
                    \(whereSQL)
                    ORDER BY alias COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(arguments)
            )
            return try rows.map(Self.decodeLaunchAlias)
        } ?? []
    }

    public func launchAlias(named alias: String) throws(RackError) -> LaunchAlias? {
        try databaseManager.readState { db in
            guard
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, alias, target_path, bundle_id, cask_token, origin,
                               enabled, sync_terminal_func, created_at, updated_at
                        FROM launch_aliases
                        WHERE alias = ?
                        """,
                    arguments: [alias]
                )
            else {
                return nil
            }
            return try Self.decodeLaunchAlias(from: row)
        } ?? nil
    }

    public func launchAliases(forCaskToken caskToken: String) throws(RackError) -> [LaunchAlias] {
        try databaseManager.readState { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, alias, target_path, bundle_id, cask_token, origin,
                           enabled, sync_terminal_func, created_at, updated_at
                    FROM launch_aliases
                    WHERE cask_token = ?
                    ORDER BY alias COLLATE NOCASE ASC
                    """,
                arguments: [caskToken]
            )
            return try rows.map(Self.decodeLaunchAlias)
        } ?? []
    }

    public func upsertLaunchAlias(_ record: LaunchAlias) throws(RackError) {
        try databaseManager.writeState { db in
            try Self.executeUpsertLaunchAlias(record, in: db)
        }
    }

    public func deleteLaunchAlias(id: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM launch_aliases WHERE id = ?", arguments: [id])
        }
    }

    public func deleteAutoCaskAliases(forCaskToken caskToken: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(
                sql: "DELETE FROM launch_aliases WHERE cask_token = ? AND origin = ?",
                arguments: [caskToken, LaunchAliasOrigin.autoCask.rawValue]
            )
        }
    }

    /// Replaces all `autoCask` launch aliases atomically while preserving every `manual` entry.
    public func replaceAutoCaskAliases(_ aliases: [LaunchAlias]) throws(RackError) {
        for alias in aliases where alias.origin != .autoCask {
            let actual = alias.origin.rawValue
            throw .databaseError(
                detail: "replaceAutoCaskAliases requires origin 'autoCask' (got '\(actual)')."
            )
        }

        try databaseManager.writeState { db in
            let protectedIDs = Set(
                try String.fetchAll(
                    db,
                    sql: "SELECT id FROM launch_aliases WHERE origin != ?",
                    arguments: [LaunchAliasOrigin.autoCask.rawValue]
                )
            )
            for record in aliases where protectedIDs.contains(record.id) {
                throw RackError.databaseError(
                    detail: "Cannot overwrite non-autoCask launch alias with colliding id '\(record.id)'."
                )
            }

            try db.execute(
                sql: "DELETE FROM launch_aliases WHERE origin = ?",
                arguments: [LaunchAliasOrigin.autoCask.rawValue]
            )
            for record in aliases {
                try Self.executeUpsertLaunchAlias(record, in: db)
            }
        }
    }

    // MARK: - Shell Entries

    public func listShellEntries(
        kind: ShellEntryKind? = nil,
        enabledOnly: Bool = false
    ) throws(RackError) -> [ShellEntry] {
        try databaseManager.readState { db in
            var clauses: [String] = []
            var arguments: [any DatabaseValueConvertible] = []
            if let kind {
                clauses.append("kind = ?")
                arguments.append(kind.rawValue)
            }
            if enabledOnly {
                clauses.append("enabled = 1")
            }
            let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, kind, name, value, preset_id, enabled, sort_order
                    FROM shell_entries
                    \(whereSQL)
                    ORDER BY sort_order ASC, name COLLATE NOCASE ASC
                    """,
                arguments: StatementArguments(arguments)
            )
            return try rows.map(Self.decodeShellEntry)
        } ?? []
    }

    public func upsertShellEntry(_ entry: ShellEntry) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(
                sql: """
                    INSERT INTO shell_entries (id, kind, name, value, preset_id, enabled, sort_order)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        kind = excluded.kind,
                        name = excluded.name,
                        value = excluded.value,
                        preset_id = excluded.preset_id,
                        enabled = excluded.enabled,
                        sort_order = excluded.sort_order
                    """,
                arguments: [
                    entry.id,
                    entry.kind.rawValue,
                    entry.name,
                    entry.value,
                    entry.presetID,
                    entry.enabled ? 1 : 0,
                    entry.sortOrder,
                ]
            )
        }
    }

    public func deleteShellEntry(id: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM shell_entries WHERE id = ?", arguments: [id])
        }
    }

    public func updateShellEntryOrder(_ orderedIDs: [String]) throws(RackError) {
        try databaseManager.writeState { db in
            let statement = try db.makeStatement(sql: "UPDATE shell_entries SET sort_order = ? WHERE id = ?")
            for (index, id) in orderedIDs.enumerated() {
                try statement.execute(arguments: [index, id])
            }
        }
    }

    // MARK: - Recent Projects

    public func recordRecentProject(
        path: String,
        openedAt: Date = Date(),
        maxCount: Int = 20
    ) throws(RackError) {
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .databaseError(detail: "Recent project path must not be empty.")
        }

        try databaseManager.writeState { db in
            try db.execute(
                sql: """
                    INSERT INTO recent_projects (path, last_opened_at)
                    VALUES (?, ?)
                    ON CONFLICT(path) DO UPDATE SET
                        last_opened_at = excluded.last_opened_at
                    """,
                arguments: [path, openedAt.timeIntervalSince1970]
            )
            if maxCount > 0 {
                try db.execute(
                    sql: """
                        DELETE FROM recent_projects
                        WHERE path NOT IN (
                            SELECT path FROM recent_projects
                            ORDER BY last_opened_at DESC, path ASC
                            LIMIT ?
                        )
                        """,
                    arguments: [maxCount]
                )
            }
        }
    }

    public func listRecentProjects(limit: Int = 20) throws(RackError) -> [RecentProjectRecord] {
        guard limit > 0 else {
            return []
        }
        return try databaseManager.readState { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT path, last_opened_at
                    FROM recent_projects
                    ORDER BY last_opened_at DESC, path ASC
                    LIMIT ?
                    """,
                arguments: [limit]
            )
            return rows.map { row in
                RecentProjectRecord(
                    path: row["path"],
                    lastOpenedAt: Date(timeIntervalSince1970: row["last_opened_at"])
                )
            }
        } ?? []
    }

    public func removeRecentProject(path: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM recent_projects WHERE path = ?", arguments: [path])
        }
    }

    // MARK: - Row Decoders & Statement Helpers

    private static func executeUpsertLaunchAlias(_ record: LaunchAlias, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO launch_aliases (
                    id, alias, target_path, bundle_id, cask_token, origin,
                    enabled, sync_terminal_func, created_at, updated_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    alias = excluded.alias,
                    target_path = excluded.target_path,
                    bundle_id = excluded.bundle_id,
                    cask_token = excluded.cask_token,
                    origin = excluded.origin,
                    enabled = excluded.enabled,
                    sync_terminal_func = excluded.sync_terminal_func,
                    created_at = excluded.created_at,
                    updated_at = excluded.updated_at
                """,
            arguments: [
                record.id,
                record.alias,
                record.targetPath,
                record.bundleID,
                record.caskToken,
                record.origin.rawValue,
                record.enabled ? 1 : 0,
                record.syncTerminalFunc ? 1 : 0,
                record.createdAt.timeIntervalSince1970,
                record.updatedAt.timeIntervalSince1970,
            ]
        )
    }

    private static func decodeLaunchAlias(from row: Row) throws -> LaunchAlias {
        let originRaw: String = row["origin"]
        guard let origin = LaunchAliasOrigin(rawValue: originRaw) else {
            throw RackError.databaseError(detail: "Unknown launch_aliases origin '\(originRaw)'.")
        }
        return LaunchAlias(
            id: row["id"],
            alias: row["alias"],
            targetPath: row["target_path"],
            bundleID: row["bundle_id"],
            caskToken: row["cask_token"],
            origin: origin,
            enabled: (row["enabled"] as Int) != 0,
            syncTerminalFunc: (row["sync_terminal_func"] as Int) != 0,
            createdAt: Date(timeIntervalSince1970: row["created_at"]),
            updatedAt: Date(timeIntervalSince1970: row["updated_at"])
        )
    }

    private static func decodeShellEntry(from row: Row) throws -> ShellEntry {
        let kindRaw: String = row["kind"]
        guard let kind = ShellEntryKind(rawValue: kindRaw) else {
            throw RackError.databaseError(detail: "Unknown shell_entries kind '\(kindRaw)'.")
        }
        return ShellEntry(
            id: row["id"],
            kind: kind,
            name: row["name"],
            value: row["value"],
            presetID: row["preset_id"],
            enabled: (row["enabled"] as Int) != 0,
            sortOrder: row["sort_order"]
        )
    }
}

/// Manages single-use, pure-intent `ActionPlan` files under `Application Support/CmdRack/plans/`.
///
/// Enforces strict UUID validation (blocking traversal), `lstat` symlink & UID owner checks,
/// `0o700` directory + `0o600` atomic file creation, 50-file LRU quota eviction, TTL expiry,
/// and immediate delete-on-consume anti-replay semantics.
public struct PlanStore: Sendable {
    public static let maxStoredPlans = 50

    public let paths: AppPaths
    public let maxStoredPlans: Int
    private let currentUserIDProvider: @Sendable () -> UInt32

    public init(paths: AppPaths, maxStoredPlans: Int = PlanStore.maxStoredPlans) {
        self.init(
            paths: paths,
            maxStoredPlans: maxStoredPlans,
            currentUserIDProvider: UnsafeDarwinBridge.currentUserID
        )
    }

    internal init(
        paths: AppPaths,
        maxStoredPlans: Int = PlanStore.maxStoredPlans,
        currentUserIDProvider: @escaping @Sendable () -> UInt32
    ) {
        self.paths = paths
        self.maxStoredPlans = max(1, maxStoredPlans)
        self.currentUserIDProvider = currentUserIDProvider
    }

    /// Validates, encodes, atomically writes `plan` with `0o600` permissions under a cross-process lock,
    /// and cleans up expired/excess plan files without evicting valid plans on rejected writes or in-place
    /// replacements at capacity.
    @discardableResult
    public func save(_ plan: ActionPlan, now: Date = Date()) throws(RackError) -> URL {
        try validatePlanStructure(plan, rawID: plan.planID.uuidString.lowercased())

        let payload: Data
        do {
            payload = try Self.makePlanJSONEncoder().encode(plan)
        } catch {
            throw .jsonDecodeFailed(source: "ActionPlan", detail: error.localizedDescription)
        }

        let plansDirURL = paths.plansDirURL
        try ensureSecurePlansDirectory(at: plansDirURL)

        let lockURL = plansDirURL.appendingPathComponent(".plans.lock", isDirectory: false)
        let fileURL = planFileURL(for: plan.planID)

        try DatabaseManager.withExclusiveFileLock(at: lockURL) { () throws(RackError) in
            let targetStatus = UnsafeDarwinBridge.inspectPath(fileURL.path)
            if targetStatus.exists && targetStatus.isSymlink {
                let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: fileURL.path)) ?? ""
                throw .configSymlinkDetected(path: fileURL.path, target: destination)
            }

            try UnsafeDarwinBridge.createSecureFileAtomically(
                atPath: fileURL.path,
                permissions: 0o600,
                contents: payload
            )

            pruneExpiredAndExcessPlans(
                in: plansDirURL,
                now: now,
                excluding: fileURL,
                keepOtherAtMost: maxStoredPlans - 1
            )
        }

        return fileURL
    }

    /// Validates `rawPlanID`, verifies non-symlink and owner UID, reads and immediately deletes the file
    /// to prevent replay, decodes the `ActionPlan`, and verifies TTL freshness.
    public func consume(planID rawPlanID: String, now: Date = Date()) throws(RackError) -> ActionPlan {
        let uuid = try parseStrictPlanUUID(rawPlanID)
        let canonicalID = uuid.uuidString.lowercased()

        let plansDirStatus = UnsafeDarwinBridge.inspectPath(paths.plansDirURL.path)
        if plansDirStatus.exists && plansDirStatus.isSymlink {
            let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: paths.plansDirURL.path)) ?? ""
            throw .configSymlinkDetected(path: paths.plansDirURL.path, target: destination)
        }

        let fileURL = planFileURL(for: uuid)
        let status = UnsafeDarwinBridge.inspectPath(fileURL.path)
        guard status.exists else {
            throw .planNotFoundOrExpired(planID: canonicalID)
        }
        if status.isSymlink {
            let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: fileURL.path)) ?? ""
            throw .configSymlinkDetected(path: fileURL.path, target: destination)
        }
        guard status.ownerUID == currentUserIDProvider() else {
            throw .planNotFoundOrExpired(planID: canonicalID)
        }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }

        // Delete immediately before decoding/validating so replay is impossible.
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            throw .planNotFoundOrExpired(planID: canonicalID)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }

        let plan: ActionPlan
        do {
            plan = try Self.makePlanJSONDecoder().decode(ActionPlan.self, from: data)
        } catch {
            throw .jsonDecodeFailed(source: "ActionPlan", detail: error.localizedDescription)
        }

        guard plan.planID == uuid else {
            throw .invalidPlanID(raw: rawPlanID)
        }
        try validatePlanStructure(plan, rawID: rawPlanID)

        guard !plan.isExpired(at: now) else {
            throw .planNotFoundOrExpired(planID: canonicalID)
        }

        return plan
    }

    // MARK: - Private Helpers

    private func planFileURL(for planID: UUID) -> URL {
        paths.plansDirURL.appendingPathComponent("\(planID.uuidString.lowercased()).json", isDirectory: false)
    }

    private func parseStrictPlanUUID(_ rawPlanID: String) throws(RackError) -> UUID {
        let trimmed = rawPlanID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            trimmed == rawPlanID,
            rawPlanID.count == 36,
            !rawPlanID.contains("/"),
            !rawPlanID.contains("\\"),
            !rawPlanID.contains(".."),
            let uuid = UUID(uuidString: rawPlanID)
        else {
            throw .invalidPlanID(raw: rawPlanID)
        }
        return uuid
    }

    private func validatePlanStructure(_ plan: ActionPlan, rawID: String) throws(RackError) {
        guard plan.schemaVersion == ActionPlan.currentSchemaVersion else {
            throw .invalidPlanID(raw: rawID)
        }
        guard !plan.operations.isEmpty else {
            throw .invalidPlanID(raw: rawID)
        }
        for operation in plan.operations where !operation.hasValidTarget {
            throw .invalidPlanID(raw: operation.target)
        }
    }

    private func ensureSecurePlansDirectory(at url: URL) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: destination)
        }
        if status.exists && status.ownerUID != currentUserIDProvider() {
            throw .ioError(path: url.path, detail: "Plans directory is not owned by the current user.")
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: url.path)
    }

    private static func makePlanJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, dateEncoder in
            var container = dateEncoder.singleValueContainer()
            let formatted = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
            try container.encode(formatted)
        }
        return encoder
    }

    private static func makePlanJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dateDecoder in
            let container = try dateDecoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 timestamp: '\(raw)'."
            )
        }
        return decoder
    }

    private func pruneExpiredAndExcessPlans(
        in dirURL: URL,
        now: Date,
        excluding protectedURL: URL,
        keepOtherAtMost: Int
    ) {
        let fileManager = FileManager.default
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return
        }

        let protectedPath = protectedURL.standardizedFileURL.path
        let decoder = Self.makePlanJSONDecoder()
        var validCandidates: [(url: URL, timestamp: Date, name: String)] = []

        for entryURL in entries where entryURL.pathExtension.lowercased() == "json" {
            if entryURL.standardizedFileURL.path == protectedPath {
                continue
            }
            let status = UnsafeDarwinBridge.inspectPath(entryURL.path)
            if !status.exists || status.isSymlink {
                continue
            }
            guard
                let data = try? Data(contentsOf: entryURL),
                let existing = try? decoder.decode(ActionPlan.self, from: data)
            else {
                try? fileManager.removeItem(at: entryURL)
                continue
            }

            if existing.isExpired(at: now) {
                try? fileManager.removeItem(at: entryURL)
                continue
            }

            validCandidates.append((url: entryURL, timestamp: existing.createdAt, name: entryURL.lastPathComponent))
        }

        let maxOthers = max(0, keepOtherAtMost)
        guard validCandidates.count > maxOthers else {
            return
        }

        validCandidates.sort { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp < rhs.timestamp
            }
            return lhs.name < rhs.name
        }

        let excessCount = validCandidates.count - maxOthers
        for candidate in validCandidates.prefix(excessCount) {
            try? fileManager.removeItem(at: candidate.url)
        }
    }
}
