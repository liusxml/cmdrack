public import Foundation
import GRDB

/// Locked preference keys stored in `state.db` (`app_preferences`).
public enum AppPreferenceKey: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case uiViewMode = "ui.viewMode"
    case proxyMode = "proxy.mode"
    case onboardingCompleted = "onboarding.completed"
    case quickLaunchEnabled = "quickLaunch.enabled"
    case quickLaunchDefaultHotkeyHint = "quickLaunch.defaultHotkeyHint"
    case brewCatalogCooldownSeconds = "brew.catalogCooldownSeconds"
}

public struct AppPreferencesRepo: Sendable {
    public static let defaultQuickLaunchHotkeyHint = "⌥Space"
    public static let defaultBrewCatalogCooldownSeconds = 21_600

    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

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

        guard let rawJSON else { return nil }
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
            encodedString = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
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
            try db.execute(sql: "DELETE FROM app_preferences WHERE key = ?", arguments: [key.rawValue])
        }
    }
}
