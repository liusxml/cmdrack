public import Foundation

public enum ConfigSnapshotStore: Sendable {
    public static let maxSnapshots = 20

    public static func saveSnapshot(
        of sourceURL: URL,
        filename: String,
        inBackupsDir backupsDirURL: URL,
        now: Date = Date(),
        maxSnapshots: Int = ConfigSnapshotStore.maxSnapshots
    ) throws(RackError) -> URL {
        let data: Data
        do {
            data = try Data(contentsOf: sourceURL)
        } catch {
            throw .ioError(path: sourceURL.path, detail: error.localizedDescription)
        }
        return try saveSnapshot(
            contents: data,
            filename: filename,
            inBackupsDir: backupsDirURL,
            now: now,
            maxSnapshots: maxSnapshots
        )
    }

    public static func saveSnapshot(
        contents data: Data,
        filename: String,
        inBackupsDir backupsDirURL: URL,
        now: Date = Date(),
        maxSnapshots: Int = ConfigSnapshotStore.maxSnapshots
    ) throws(RackError) -> URL {
        let stamp = makeBackupTimestamp(from: now)
        let backupFolder = backupsDirURL.appendingPathComponent(stamp, isDirectory: true)
        try ensureNonSymlinkDirectory(at: backupsDirURL, permissions: 0o700)
        try ensureNonSymlinkDirectory(at: backupFolder, permissions: 0o700)

        let savedURL = try UnsafeDarwinBridge.createUniqueSecureFileAtomically(
            inDirectory: backupFolder,
            preferredFilename: filename,
            permissions: 0o600,
            contents: data
        )
        pruneOldSnapshots(inBackupsDir: backupsDirURL, keeping: maxSnapshots)
        return savedURL
    }

    /// Retains at most `maxCount` timestamped snapshot directories (`YYYYMMDDTHHMMSSZ`),
    /// pruning oldest directories while never following or deleting unrelated symlinks/files.
    public static func pruneOldSnapshots(inBackupsDir backupsDirURL: URL, keeping maxCount: Int) {
        let keep = max(1, maxCount)
        let rootStatus = UnsafeDarwinBridge.inspectPath(backupsDirURL.path)
        guard rootStatus.exists, !rootStatus.isSymlink else { return }
        guard
            let names = try? FileManager.default.contentsOfDirectory(atPath: backupsDirURL.path)
        else { return }

        let snapshotDirs = names.filter { name in
            guard name.wholeMatch(of: #/^[0-9]{8}T[0-9]{6}Z$/#) != nil else { return false }
            let url = backupsDirURL.appendingPathComponent(name, isDirectory: true)
            let status = UnsafeDarwinBridge.inspectPath(url.path)
            guard status.exists, !status.isSymlink else { return false }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory == true
        }.sorted()

        guard snapshotDirs.count > keep else { return }
        for staleName in snapshotDirs.prefix(snapshotDirs.count - keep) {
            let staleURL = backupsDirURL.appendingPathComponent(staleName, isDirectory: true)
            try? FileManager.default.removeItem(at: staleURL)
        }
    }

    public static func makeBackupTimestamp(from date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = zeroPadded(c.year ?? 1970, width: 4)
        let month = zeroPadded(c.month ?? 1, width: 2)
        let day = zeroPadded(c.day ?? 1, width: 2)
        let hour = zeroPadded(c.hour ?? 0, width: 2)
        let minute = zeroPadded(c.minute ?? 0, width: 2)
        let second = zeroPadded(c.second ?? 0, width: 2)
        return "\(year)\(month)\(day)T\(hour)\(minute)\(second)Z"
    }

    private static func zeroPadded(_ value: Int, width: Int) -> String {
        let raw = String(max(0, value))
        if raw.count >= width {
            return raw
        }
        return String(repeating: "0", count: width - raw.count) + raw
    }

    public static func ensureNonSymlinkDirectory(at url: URL, permissions: UInt16? = nil) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: url.path, target: target)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        if let permissions {
            try UnsafeDarwinBridge.setPermissionsOrThrow(permissions, atPath: url.path)
        }
    }
}

extension ShellConfigStore {
    internal func createBackup(of sourceURL: URL, filename: String, now: Date) throws(RackError) -> URL {
        try ConfigSnapshotStore.saveSnapshot(
            of: sourceURL,
            filename: filename,
            inBackupsDir: paths.backupsDirURL,
            now: now
        )
    }

    internal func createBackup(contents data: Data, filename: String, now: Date) throws(RackError) -> URL {
        try ConfigSnapshotStore.saveSnapshot(
            contents: data,
            filename: filename,
            inBackupsDir: paths.backupsDirURL,
            now: now
        )
    }

    internal static func makeBackupTimestamp(from date: Date) -> String {
        ConfigSnapshotStore.makeBackupTimestamp(from: date)
    }

    internal static func ensureNonSymlinkDirectory(at url: URL, permissions: UInt16? = nil) throws(RackError) {
        try ConfigSnapshotStore.ensureNonSymlinkDirectory(at: url, permissions: permissions)
    }
}

// MARK: - Internal Unified Diff Builder (Shared across RackCore Services)

internal enum UnifiedDiffBuilder: Sendable {
    private struct DiffLine: Equatable {
        let text: String
        let hasNewline: Bool
    }

    private enum DiffEdit {
        case context(DiffLine)
        case removed(DiffLine)
        case added(DiffLine)
    }

    static func makeUnifiedDiff(oldText: String, newText: String, fileName: String) -> String {
        guard oldText != newText else { return "" }

        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)
        let edits = computeLineEdits(oldLines: oldLines, newLines: newLines)

        var output: [String] = [
            "--- a/\(fileName)",
            "+++ b/\(fileName)",
            "@@ -1,\(oldLines.count) +1,\(newLines.count) @@",
        ]

        for edit in edits {
            switch edit {
            case let .context(line):
                output.append(" \(line.text)")
                if !line.hasNewline {
                    output.append(#"\ No newline at end of file"#)
                }
            case let .removed(line):
                output.append("-\(line.text)")
                if !line.hasNewline {
                    output.append(#"\ No newline at end of file"#)
                }
            case let .added(line):
                output.append("+\(line.text)")
                if !line.hasNewline {
                    output.append(#"\ No newline at end of file"#)
                }
            }
        }
        return output.joined(separator: "\n") + "\n"
    }

    private static func splitLines(_ text: String) -> [DiffLine] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let endsWithNewline = normalized.hasSuffix("\n")
        var rawLines = normalized.components(separatedBy: "\n")
        if endsWithNewline {
            rawLines.removeLast()
        }
        return rawLines.enumerated().map { idx, line in
            let isLast = idx == rawLines.count - 1
            return DiffLine(text: line, hasNewline: !isLast || endsWithNewline)
        }
    }

    private static func computeLineEdits(oldLines: [DiffLine], newLines: [DiffLine]) -> [DiffEdit] {
        let oldCount = oldLines.count
        let newCount = newLines.count

        // Fast path for huge files to prevent quadratic memory blowup.
        if oldCount * newCount > 250_000 {
            return oldLines.map(DiffEdit.removed) + newLines.map(DiffEdit.added)
        }

        var lcs = Array(repeating: Array(repeating: 0, count: newCount + 1), count: oldCount + 1)
        if oldCount > 0 && newCount > 0 {
            for i in stride(from: oldCount - 1, through: 0, by: -1) {
                for j in stride(from: newCount - 1, through: 0, by: -1) {
                    if oldLines[i] == newLines[j] {
                        lcs[i][j] = lcs[i + 1][j + 1] + 1
                    } else {
                        lcs[i][j] = max(lcs[i + 1][j], lcs[i][j + 1])
                    }
                }
            }
        }

        var edits: [DiffEdit] = []
        var i = 0
        var j = 0
        while i < oldCount && j < newCount {
            if oldLines[i] == newLines[j] {
                edits.append(.context(oldLines[i]))
                i += 1
                j += 1
            } else if lcs[i + 1][j] >= lcs[i][j + 1] {
                edits.append(.removed(oldLines[i]))
                i += 1
            } else {
                edits.append(.added(newLines[j]))
                j += 1
            }
        }
        while i < oldCount {
            edits.append(.removed(oldLines[i]))
            i += 1
        }
        while j < newCount {
            edits.append(.added(newLines[j]))
            j += 1
        }
        return edits
    }
}
