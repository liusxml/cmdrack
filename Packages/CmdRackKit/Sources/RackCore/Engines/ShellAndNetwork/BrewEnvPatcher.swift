public import Foundation

public enum BrewEnvPatcher: Sendable {
    public static let proxyKeys: [String] = [
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "no_proxy",
    ]

    internal static let systemOverrideProxyKeys: Set<String> = [
        "http_proxy",
        "https_proxy",
        "all_proxy",
        "no_proxy",
        "ftp_proxy",
    ]

    /// RFC 3986 unreserved characters (`A-Za-z0-9-._~`) safe inside URL authority userinfo.
    internal static let userInfoAllowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    internal static let fileLocks = PathSyncLockTable()

    /// Serializes reads, surgical patches, backups, and rollback restores targeting the same canonical `brew.env` path
    /// across concurrent `BrewService` and `ProxySyncService` writers.
    internal static func withLockedFile<T>(
        at fileURL: URL,
        body: () throws(RackError) -> T
    ) throws(RackError) -> T {
        try fileLocks.withLock(for: fileURL, body: body)
    }

    // MARK: - Parsing

    /// Parses valid `KEY=VALUE` assignments from `brew.env` content, ignoring comments and blank lines.
    /// When a key appears multiple times, the last assignment wins (matching shell `export` semantics).
    public static func parse(content: String) -> [String: String] {
        var entries: [String: String] = [:]
        for line in splitLines(content) {
            if let (key, value) = parseAssignmentLine(line) {
                entries[key] = value
            }
        }
        return entries
    }

    /// Reads and parses key-value entries from `fileURL`, returning `[:]` when the file does not exist.
    public static func readEntries(from fileURL: URL) throws(RackError) -> [String: String] {
        try withLockedFile(at: fileURL) { () throws(RackError) in
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                return [:]
            }
            let content = try readUTF8File(at: fileURL)
            return parse(content: content)
        }
    }

    /// Reads native Homebrew proxy settings from `fileURL` as a `ProxyConfig` snapshot.
    public static func readProxyConfig(from fileURL: URL) throws(RackError) -> ProxyConfig {
        let entries = try readEntries(from: fileURL)
        return proxyConfig(from: entries)
    }

    internal static func proxyConfig(from entries: [String: String]) -> ProxyConfig {
        let http = nonEmptyValue(entries["http_proxy"])
        let https = nonEmptyValue(entries["https_proxy"])
        let all = nonEmptyValue(entries["all_proxy"])
        let noProxy = nonEmptyValue(entries["no_proxy"])
        let hasAny = http != nil || https != nil || all != nil || noProxy != nil
        return ProxyConfig(
            mode: hasAny ? .manual : .disabled,
            httpProxy: http,
            httpsProxy: https,
            allProxy: all,
            noProxy: noProxy
        )
    }

    // MARK: - Patching

    /// Applies line-level surgical updates to `content`, preserving comments, blank lines, and unrelated variables.
    /// Setting a key's value to `nil` or an empty/whitespace-only string deletes the line cleanly.
    /// Guarantees unquoted values and a mandatory trailing `\n` when the result is non-empty.
    public static func patch(
        content: String,
        updates: [String: String?],
        keyOrder: [String] = BrewEnvPatcher.proxyKeys
    ) -> String {
        enum PatchAction {
            case set(String)
            case delete
        }

        var actions: [String: PatchAction] = [:]
        actions.reserveCapacity(updates.count)
        for (key, rawValue) in updates {
            if let rawValue {
                let sanitized = sanitizeSingleLineValue(rawValue)
                actions[key] = sanitized.isEmpty ? .delete : .set(sanitized)
            } else {
                actions[key] = .delete
            }
        }

        let existingLines = splitLines(content)
        var outputLines: [String] = []
        outputLines.reserveCapacity(existingLines.count + actions.count)
        var emittedKeys: Set<String> = []

        for line in existingLines {
            guard let (key, _) = parseAssignmentLine(line),
                let action = actions[key]
            else {
                outputLines.append(line)
                continue
            }

            switch action {
            case let .set(newValue):
                if emittedKeys.insert(key).inserted {
                    outputLines.append("\(key)=\(newValue)")
                }
            case .delete:
                // Omit the line completely (never emit `KEY=""`).
                break
            }
        }

        var nonNilUpdates: [String: String] = [:]
        for (key, action) in actions {
            if case let .set(value) = action {
                nonNilUpdates[key] = value
            }
        }
        let orderedRemainingKeys = orderedAppendKeys(
            from: nonNilUpdates,
            excluding: emittedKeys,
            preferredOrder: keyOrder
        )
        for key in orderedRemainingKeys {
            if let value = nonNilUpdates[key] {
                outputLines.append("\(key)=\(value)")
            }
        }

        guard !outputLines.isEmpty else {
            return ""
        }
        return outputLines.joined(separator: "\n") + "\n"
    }

    /// Patches `fileURL` in-place via timestamped backup (under `backupRootURL`) and atomic `0o600` write.
    /// Rejects symbolic links at `fileURL` with `RackError.configSymlinkDetected` and skips redundant
    /// backups/rewrites when both content and `0o600` POSIX permissions already match.
    @discardableResult
    public static func apply(
        updates: [String: String?],
        keyOrder: [String] = BrewEnvPatcher.proxyKeys,
        to fileURL: URL,
        backupRootURL: URL? = nil,
        createIfMissing: Bool = true,
        now: Date = Date()
    ) throws(RackError) -> BrewEnvPatchResult {
        try withLockedFile(at: fileURL) { () throws(RackError) in
            try applyUnlocked(
                updates: updates,
                keyOrder: keyOrder,
                to: fileURL,
                backupRootURL: backupRootURL,
                createIfMissing: createIfMissing,
                now: now
            )
        }
    }

    internal static func applyUnlocked(
        updates: [String: String?],
        keyOrder: [String],
        to fileURL: URL,
        backupRootURL: URL?,
        createIfMissing: Bool,
        now: Date
    ) throws(RackError) -> BrewEnvPatchResult {
        let status = try UnsafeDarwinBridge.inspectPathStrict(fileURL.path)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: fileURL.path)) ?? ""
            throw .configSymlinkDetected(path: fileURL.path, target: target)
        }

        let existingContent: String? =
            if status.exists {
                try readUTF8File(at: fileURL)
            } else {
                nil
            }

        let updatedContent = patch(content: existingContent ?? "", updates: updates, keyOrder: keyOrder)

        if !status.exists && (!createIfMissing || updatedContent.isEmpty) {
            return BrewEnvPatchResult(
                fileURL: fileURL,
                backupURL: nil,
                previousContent: nil,
                updatedContent: updatedContent,
                didModifyFile: false
            )
        }

        let contentChanged = existingContent != updatedContent
        let permissionsNeedTightening = status.exists && status.permissions != 0o600
        if status.exists && !contentChanged && !permissionsNeedTightening {
            return BrewEnvPatchResult(
                fileURL: fileURL,
                backupURL: nil,
                previousContent: existingContent,
                updatedContent: updatedContent,
                didModifyFile: false
            )
        }

        var backupURL: URL?
        if let existingContent, let backupRootURL {
            backupURL = try createBackup(
                of: fileURL,
                originalBytes: Data(existingContent.utf8),
                under: backupRootURL,
                now: now
            )
        }

        let parentDir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: parentDir.path, detail: error.localizedDescription)
        }

        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: fileURL.path,
            permissions: 0o600,
            contents: Data(updatedContent.utf8),
            fsyncBeforeRename: true
        )

        return BrewEnvPatchResult(
            fileURL: fileURL,
            backupURL: backupURL,
            previousContent: existingContent,
            updatedContent: updatedContent,
            didModifyFile: true
        )
    }

    internal static func readUTF8File(at url: URL) throws(RackError) -> String {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw .ioError(path: url.path, detail: "File does not contain valid UTF-8 text.")
        }
        return decoded
    }

    internal static func createBackup(
        of fileURL: URL,
        originalBytes: Data,
        under backupRootURL: URL,
        now: Date
    ) throws(RackError) -> URL {
        let rootStatus = try UnsafeDarwinBridge.inspectPathStrict(backupRootURL.path)
        if rootStatus.exists && rootStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: backupRootURL.path)) ?? ""
            throw .configSymlinkDetected(path: backupRootURL.path, target: target)
        }

        let timestamp = formatBackupTimestamp(now)
        var snapshotDir = backupRootURL.appendingPathComponent(timestamp, isDirectory: true)
        if FileManager.default.fileExists(atPath: snapshotDir.path) {
            snapshotDir = backupRootURL.appendingPathComponent(
                "\(timestamp)-\(UUID().uuidString.prefix(8).lowercased())",
                isDirectory: true
            )
        }

        do {
            try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: snapshotDir.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: backupRootURL.path)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: snapshotDir.path)

        let backupFileURL = snapshotDir.appendingPathComponent(fileURL.lastPathComponent, isDirectory: false)
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: backupFileURL.path,
            permissions: 0o600,
            contents: originalBytes,
            fsyncBeforeRename: true
        )
        return backupFileURL
    }

    internal static func formatBackupTimestamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second, .nanosecond],
            from: date
        )
        let year = zeroPadded(components.year ?? 1970, width: 4)
        let month = zeroPadded(components.month ?? 1, width: 2)
        let day = zeroPadded(components.day ?? 1, width: 2)
        let hour = zeroPadded(components.hour ?? 0, width: 2)
        let minute = zeroPadded(components.minute ?? 0, width: 2)
        let second = zeroPadded(components.second ?? 0, width: 2)
        let millis = zeroPadded((components.nanosecond ?? 0) / 1_000_000, width: 3)
        return "\(year)\(month)\(day)-\(hour)\(minute)\(second)-\(millis)Z"
    }

    internal static func zeroPadded(_ value: Int, width: Int) -> String {
        let raw = String(max(0, value))
        if raw.count >= width {
            return raw
        }
        return String(repeating: "0", count: width - raw.count) + raw
    }
}
