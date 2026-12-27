public import Foundation
import System

public struct ConfigSnapshotFile: Sendable, Equatable, Identifiable {
    public var id: String { fileURL.path }
    public let timestamp: String
    public let fileName: String
    public let fileURL: URL
    public let sizeBytes: UInt64

    public init(timestamp: String, fileName: String, fileURL: URL, sizeBytes: UInt64) {
        (self.timestamp, self.fileName, self.fileURL, self.sizeBytes) = (timestamp, fileName, fileURL, sizeBytes)
    }
}

public enum ConfigSnapshotStore: Sendable {
    public static let maxSnapshots = 20

    /// Lists up to `maxSnapshots` timestamped backup snapshots (newest first), skipping symlinks.
    public static func listSnapshots(
        inBackupsDir backupsDirURL: URL,
        maxSnapshots: Int = ConfigSnapshotStore.maxSnapshots
    ) -> [ConfigSnapshotFile] {
        let rootStatus = UnsafeDarwinBridge.inspectPath(backupsDirURL.path)
        guard rootStatus.exists, !rootStatus.isSymlink,
            let dirs = try? FileManager.default.contentsOfDirectory(atPath: backupsDirURL.path)
        else { return [] }

        let validDirs = dirs.filter { isValidSnapshotDirectoryName($0, in: backupsDirURL) }
            .sorted { snapshotSortKey($0) > snapshotSortKey($1) }
            .prefix(max(1, maxSnapshots))

        var results: [ConfigSnapshotFile] = []
        for stamp in validDirs {
            let dirURL = backupsDirURL.appendingPathComponent(stamp, isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dirURL.path) else { continue }
            for name in files.sorted() {
                let fileURL = dirURL.appendingPathComponent(name, isDirectory: false)
                guard let fp = UnsafeDarwinBridge.fileFingerprint(fileURL.path) else { continue }
                let st = UnsafeDarwinBridge.inspectPath(fileURL.path)
                guard st.exists, !st.isSymlink else { continue }
                results.append(
                    ConfigSnapshotFile(timestamp: stamp, fileName: name, fileURL: fileURL, sizeBytes: fp.size)
                )
            }
        }
        return results
    }

    public static func previewDiff(snapshotFileURL: URL, liveURL: URL) throws(RackError) -> TextChangePreview {
        try ensureNotSymlinkFile(snapshotFileURL)
        let snapshotData = try readFileNoFollow(at: snapshotFileURL)
        guard let proposed = String(data: snapshotData, encoding: .utf8) else {
            throw .ioError(path: snapshotFileURL.path, detail: "Snapshot is not valid UTF-8.")
        }
        let liveStatus = try UnsafeDarwinBridge.inspectPathStrict(liveURL.path)
        if liveStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: liveURL.path)) ?? ""
            throw .configSymlinkDetected(path: liveURL.path, target: target)
        }
        let current: String
        if liveStatus.exists {
            let data = try readFileNoFollow(at: liveURL)
            guard let text = String(data: data, encoding: .utf8) else {
                throw .ioError(path: liveURL.path, detail: "Live configuration file is not valid UTF-8.")
            }
            current = text
        } else {
            current = ""
        }
        let diff = UnifiedDiffBuilder.makeUnifiedDiff(
            oldText: current, newText: proposed, fileName: liveURL.lastPathComponent
        )
        return TextChangePreview(
            targetPath: liveURL.path, previousContent: current, proposedContent: proposed,
            unifiedDiff: diff, hasChanges: current != proposed
        )
    }

    /// Atomically restores a snapshot file with per-path serialization, strict `O_NOFOLLOW` symlink checks,
    /// `/bin/zsh -n` syntax validation (for Zsh files), post-validation fingerprint check, pre-rollback backup,
    /// and atomic rename (`0o600` enforced for `brew.env`/`.env`).
    public static func restoreSnapshot(
        _ snapshot: ConfigSnapshotFile,
        to liveURL: URL,
        paths: AppPaths,
        commandRunner: any CommandRunning,
        eventBus: RackEventBus? = nil,
        now: Date = Date()
    ) async throws(RackError) -> URL? {
        try await ShellConfigStore.pathSerializers.serializer(for: liveURL).withLock { () async throws(RackError) in
            try ensureNotSymlinkFile(snapshot.fileURL)
            try ensureNotSymlinkFile(liveURL)
            let preStatus = try UnsafeDarwinBridge.inspectPathStrict(liveURL.path)
            let preFingerprint = preStatus.exists ? UnsafeDarwinBridge.fileFingerprint(liveURL.path) : nil
            let preview = try previewDiff(snapshotFileURL: snapshot.fileURL, liveURL: liveURL)
            guard preview.hasChanges else { return nil }

            let parentDir = liveURL.deletingLastPathComponent()
            try ensureNonSymlinkDirectory(at: parentDir)
            if liveURL.lastPathComponent.hasSuffix(".zsh") || liveURL.lastPathComponent == ".zshrc"
                || liveURL.lastPathComponent == ".zshenv" || liveURL.lastPathComponent == ".zprofile"
            {
                let validator = ShellConfigStore(paths: paths, commandRunner: commandRunner, eventBus: eventBus)
                try await validator.validateZshSyntax(of: preview.proposedContent, inDirectory: parentDir)
            }

            let liveStatus = try UnsafeDarwinBridge.inspectPathStrict(liveURL.path)
            if liveStatus.isSymlink {
                let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: liveURL.path)) ?? ""
                throw .configSymlinkDetected(path: liveURL.path, target: target)
            }
            let postFingerprint = liveStatus.exists ? UnsafeDarwinBridge.fileFingerprint(liveURL.path) : nil
            guard liveStatus.exists == preStatus.exists, postFingerprint == preFingerprint else {
                throw .ioError(
                    path: liveURL.path,
                    detail: "Live configuration file changed concurrently during restore validation."
                )
            }
            let backupURL: URL? =
                if liveStatus.exists {
                    try saveSnapshot(
                        of: liveURL, filename: liveURL.lastPathComponent, inBackupsDir: paths.backupsDirURL, now: now)
                } else {
                    nil
                }
            let isSensitiveEnv = liveURL.lastPathComponent == "brew.env" || liveURL.lastPathComponent == ".env"
            let permissions: UInt16 = isSensitiveEnv ? 0o600 : (liveStatus.permissions ?? 0o644)
            try UnsafeDarwinBridge.createSecureFileAtomically(
                atPath: liveURL.path, permissions: permissions, contents: Data(preview.proposedContent.utf8)
            )
            await eventBus?.publish(.shellConfigChanged(timestamp: now))
            return backupURL
        }
    }

    private static func readFileNoFollow(at url: URL) throws(RackError) -> Data {
        let fd: FileDescriptor
        do {
            fd = try FileDescriptor.open(
                FilePath(url.path), .readOnly, options: [.noFollow, .closeOnExec], retryOnInterrupt: true
            )
        } catch let errno as Errno where errno == .tooManySymbolicLinkLevels {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: target)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        defer { try? fd.close() }
        do {
            return try FileHandle(fileDescriptor: fd.rawValue, closeOnDealloc: false).readToEnd() ?? Data()
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    private static func ensureNotSymlinkFile(_ url: URL) throws(RackError) {
        let status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: target)
        }
    }

    public static func saveSnapshot(
        of sourceURL: URL,
        filename: String,
        inBackupsDir backupsDirURL: URL,
        now: Date = Date(),
        maxSnapshots: Int = ConfigSnapshotStore.maxSnapshots
    ) throws(RackError) -> URL {
        try ensureNotSymlinkFile(sourceURL)
        let data = try readFileNoFollow(at: sourceURL)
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

        let snapshotDirs = names.filter { isValidSnapshotDirectoryName($0, in: backupsDirURL) }
            .sorted { snapshotSortKey($0) < snapshotSortKey($1) }

        guard snapshotDirs.count > keep else { return }
        for staleName in snapshotDirs.prefix(snapshotDirs.count - keep) {
            let staleURL = backupsDirURL.appendingPathComponent(staleName, isDirectory: true)
            try? FileManager.default.removeItem(at: staleURL)
        }
    }

    private static func isValidSnapshotDirectoryName(_ name: String, in backupsDirURL: URL) -> Bool {
        let isISOCompact = name.wholeMatch(of: #/^[0-9]{8}T[0-9]{6}Z$/#) != nil
        let isBrewEnvFormat = name.wholeMatch(of: #/^[0-9]{8}-[0-9]{6}-[0-9]{3}Z(?:-[0-9a-f]{8})?$/#) != nil
        guard isISOCompact || isBrewEnvFormat else { return false }
        let url = backupsDirURL.appendingPathComponent(name, isDirectory: true)
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        guard status.exists, !status.isSymlink else { return false }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private static func snapshotSortKey(_ name: String) -> String {
        if let match = name.wholeMatch(of: #/^([0-9]{8})T([0-9]{6})Z$/#) {
            return "\(match.1)\(match.2)000"
        }
        if let match = name.wholeMatch(of: #/^([0-9]{8})-([0-9]{6})-([0-9]{3})Z(?:-([0-9a-f]{8}))?$/#) {
            let suffix = match.4.map(String.init) ?? ""
            return "\(match.1)\(match.2)\(match.3)\(suffix)"
        }
        return name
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
        let attributes: [FileAttributeKey: Any]? = permissions.map { [.posixPermissions: NSNumber(value: $0)] }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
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
