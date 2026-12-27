public import Foundation
import GRDB

public struct RecentProjectRepo: Sendable {
    private let databaseManager: DatabaseManager

    public init(databaseManager: DatabaseManager) {
        self.databaseManager = databaseManager
    }

    public func record(path: String, openedAt: Date = Date(), maxCount: Int = 20) throws(RackError) {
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

    public func list(limit: Int = 20) throws(RackError) -> [RecentProjectRecord] {
        guard limit > 0 else { return [] }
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

    public func remove(path: String) throws(RackError) {
        try databaseManager.writeState { db in
            try db.execute(sql: "DELETE FROM recent_projects WHERE path = ?", arguments: [path])
        }
    }
}
