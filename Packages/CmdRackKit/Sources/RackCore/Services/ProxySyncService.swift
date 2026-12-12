public import Foundation
import os

// MARK: - BrewEnvPatcher

/// Result of applying a line-level surgical patch to a Homebrew `brew.env` file.
public struct BrewEnvPatchResult: Sendable, Equatable {
    public let fileURL: URL
    public let backupURL: URL?
    public let previousContent: String?
    public let updatedContent: String
    public let didModifyFile: Bool

    public init(
        fileURL: URL,
        backupURL: URL? = nil,
        previousContent: String? = nil,
        updatedContent: String,
        didModifyFile: Bool
    ) {
        self.fileURL = fileURL
        self.backupURL = backupURL
        self.previousContent = previousContent
        self.updatedContent = updatedContent
        self.didModifyFile = didModifyFile
    }
}

/// Line-level surgical patcher and reader for Homebrew 7.x `brew.env` files.
///
/// Enforces Homebrew `bin/brew` invariants:
/// - Lowercase proxy keys (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`)
/// - Unquoted values (Homebrew's `export "${line?}"` does not strip quotes)
/// - Mandatory trailing `\n` (`while read -r line` drops unterminated final lines)
/// - Disabled keys are deleted (never written as `KEY=""` because Homebrew `:set` treats empty values as set)
/// - Credentials are URL-encoded cleanly, existing files are backed up under `backups/<timestamp>/`,
///   and writes land atomically with `0o600` permissions via `UnsafeDarwinBridge.createSecureFileAtomically`.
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
    private static let userInfoAllowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static let fileLocks = BrewEnvPathLockTable()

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

    private static func applyUnlocked(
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

    // MARK: - Proxy URL Normalization & Credential Encoding

    /// Builds a normalized proxy URL string with RFC 3986 percent-encoded credentials and bracketed IPv6 hosts.
    public static func buildProxyURL(
        scheme: String,
        host: String,
        port: Int? = nil,
        username: String? = nil,
        password: String? = nil
    ) throws(RackError) -> String {
        guard !containsForbiddenControlScalars(scheme) else {
            throw .networkError(detail: "Proxy URL scheme must not contain control characters.")
        }
        let normalizedScheme = scheme.trimmingCharacters(in: .whitespaces).lowercased()
        guard !normalizedScheme.isEmpty else {
            throw .networkError(detail: "Proxy URL scheme must not be empty.")
        }

        guard !containsForbiddenControlScalars(host) else {
            throw .networkError(detail: "Proxy host is invalid.")
        }
        let trimmedHost = host.trimmingCharacters(in: .whitespaces)
        guard !trimmedHost.isEmpty,
            !trimmedHost.contains(where: \.isWhitespace),
            !containsAuthorityDelimiter(trimmedHost)
        else {
            throw .networkError(detail: "Proxy host is invalid.")
        }

        if let port {
            guard (1...65535).contains(port) else {
                throw .networkError(detail: "Proxy port must be between 1 and 65535.")
            }
        }

        let formattedHost: String =
            if trimmedHost.contains(":"), !trimmedHost.hasPrefix("["), !trimmedHost.hasSuffix("]") {
                "[\(trimmedHost)]"
            } else {
                trimmedHost
            }

        guard
            let hostCheck = URLComponents(
                string: "\(normalizedScheme)://\(formattedHost)", encodingInvalidCharacters: false),
            let parsedHost = hostCheck.host,
            !parsedHost.isEmpty
        else {
            throw .networkError(detail: "Proxy host is invalid.")
        }

        let userInfoSegment: String
        let trimmedUser = username?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let user = trimmedUser, !user.isEmpty {
            let encodedUser = percentEncodeUserInfoComponent(user)
            if let password {
                let encodedPassword = percentEncodeUserInfoComponent(password)
                userInfoSegment = "\(encodedUser):\(encodedPassword)@"
            } else {
                userInfoSegment = "\(encodedUser)@"
            }
        } else {
            userInfoSegment = ""
        }

        let portSegment = port.map { ":\($0)" } ?? ""
        return "\(normalizedScheme)://\(userInfoSegment)\(formattedHost)\(portSegment)"
    }

    /// Normalizes a proxy URL string and percent-encodes embedded credentials cleanly (idempotently)
    /// without double-encoding already percent-encoded credentials or reinterpreting `@` in paths as userinfo.
    public static func normalizeAndEncodeProxyURL(_ rawURL: String) throws(RackError) -> String {
        guard !containsForbiddenControlScalars(rawURL) else {
            throw .networkError(detail: "Proxy URL must not contain control characters.")
        }
        let trimmed = rawURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw .networkError(detail: "Proxy URL must not be empty.")
        }
        guard let schemeRange = trimmed.range(of: "://") else {
            throw .networkError(detail: "Proxy URL must include a scheme (e.g. http:// or https://).")
        }

        let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
        let afterScheme = String(trimmed[schemeRange.upperBound...])
        guard !scheme.isEmpty, !afterScheme.isEmpty else {
            throw .networkError(detail: "Proxy URL is missing a scheme or host.")
        }

        // Parse standard RFC 3986 URLs strictly (without silently auto-encoding invalid characters)
        // so `@` inside path/query never gets reinterpreted as userinfo while invalid spaces/chars fail cleanly.
        if let components = URLComponents(string: trimmed, encodingInvalidCharacters: false),
            let host = components.host,
            !host.isEmpty,
            components.fragment == nil
        {
            if let port = components.port, !(1...65535).contains(port) {
                throw .networkError(detail: "Malformed proxy URL.")
            }
            if components.user != nil || components.password != nil {
                return reconstructNormalizedURL(
                    scheme: scheme,
                    components: components,
                    host: host
                )
            }
            return "\(scheme)://\(afterScheme)"
        }

        // Fall back to raw-credential recovery ONLY when standard parsing failed (or saw a `#` inside a password)
        // and the substring before the last `@` unambiguously represents credentials rather than a host/path.
        if let lastAt = afterScheme.lastIndex(of: "@") {
            let candidateHostAndRest = String(afterScheme[afterScheme.index(after: lastAt)...])
            let candidateUserInfo = String(afterScheme[..<lastAt])
            let isExplicitUserPass = candidateUserInfo.contains(":")
            let hasPathOrQueryDelimiter =
                candidateUserInfo.contains("/")
                || candidateUserInfo.contains("?")
                || candidateUserInfo.contains("#")
            if (isExplicitUserPass || !hasPathOrQueryDelimiter),
                isValidHostAndRest(candidateHostAndRest, scheme: scheme)
            {
                let encodedUserInfo = encodeRawUserInfo(candidateUserInfo)
                return "\(scheme)://\(encodedUserInfo)@\(candidateHostAndRest)"
            }
        }

        throw .networkError(detail: "Malformed proxy URL.")
    }

    /// Extracts the lowercased URL scheme (before `://`) from `rawURL`, if present.
    public static func extractScheme(from rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: "://") else {
            return nil
        }
        let scheme = String(trimmed[..<range.lowerBound]).lowercased()
        return scheme.isEmpty ? nil : scheme
    }

    /// Returns `true` when `proxyURL` contains embedded authority credentials (`user@` or `user:pass@`).
    public static func containsCredentials(in proxyURL: String) -> Bool {
        let trimmed = proxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeRange = trimmed.range(of: "://") else {
            return false
        }
        let afterScheme = trimmed[schemeRange.upperBound...]
        let authorityEnd =
            afterScheme.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? afterScheme.endIndex
        let authority = afterScheme[..<authorityEnd]
        return authority.contains("@")
    }

    /// Returns `true` when `value` contains ASCII control scalars (`< 0x20` or `0x7F`, including `\r`, `\n`, `\0`).
    internal static func containsForbiddenControlScalars(_ value: String, allowTab: Bool = false) -> Bool {
        value.unicodeScalars.contains { scalar in
            if allowTab && scalar.value == 0x09 {
                return false
            }
            return scalar.value < 0x20 || scalar.value == 0x7F
        }
    }

    // MARK: - Private Helpers

    private static func containsAuthorityDelimiter(_ host: String) -> Bool {
        host.unicodeScalars.contains { scalar in
            scalar == "@" || scalar == "/" || scalar == "?" || scalar == "#" || scalar == "\\"
        }
    }

    private static func reconstructNormalizedURL(
        scheme: String,
        components: URLComponents,
        host: String
    ) -> String {
        let encodedUser = percentEncodeUserInfoComponent(components.user ?? "")
        let userInfoSegment: String =
            if let password = components.password {
                "\(encodedUser):\(percentEncodeUserInfoComponent(password))@"
            } else {
                "\(encodedUser)@"
            }
        let formattedHost: String =
            if host.contains(":"), !host.hasPrefix("["), !host.hasSuffix("]") {
                "[\(host)]"
            } else {
                host
            }
        let portSegment = components.port.map { ":\($0)" } ?? ""
        let pathSegment = components.percentEncodedPath
        let querySegment = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return "\(scheme)://\(userInfoSegment)\(formattedHost)\(portSegment)\(pathSegment)\(querySegment)"
    }

    private static func splitLines(_ content: String) -> [String] {
        guard !content.isEmpty else { return [] }
        let normalized =
            content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    private static func parseAssignmentLine(_ line: String) -> (String, String)? {
        let trimmedLeading = line.drop { $0 == " " || $0 == "\t" }
        guard !trimmedLeading.isEmpty, !trimmedLeading.hasPrefix("#") else {
            return nil
        }
        guard let equalsIndex = trimmedLeading.firstIndex(of: "=") else {
            return nil
        }
        let rawKey = String(trimmedLeading[..<equalsIndex])
        guard isValidEnvKey(rawKey) else {
            return nil
        }
        let value = String(trimmedLeading[trimmedLeading.index(after: equalsIndex)...])
        return (rawKey, value)
    }

    private static func isValidEnvKey(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        let validStart =
            (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard validStart else { return false }
        for scalar in key.unicodeScalars.dropFirst() {
            let v = scalar.value
            let validChar =
                (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "_"
            if !validChar {
                return false
            }
        }
        return true
    }

    private static func sanitizeSingleLineValue(_ value: String) -> String {
        let stripped = String(
            String.UnicodeScalarView(
                value.unicodeScalars.filter { scalar in
                    scalar.value != 0x0A && scalar.value != 0x0D && scalar.value != 0x00
                }
            )
        )
        return stripped.trimmingCharacters(in: .whitespaces)
    }

    private static func nonEmptyValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func orderedAppendKeys(
        from updates: [String: String],
        excluding emittedKeys: Set<String>,
        preferredOrder: [String]
    ) -> [String] {
        var result: [String] = []
        var seen = emittedKeys
        for key in preferredOrder where updates[key] != nil && !seen.contains(key) {
            result.append(key)
            seen.insert(key)
        }
        for key in updates.keys.sorted() where !seen.contains(key) {
            result.append(key)
            seen.insert(key)
        }
        return result
    }

    private static func encodeRawUserInfo(_ rawUserInfo: String) -> String {
        if let colonIndex = rawUserInfo.firstIndex(of: ":") {
            let rawUser = String(rawUserInfo[..<colonIndex])
            let rawPassword = String(rawUserInfo[rawUserInfo.index(after: colonIndex)...])
            let decodedUser = rawUser.removingPercentEncoding ?? rawUser
            let decodedPassword = rawPassword.removingPercentEncoding ?? rawPassword
            return "\(percentEncodeUserInfoComponent(decodedUser)):\(percentEncodeUserInfoComponent(decodedPassword))"
        }
        let decodedUser = rawUserInfo.removingPercentEncoding ?? rawUserInfo
        return percentEncodeUserInfoComponent(decodedUser)
    }

    private static func percentEncodeUserInfoComponent(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: userInfoAllowedCharacters) ?? component
    }

    private static func isValidHostAndRest(_ hostAndRest: String, scheme: String) -> Bool {
        guard !hostAndRest.isEmpty, !hostAndRest.contains("@") else {
            return false
        }
        guard let components = URLComponents(string: "\(scheme)://\(hostAndRest)", encodingInvalidCharacters: false),
            let host = components.host,
            !host.isEmpty,
            components.fragment == nil
        else {
            return false
        }
        if let port = components.port, !(1...65535).contains(port) {
            return false
        }
        return true
    }

    private static func readUTF8File(at url: URL) throws(RackError) -> String {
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

    private static func createBackup(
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

    private static func formatBackupTimestamp(_ date: Date) -> String {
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

    private static func zeroPadded(_ value: Int, width: Int) -> String {
        let raw = String(max(0, value))
        if raw.count >= width {
            return raw
        }
        return String(repeating: "0", count: width - raw.count) + raw
    }
}

// MARK: - ProxySyncService Models

/// Read-only warning reported when a system-level `brew.env` file sets proxy keys or forces system priority.
public struct SystemBrewEnvOverrideWarning: Codable, Sendable, Equatable, Hashable {
    public let filePath: String
    public let overridingKeys: [String]
    public let systemEnvTakesPriority: Bool

    public init(filePath: String, overridingKeys: [String], systemEnvTakesPriority: Bool) {
        self.filePath = filePath
        self.overridingKeys = overridingKeys
        self.systemEnvTakesPriority = systemEnvTakesPriority
    }
}

/// Live proxy configuration snapshot read directly from native `brew.env`, `vfox config --list`, and macOS system proxy.
public struct ProxySyncSnapshot: Sendable, Equatable {
    public let mode: ProxyMode
    public let effectiveConfig: ProxyConfig
    public let brewEnvConfig: ProxyConfig
    public let vfoxProxyEnabled: Bool
    public let vfoxProxyURL: String?
    public let vfoxConfigAvailable: Bool
    public let systemProxy: UnsafeDarwinBridge.SystemProxySettings?
    public let systemOverrideWarnings: [SystemBrewEnvOverrideWarning]
    public let systemEnvTakesPriority: Bool

    public init(
        mode: ProxyMode,
        effectiveConfig: ProxyConfig,
        brewEnvConfig: ProxyConfig,
        vfoxProxyEnabled: Bool,
        vfoxProxyURL: String?,
        vfoxConfigAvailable: Bool,
        systemProxy: UnsafeDarwinBridge.SystemProxySettings?,
        systemOverrideWarnings: [SystemBrewEnvOverrideWarning],
        systemEnvTakesPriority: Bool
    ) {
        self.mode = mode
        self.effectiveConfig = effectiveConfig
        self.brewEnvConfig = brewEnvConfig
        self.vfoxProxyEnabled = vfoxProxyEnabled
        self.vfoxProxyURL = vfoxProxyURL
        self.vfoxConfigAvailable = vfoxConfigAvailable
        self.systemProxy = systemProxy
        self.systemOverrideWarnings = systemOverrideWarnings
        self.systemEnvTakesPriority = systemEnvTakesPriority
    }
}

/// Subprocess environment mutation explicitly clearing inherited proxy variables before applying active ones.
public struct RuntimeEnvironmentMutation: Sendable, Equatable {
    public let removals: Set<String>
    public let additions: [String: String]

    public init(removals: Set<String>, additions: [String: String]) {
        self.removals = removals
        self.additions = additions
    }
}

/// Outcome returned after applying a proxy configuration mode via `ProxySyncService.apply(_:)`.
public struct ProxyApplyResult: Sendable, Equatable {
    public let mode: ProxyMode
    public let appliedConfig: ProxyConfig
    public let runtimeEnvironment: [String: String]
    public let runtimeEnvironmentRemovals: Set<String>
    public let brewEnvBackupURL: URL?
    public let vfoxConfigPermissionsTightened: Bool
    public let systemOverrideWarnings: [SystemBrewEnvOverrideWarning]

    public init(
        mode: ProxyMode,
        appliedConfig: ProxyConfig,
        runtimeEnvironment: [String: String],
        runtimeEnvironmentRemovals: Set<String> = ProxySyncService.managedProxyEnvironmentKeys,
        brewEnvBackupURL: URL? = nil,
        vfoxConfigPermissionsTightened: Bool = false,
        systemOverrideWarnings: [SystemBrewEnvOverrideWarning] = []
    ) {
        self.mode = mode
        self.appliedConfig = appliedConfig
        self.runtimeEnvironment = runtimeEnvironment
        self.runtimeEnvironmentRemovals = runtimeEnvironmentRemovals
        self.brewEnvBackupURL = brewEnvBackupURL
        self.vfoxConfigPermissionsTightened = vfoxConfigPermissionsTightened
        self.systemOverrideWarnings = systemOverrideWarnings
    }
}

// MARK: - Internal Synchronization Primitives

private final class ObservedVfoxProxyCache: Sendable {
    struct State: Sendable {
        var enabled = false
        var url: String?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func read() -> State {
        state.withLock { $0 }
    }

    func update(enabled: Bool, url: String?) {
        state.withLock {
            $0.enabled = enabled
            $0.url = url
        }
    }
}

private actor AsyncFIFOSerializer {
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isBusy {
            isBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isBusy = false
        }
    }
}

// MARK: - ProxySyncService

/// Unified cross-engine proxy synchronization service for Homebrew 7.x (`brew.env`),
/// `vfox` 1.1.x (`vfox config`), and CmdRack's own subprocess / HTTP execution environment.
public struct ProxySyncService: Sendable {
    public typealias SystemProxyProvider = @Sendable () -> UnsafeDarwinBridge.SystemProxySettings?

    public static let vfoxCommandTimeout: Duration = .seconds(15)

    /// All 8 managed lowercase/uppercase proxy environment variable keys stripped before overlaying active settings.
    public static let managedProxyEnvironmentKeys: Set<String> = [
        "http_proxy",
        "HTTP_PROXY",
        "https_proxy",
        "HTTPS_PROXY",
        "all_proxy",
        "ALL_PROXY",
        "no_proxy",
        "NO_PROXY",
    ]

    private static let supportedManualSchemes: Set<String> = ["http", "https"]

    public let paths: AppPaths
    private let commandRunner: any CommandRunning
    private let stateStore: StateStore?
    private let eventBus: RackEventBus?
    private let systemProxyProvider: SystemProxyProvider
    private let nowProvider: @Sendable () -> Date
    private let vfoxProxyCache: ObservedVfoxProxyCache
    private let applySerializer: AsyncFIFOSerializer

    public init(
        paths: AppPaths,
        commandRunner: any CommandRunning,
        stateStore: StateStore? = nil,
        eventBus: RackEventBus? = nil,
        systemProxyProvider: @escaping SystemProxyProvider = UnsafeDarwinBridge.readSystemProxySettings,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.commandRunner = commandRunner
        self.stateStore = stateStore
        self.eventBus = eventBus
        self.systemProxyProvider = systemProxyProvider
        self.nowProvider = nowProvider
        self.vfoxProxyCache = ObservedVfoxProxyCache()
        self.applySerializer = AsyncFIFOSerializer()
    }

    // MARK: - Native SSOT Reading & System Override Detection

    /// Parses the flat `key = value` output of `vfox config --list` without requiring a YAML parser.
    public static func parseVfoxConfigList(_ output: String) -> [String: String] {
        var values: [String: String] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            guard let eqIndex = rawLine.firstIndex(of: "=") else {
                continue
            }
            let key = rawLine[..<eqIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            let value = rawLine[rawLine.index(after: eqIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
            values[key] = value
        }
        return values
    }

    /// Reads native `brew.env`, `vfox config --list`, macOS system proxy settings, and system-level
    /// `brew.env` override warnings directly from their authoritative sources.
    public func readNativeSnapshot() async throws(RackError) -> ProxySyncSnapshot {
        let brewEnvConfig = try BrewEnvPatcher.readProxyConfig(from: paths.authoritativeBrewEnvURL)
        let vfoxRead = await queryVfoxProxyState()
        if vfoxRead.available {
            vfoxProxyCache.update(enabled: vfoxRead.enabled, url: vfoxRead.url)
        }

        let systemProxy = systemProxyProvider()
        let warnings = detectSystemOverrideWarnings()
        let systemEnvTakesPriority = isSystemEnvPriorityEnabled(warnings: warnings)
        let storedMode = try readStoredProxyMode()

        let resolved = Self.resolveEffectiveConfig(
            storedMode: storedMode,
            brewEnvConfig: brewEnvConfig,
            vfoxProxyEnabled: vfoxRead.enabled,
            vfoxProxyURL: vfoxRead.url,
            systemProxy: systemProxy
        )

        return ProxySyncSnapshot(
            mode: resolved.mode,
            effectiveConfig: resolved.effectiveConfig,
            brewEnvConfig: brewEnvConfig,
            vfoxProxyEnabled: vfoxRead.enabled,
            vfoxProxyURL: vfoxRead.url,
            vfoxConfigAvailable: vfoxRead.available,
            systemProxy: systemProxy,
            systemOverrideWarnings: warnings,
            systemEnvTakesPriority: systemEnvTakesPriority
        )
    }

    /// Inspects read-only system `brew.env` locations (`/etc/homebrew/brew.env` and
    /// `$HOMEBREW_PREFIX/etc/homebrew/brew.env`) and `HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY`
    /// without mutating any system file.
    public func detectSystemOverrideWarnings() -> [SystemBrewEnvOverrideWarning] {
        let envTakesPriority = paths.environment["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1"
        var warnings: [SystemBrewEnvOverrideWarning] = []

        for url in paths.systemBrewEnvURLs {
            guard let entries = try? BrewEnvPatcher.readEntries(from: url), !entries.isEmpty else {
                continue
            }
            let filePriority = entries["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1"
            let takesPriority = envTakesPriority || filePriority
            let proxyKeysFound = entries.keys
                .filter { BrewEnvPatcher.systemOverrideProxyKeys.contains($0) && !(entries[$0] ?? "").isEmpty }
                .sorted()

            if !proxyKeysFound.isEmpty || takesPriority {
                warnings.append(
                    SystemBrewEnvOverrideWarning(
                        filePath: url.path,
                        overridingKeys: proxyKeysFound,
                        systemEnvTakesPriority: takesPriority
                    )
                )
            }
        }

        if warnings.isEmpty && envTakesPriority {
            warnings.append(
                SystemBrewEnvOverrideWarning(
                    filePath: paths.systemEtcBrewEnvURL.path,
                    overridingKeys: [],
                    systemEnvTakesPriority: true
                )
            )
        }

        return warnings
    }

    // MARK: - Runtime Subprocess Environment Computation

    /// Computes the subprocess environment additions (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`
    /// and uppercase equivalents) for `config` without writing anything to disk.
    public func runtimeEnvironment(for config: ProxyConfig) -> [String: String] {
        switch config.mode {
        case .disabled:
            return [:]
        case .system:
            return Self.runtimeEnvironment(fromSystemSettings: systemProxyProvider())
        case .manual:
            return Self.runtimeEnvironment(
                httpProxy: config.httpProxy,
                httpsProxy: config.httpsProxy,
                allProxy: config.allProxy,
                noProxy: config.noProxy
            )
        }
    }

    /// Returns both explicit proxy key removals and active proxy additions for subprocess execution.
    public func runtimeEnvironmentMutation(for config: ProxyConfig) -> RuntimeEnvironmentMutation {
        RuntimeEnvironmentMutation(
            removals: Self.managedProxyEnvironmentKeys,
            additions: runtimeEnvironment(for: config)
        )
    }

    /// Strips all managed proxy keys from `baseEnvironment` before overlaying active proxy keys for `config`,
    /// preserving all unrelated environment variables.
    public func applyingRuntimeEnvironment(
        for config: ProxyConfig,
        to baseEnvironment: [String: String]
    ) -> [String: String] {
        var result = baseEnvironment
        let mutation = runtimeEnvironmentMutation(for: config)
        for key in mutation.removals {
            result.removeValue(forKey: key)
        }
        for (key, value) in mutation.additions {
            result[key] = value
        }
        return result
    }

    /// Asynchronously resolves the authoritative effective `ProxyConfig` across `StateStore`,
    /// native `brew.env`, live `vfox config --list`, and macOS system proxy settings.
    public func effectiveProxyConfig() async throws(RackError) -> ProxyConfig {
        try await readNativeSnapshot().effectiveConfig
    }

    /// Synchronously resolves the current effective `ProxyConfig` using the shared resolution logic
    /// and the latest cached `vfox` observation (suitable for `EphemeralHTTPFetcher.defaultProxyProvider`).
    public func currentEffectiveProxyConfig() throws(RackError) -> ProxyConfig {
        let storedMode = try readStoredProxyMode()
        let brewEnvConfig = try BrewEnvPatcher.readProxyConfig(from: paths.authoritativeBrewEnvURL)
        let cachedVfox = vfoxProxyCache.read()
        return Self.resolveEffectiveConfig(
            storedMode: storedMode,
            brewEnvConfig: brewEnvConfig,
            vfoxProxyEnabled: cachedVfox.enabled,
            vfoxProxyURL: cachedVfox.url,
            systemProxy: systemProxyProvider()
        ).effectiveConfig
    }

    // MARK: - Applying Proxy Configuration

    /// Applies `config` serially across overlapping callers according to CmdRack's unified proxy contract:
    /// - `.disabled`: strips proxy keys from `brew.env` and unsets `vfox` proxy keys with rollback on partial failure.
    /// - `.system`: computes runtime subprocess ENV from macOS system proxy without persisting to `brew.env` or `vfox`.
    /// - `.manual`: validates schemes & `no_proxy` FIRST (blocking `socks5://` / `socks5h://` / `socks://` for `vfox`
    ///   before mutating either file), patches `brew.env` (`0o600` + backup), configures `vfox`, tightens
    ///   `$HOME/.vfox/config.yaml` to `0o600` immediately after writing credentials (before `proxy.enable`),
    ///   rolls back on partial failure, updates `StateStore`, and publishes `.proxyConfigChanged`.
    @discardableResult
    public func apply(
        _ config: ProxyConfig,
        syncVfox: Bool = true
    ) async throws(RackError) -> ProxyApplyResult {
        await applySerializer.acquire()
        do {
            let result = try await applySerialized(config, syncVfox: syncVfox)
            await applySerializer.release()
            return result
        } catch {
            await applySerializer.release()
            throw error
        }
    }

    // MARK: - Private Serialized Apply & Rollback

    private struct PreMutationBrewEnvState {
        let existed: Bool
        let rawData: Data
        let permissions: UInt16
    }

    private struct ObservedVfoxState {
        let available: Bool
        let enabled: Bool
        let url: String?
    }

    private func applySerialized(
        _ config: ProxyConfig,
        syncVfox: Bool
    ) async throws(RackError) -> ProxyApplyResult {
        let now = nowProvider()
        let warnings = detectSystemOverrideWarnings()

        switch config.mode {
        case .disabled:
            return try await applyDisabled(syncVfox: syncVfox, warnings: warnings, now: now)

        case .system:
            let systemSettings = systemProxyProvider()
            let env = Self.runtimeEnvironment(fromSystemSettings: systemSettings)
            let effectiveConfig = Self.proxyConfig(fromSystemSettings: systemSettings)

            try stateStore?.setProxyMode(.system, updatedAt: now)
            await eventBus?.publish(.proxyConfigChanged(mode: .system, timestamp: now))

            return ProxyApplyResult(
                mode: .system,
                appliedConfig: effectiveConfig,
                runtimeEnvironment: env,
                runtimeEnvironmentRemovals: Self.managedProxyEnvironmentKeys,
                brewEnvBackupURL: nil,
                vfoxConfigPermissionsTightened: false,
                systemOverrideWarnings: warnings
            )

        case .manual:
            return try await applyManual(config, syncVfox: syncVfox, warnings: warnings, now: now)
        }
    }

    private func applyDisabled(
        syncVfox: Bool,
        warnings: [SystemBrewEnvOverrideWarning],
        now: Date
    ) async throws(RackError) -> ProxyApplyResult {
        let preBrewEnv = try capturePreMutationBrewEnvState()
        let preVfox: ObservedVfoxState? = syncVfox ? await queryVfoxProxyState() : nil

        let patchResult = try BrewEnvPatcher.apply(
            updates: [
                "http_proxy": nil,
                "https_proxy": nil,
                "all_proxy": nil,
                "no_proxy": nil,
            ],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            createIfMissing: false,
            now: now
        )

        var vfoxMutated = false
        do {
            if syncVfox {
                vfoxMutated = try await unsetVfoxProxy()
            }
            try stateStore?.setProxyMode(.disabled, updatedAt: now)
        } catch let failure as VfoxMutationFailure {
            try await rollbackAfterApplyFailure(
                originalError: failure.underlying,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: failure.didMutate,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw failure.underlying
        } catch let rackError as RackError {
            try await rollbackAfterApplyFailure(
                originalError: rackError,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw rackError
        } catch {
            let wrapped = RackError.ioError(
                path: paths.authoritativeBrewEnvURL.path, detail: error.localizedDescription)
            try await rollbackAfterApplyFailure(
                originalError: wrapped,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw wrapped
        }

        if syncVfox {
            vfoxProxyCache.update(enabled: false, url: nil)
        }
        await eventBus?.publish(.proxyConfigChanged(mode: .disabled, timestamp: now))

        return ProxyApplyResult(
            mode: .disabled,
            appliedConfig: ProxyConfig(mode: .disabled),
            runtimeEnvironment: [:],
            runtimeEnvironmentRemovals: Self.managedProxyEnvironmentKeys,
            brewEnvBackupURL: patchResult.backupURL,
            vfoxConfigPermissionsTightened: false,
            systemOverrideWarnings: warnings
        )
    }

    private func applyManual(
        _ config: ProxyConfig,
        syncVfox: Bool,
        warnings: [SystemBrewEnvOverrideWarning],
        now: Date
    ) async throws(RackError) -> ProxyApplyResult {
        // Validate and normalize ALL manual proxy fields BEFORE mutating either `brew.env` or `vfox`.
        let normalizedHTTP = try validateAndNormalizeManualURL(config.httpProxy)
        let normalizedHTTPS = try validateAndNormalizeManualURL(config.httpsProxy)
        let normalizedAll = try validateAndNormalizeManualURL(config.allProxy)
        let normalizedNoProxy = try normalizeNoProxy(config.noProxy)

        let appliedConfig = ProxyConfig(
            mode: .manual,
            httpProxy: normalizedHTTP,
            httpsProxy: normalizedHTTPS,
            allProxy: normalizedAll,
            noProxy: normalizedNoProxy
        )

        let preBrewEnv = try capturePreMutationBrewEnvState()
        let preVfox: ObservedVfoxState? = syncVfox ? await queryVfoxProxyState() : nil

        let patchResult = try BrewEnvPatcher.apply(
            updates: [
                "http_proxy": normalizedHTTP,
                "https_proxy": normalizedHTTPS,
                "all_proxy": normalizedAll,
                "no_proxy": normalizedNoProxy,
            ],
            to: paths.authoritativeBrewEnvURL,
            backupRootURL: paths.backupsDirURL,
            createIfMissing: true,
            now: now
        )

        let effectiveVfoxURL = normalizedHTTPS ?? normalizedHTTP ?? normalizedAll
        var tightenedVfoxPermissions = false
        var vfoxMutated = false

        do {
            if syncVfox {
                if let effectiveVfoxURL {
                    let requiresTightening = BrewEnvPatcher.containsCredentials(in: effectiveVfoxURL)
                    let outcome = try await setVfoxProxy(
                        url: effectiveVfoxURL,
                        requiresPermissionTightening: requiresTightening
                    )
                    vfoxMutated = outcome.didMutate
                    tightenedVfoxPermissions = outcome.permissionsTightened
                } else {
                    vfoxMutated = try await unsetVfoxProxy()
                }
            }
            try stateStore?.setProxyMode(.manual, updatedAt: now)
        } catch let failure as VfoxMutationFailure {
            try await rollbackAfterApplyFailure(
                originalError: failure.underlying,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: failure.didMutate,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw failure.underlying
        } catch let rackError as RackError {
            try await rollbackAfterApplyFailure(
                originalError: rackError,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw rackError
        } catch {
            let wrapped = RackError.ioError(
                path: paths.authoritativeBrewEnvURL.path, detail: error.localizedDescription)
            try await rollbackAfterApplyFailure(
                originalError: wrapped,
                brewEnvDidModify: patchResult.didModifyFile,
                preBrewEnv: preBrewEnv,
                vfoxMutated: vfoxMutated,
                preVfox: preVfox,
                backupURL: patchResult.backupURL
            )
            throw wrapped
        }

        if syncVfox {
            if let effectiveVfoxURL {
                vfoxProxyCache.update(enabled: true, url: effectiveVfoxURL)
            } else {
                vfoxProxyCache.update(enabled: false, url: nil)
            }
        }
        await eventBus?.publish(.proxyConfigChanged(mode: .manual, timestamp: now))

        let runtimeEnv = Self.runtimeEnvironment(
            httpProxy: normalizedHTTP,
            httpsProxy: normalizedHTTPS,
            allProxy: normalizedAll,
            noProxy: normalizedNoProxy
        )

        return ProxyApplyResult(
            mode: .manual,
            appliedConfig: appliedConfig,
            runtimeEnvironment: runtimeEnv,
            runtimeEnvironmentRemovals: Self.managedProxyEnvironmentKeys,
            brewEnvBackupURL: patchResult.backupURL,
            vfoxConfigPermissionsTightened: tightenedVfoxPermissions,
            systemOverrideWarnings: warnings
        )
    }

    private struct VfoxMutationFailure: Error {
        let underlying: RackError
        let didMutate: Bool
    }

    private func capturePreMutationBrewEnvState() throws(RackError) -> PreMutationBrewEnvState {
        let url = paths.authoritativeBrewEnvURL
        return try BrewEnvPatcher.withLockedFile(at: url) { () throws(RackError) in
            let status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
            guard status.exists else {
                return PreMutationBrewEnvState(existed: false, rawData: Data(), permissions: 0o600)
            }
            if status.isSymlink {
                let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
                throw .configSymlinkDetected(path: url.path, target: target)
            }
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw .ioError(path: url.path, detail: error.localizedDescription)
            }
            return PreMutationBrewEnvState(
                existed: true,
                rawData: data,
                permissions: status.permissions ?? 0o600
            )
        }
    }

    private func rollbackAfterApplyFailure(
        originalError: RackError,
        brewEnvDidModify: Bool,
        preBrewEnv: PreMutationBrewEnvState,
        vfoxMutated: Bool,
        preVfox: ObservedVfoxState?,
        backupURL: URL?
    ) async throws(RackError) {
        var rollbackFailures: [String] = []

        if vfoxMutated, let preVfox {
            do {
                try await restoreVfoxProxyState(preVfox)
            } catch {
                rollbackFailures.append(
                    "vfox restore failed: \(CredentialRedactor.redact(error.errorDescription ?? error.code))"
                )
            }
        }

        if brewEnvDidModify {
            do {
                try restoreBrewEnvState(preBrewEnv)
            } catch {
                rollbackFailures.append(
                    "brew.env restore failed: \(CredentialRedactor.redact(error.errorDescription ?? error.code))"
                )
            }
        }

        if !rollbackFailures.isEmpty {
            let originalSummary = CredentialRedactor.redact(originalError.errorDescription ?? originalError.code)
            let backupHint = backupURL?.path ?? "none"
            throw .ioError(
                path: paths.authoritativeBrewEnvURL.path,
                detail:
                    "Proxy apply failed (\(originalSummary)) and rollback failed (\(rollbackFailures.joined(separator: "; "))). Backup: \(backupHint)."
            )
        }
    }

    private func restoreBrewEnvState(_ preBrewEnv: PreMutationBrewEnvState) throws(RackError) {
        let url = paths.authoritativeBrewEnvURL
        try BrewEnvPatcher.withLockedFile(at: url) { () throws(RackError) in
            if preBrewEnv.existed {
                try UnsafeDarwinBridge.createSecureFileAtomically(
                    atPath: url.path,
                    permissions: preBrewEnv.permissions,
                    contents: preBrewEnv.rawData,
                    fsyncBeforeRename: true
                )
            } else if FileManager.default.fileExists(atPath: url.path) {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    throw .ioError(path: url.path, detail: error.localizedDescription)
                }
            }
        }
    }

    private func restoreVfoxProxyState(_ previous: ObservedVfoxState) async throws(RackError) {
        guard previous.available else {
            try await runUnsetVfoxProxyCommands()
            return
        }
        if let previousURL = previous.url, !previousURL.isEmpty {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.url", previousURL],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            if BrewEnvPatcher.containsCredentials(in: previousURL) {
                try tightenVfoxConfigPermissions()
            }
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.enable", previous.enabled ? "true" : "false"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            if BrewEnvPatcher.containsCredentials(in: previousURL) {
                try tightenVfoxConfigPermissions()
            }
        } else {
            try await runUnsetVfoxProxyCommands()
        }
    }

    private func runUnsetVfoxProxyCommands() async throws(RackError) {
        _ = try await commandRunner.run(
            CommandSpec(
                executablePath: paths.vfoxExecutableURL.path,
                arguments: ["config", "--unset", "proxy.url"],
                workingDirectory: paths.homeDirectoryURL.path,
                timeout: Self.vfoxCommandTimeout
            )
        )
        _ = try await commandRunner.run(
            CommandSpec(
                executablePath: paths.vfoxExecutableURL.path,
                arguments: ["config", "--unset", "proxy.enable"],
                workingDirectory: paths.homeDirectoryURL.path,
                timeout: Self.vfoxCommandTimeout
            )
        )
    }

    // MARK: - Private Helpers

    private func readStoredProxyMode() throws(RackError) -> ProxyMode? {
        guard let stateStore else { return nil }
        return try stateStore.preference(for: .proxyMode, as: ProxyMode.self)
    }

    private func queryVfoxProxyState() async -> ObservedVfoxState {
        let listSpec = CommandSpec(
            executablePath: paths.vfoxExecutableURL.path,
            arguments: ["config", "--list"],
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.vfoxCommandTimeout
        )
        guard let output = try? await commandRunner.run(listSpec) else {
            return ObservedVfoxState(available: false, enabled: false, url: nil)
        }
        let parsed = Self.parseVfoxConfigList(output.stdoutString)
        let enabled = parsed["proxy.enable"]?.lowercased() == "true"
        let rawURL = parsed["proxy.url"]
        let url = (rawURL?.isEmpty == false) ? rawURL : nil
        return ObservedVfoxState(available: true, enabled: enabled, url: url)
    }

    internal static func resolveEffectiveConfig(
        storedMode: ProxyMode?,
        brewEnvConfig: ProxyConfig,
        vfoxProxyEnabled: Bool,
        vfoxProxyURL: String?,
        systemProxy: UnsafeDarwinBridge.SystemProxySettings?
    ) -> (mode: ProxyMode, effectiveConfig: ProxyConfig) {
        let resolvedMode: ProxyMode
        if let storedMode {
            resolvedMode = storedMode
        } else if brewEnvConfig.mode == .manual || (vfoxProxyEnabled && vfoxProxyURL != nil) {
            resolvedMode = .manual
        } else {
            resolvedMode = .disabled
        }

        let effectiveConfig: ProxyConfig
        switch resolvedMode {
        case .disabled:
            effectiveConfig = ProxyConfig(mode: .disabled)
        case .system:
            effectiveConfig = proxyConfig(fromSystemSettings: systemProxy)
        case .manual:
            let fallbackHTTP = brewEnvConfig.httpProxy ?? (vfoxProxyEnabled ? vfoxProxyURL : nil)
            let fallbackHTTPS = brewEnvConfig.httpsProxy ?? (vfoxProxyEnabled ? vfoxProxyURL : nil)
            effectiveConfig = ProxyConfig(
                mode: .manual,
                httpProxy: fallbackHTTP,
                httpsProxy: fallbackHTTPS,
                allProxy: brewEnvConfig.allProxy,
                noProxy: brewEnvConfig.noProxy
            )
        }

        return (mode: resolvedMode, effectiveConfig: effectiveConfig)
    }

    private func validateAndNormalizeManualURL(_ rawURL: String?) throws(RackError) -> String? {
        guard let rawURL else { return nil }
        guard !BrewEnvPatcher.containsForbiddenControlScalars(rawURL) else {
            throw .networkError(detail: "Proxy URL must not contain control characters.")
        }
        let trimmed = rawURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        guard let scheme = BrewEnvPatcher.extractScheme(from: trimmed) else {
            throw .networkError(detail: "Manual proxy URL must include an http:// or https:// scheme.")
        }
        guard Self.supportedManualSchemes.contains(scheme) else {
            throw .proxyProtocolUnsupported(scheme: scheme, target: "vfox")
        }

        return try BrewEnvPatcher.normalizeAndEncodeProxyURL(trimmed)
    }

    private func normalizeNoProxy(_ raw: String?) throws(RackError) -> String? {
        guard let raw else { return nil }
        guard !BrewEnvPatcher.containsForbiddenControlScalars(raw, allowTab: true) else {
            throw .networkError(detail: "no_proxy must not contain line breaks or control characters.")
        }
        let items =
            raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return items.isEmpty ? nil : items.joined(separator: ",")
    }

    private func setVfoxProxy(
        url: String,
        requiresPermissionTightening: Bool
    ) async throws -> (didMutate: Bool, permissionsTightened: Bool) {
        do {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.url", url],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: false)
        }

        var tightened = false
        do {
            // Tighten `~/.vfox/config.yaml` immediately after credentials land on disk and BEFORE `proxy.enable`.
            if requiresPermissionTightening {
                try tightenVfoxConfigPermissions()
                tightened = true
            }
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "proxy.enable", "true"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            if requiresPermissionTightening {
                try tightenVfoxConfigPermissions()
            }
            return (didMutate: true, permissionsTightened: tightened)
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: true)
        }
    }

    private func unsetVfoxProxy() async throws -> Bool {
        do {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "--unset", "proxy.url"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: false)
        }

        do {
            _ = try await commandRunner.run(
                CommandSpec(
                    executablePath: paths.vfoxExecutableURL.path,
                    arguments: ["config", "--unset", "proxy.enable"],
                    workingDirectory: paths.homeDirectoryURL.path,
                    timeout: Self.vfoxCommandTimeout
                )
            )
            return true
        } catch {
            throw VfoxMutationFailure(underlying: error, didMutate: true)
        }
    }

    private func tightenVfoxConfigPermissions() throws(RackError) {
        let configPath = paths.vfoxConfigFileURL.path
        let status = try UnsafeDarwinBridge.inspectPathStrict(configPath)
        if status.exists && status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: configPath)) ?? ""
            throw .configSymlinkDetected(path: configPath, target: target)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o600, atPath: configPath)
    }

    private func isSystemEnvPriorityEnabled(warnings: [SystemBrewEnvOverrideWarning]) -> Bool {
        paths.environment["HOMEBREW_SYSTEM_ENV_TAKES_PRIORITY"] == "1"
            || warnings.contains { $0.systemEnvTakesPriority }
    }

    private static func proxyConfig(
        fromSystemSettings settings: UnsafeDarwinBridge.SystemProxySettings?
    ) -> ProxyConfig {
        guard let settings else {
            return ProxyConfig(mode: .system)
        }
        let http = settings.http?.urlString(scheme: "http")
        let https = settings.https?.urlString(scheme: "http")
        let all = settings.socks?.urlString(scheme: "socks5")
        let noProxy = formatSystemNoProxy(settings)
        return ProxyConfig(
            mode: .system,
            httpProxy: http,
            httpsProxy: https,
            allProxy: all,
            noProxy: noProxy
        )
    }

    private static func runtimeEnvironment(
        fromSystemSettings settings: UnsafeDarwinBridge.SystemProxySettings?
    ) -> [String: String] {
        guard let settings else { return [:] }
        return runtimeEnvironment(
            httpProxy: settings.http?.urlString(scheme: "http"),
            httpsProxy: settings.https?.urlString(scheme: "http"),
            allProxy: settings.socks?.urlString(scheme: "socks5"),
            noProxy: formatSystemNoProxy(settings)
        )
    }

    private static func formatSystemNoProxy(_ settings: UnsafeDarwinBridge.SystemProxySettings) -> String? {
        var items = settings.exceptionsList
        if settings.excludeSimpleHostnames && !items.contains("localhost") {
            items.append("localhost")
        }
        return items.isEmpty ? nil : items.joined(separator: ",")
    }

    private static func runtimeEnvironment(
        httpProxy: String?,
        httpsProxy: String?,
        allProxy: String?,
        noProxy: String?
    ) -> [String: String] {
        var env: [String: String] = [:]
        if let httpProxy, !httpProxy.isEmpty {
            env["http_proxy"] = httpProxy
            env["HTTP_PROXY"] = httpProxy
        }
        if let httpsProxy, !httpsProxy.isEmpty {
            env["https_proxy"] = httpsProxy
            env["HTTPS_PROXY"] = httpsProxy
        }
        if let allProxy, !allProxy.isEmpty {
            env["all_proxy"] = allProxy
            env["ALL_PROXY"] = allProxy
        }
        if let noProxy, !noProxy.isEmpty {
            env["no_proxy"] = noProxy
            env["NO_PROXY"] = noProxy
        }
        return env
    }
}

/// Process-wide per-canonical-path lock table serializing `brew.env` read/patch/backup/write/rollback
/// critical sections across concurrent `BrewService` and `ProxySyncService` callers.
private final class BrewEnvPathLockTable: Sendable {
    private let locks = OSAllocatedUnfairLock<[String: NSLock]>(initialState: [:])

    func withLock<T>(
        for fileURL: URL,
        body: () throws(RackError) -> T
    ) throws(RackError) -> T {
        let key = Self.canonicalPathKey(for: fileURL)
        let pathLock = locks.withLock { table -> NSLock in
            if let existing = table[key] {
                return existing
            }
            let created = NSLock()
            table[key] = created
            return created
        }
        pathLock.lock()
        defer { pathLock.unlock() }
        return try body()
    }

    private static func canonicalPathKey(for fileURL: URL) -> String {
        let canonicalParent = fileURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return canonicalParent.appendingPathComponent(fileURL.lastPathComponent, isDirectory: false).path
    }
}
