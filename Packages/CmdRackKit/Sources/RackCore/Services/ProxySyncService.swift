public import Foundation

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
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        let content = try readUTF8File(at: fileURL)
        return parse(content: content)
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
    /// Rejects symbolic links at `fileURL` with `RackError.configSymlinkDetected`.
    @discardableResult
    public static func apply(
        updates: [String: String?],
        keyOrder: [String] = BrewEnvPatcher.proxyKeys,
        to fileURL: URL,
        backupRootURL: URL? = nil,
        createIfMissing: Bool = true,
        now: Date = Date()
    ) throws(RackError) -> BrewEnvPatchResult {
        let status = UnsafeDarwinBridge.inspectPath(fileURL.path)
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
            didModifyFile: existingContent != updatedContent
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
        let normalizedScheme = scheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedScheme.isEmpty else {
            throw .networkError(detail: "Proxy URL scheme must not be empty.")
        }

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
            !trimmedHost.contains(where: \.isWhitespace),
            !trimmedHost.contains("/")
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
    /// without double-encoding already percent-encoded credentials.
    public static func normalizeAndEncodeProxyURL(_ rawURL: String) throws(RackError) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw .networkError(detail: "Proxy URL must not be empty.")
        }
        guard !trimmed.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else {
            throw .networkError(detail: "Proxy URL must not contain control characters.")
        }
        guard let schemeRange = trimmed.range(of: "://") else {
            throw .networkError(detail: "Proxy URL must include a scheme (e.g. http:// or https://).")
        }

        let scheme = String(trimmed[..<schemeRange.lowerBound]).lowercased()
        let afterScheme = String(trimmed[schemeRange.upperBound...])
        guard !scheme.isEmpty, !afterScheme.isEmpty else {
            throw .networkError(detail: "Proxy URL is missing a scheme or host.")
        }

        // Check whether `@` belongs to authority userinfo (even when raw passwords include `@`, `:`, `/`, `#`, `?`).
        if let lastAt = afterScheme.lastIndex(of: "@") {
            let candidateHostAndRest = String(afterScheme[afterScheme.index(after: lastAt)...])
            let candidateUserInfo = String(afterScheme[..<lastAt])
            if isValidHostAndRest(candidateHostAndRest, scheme: scheme) {
                let encodedUserInfo = encodeRawUserInfo(candidateUserInfo)
                return "\(scheme)://\(encodedUserInfo)@\(candidateHostAndRest)"
            }
        }

        guard isValidHostAndRest(afterScheme, scheme: scheme) else {
            throw .networkError(
                detail: "Malformed proxy URL: \(CredentialRedactor.redact(trimmed))."
            )
        }
        return "\(scheme)://\(afterScheme)"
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

    // MARK: - Private Helpers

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
        guard let equalsIndex = line.firstIndex(of: "=") else {
            return nil
        }
        let rawKey = String(line[..<equalsIndex])
        guard isValidEnvKey(rawKey) else {
            return nil
        }
        let value = String(line[line.index(after: equalsIndex)...])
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
        value
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .trimmingCharacters(in: .whitespaces)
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
        guard let components = URLComponents(string: "\(scheme)://\(hostAndRest)"),
            let host = components.host,
            !host.isEmpty
        else {
            return false
        }
        if let port = components.port, !(1...65535).contains(port) {
            return false
        }
        return true
    }

    private static func readUTF8File(at url: URL) throws(RackError) -> String {
        do {
            let data = try Data(contentsOf: url)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    private static func createBackup(
        of fileURL: URL,
        originalBytes: Data,
        under backupRootURL: URL,
        now: Date
    ) throws(RackError) -> URL {
        let rootStatus = UnsafeDarwinBridge.inspectPath(backupRootURL.path)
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

/// Outcome returned after applying a proxy configuration mode via `ProxySyncService.apply(_:)`.
public struct ProxyApplyResult: Sendable, Equatable {
    public let mode: ProxyMode
    public let appliedConfig: ProxyConfig
    public let runtimeEnvironment: [String: String]
    public let brewEnvBackupURL: URL?
    public let vfoxConfigPermissionsTightened: Bool
    public let systemOverrideWarnings: [SystemBrewEnvOverrideWarning]

    public init(
        mode: ProxyMode,
        appliedConfig: ProxyConfig,
        runtimeEnvironment: [String: String],
        brewEnvBackupURL: URL? = nil,
        vfoxConfigPermissionsTightened: Bool = false,
        systemOverrideWarnings: [SystemBrewEnvOverrideWarning] = []
    ) {
        self.mode = mode
        self.appliedConfig = appliedConfig
        self.runtimeEnvironment = runtimeEnvironment
        self.brewEnvBackupURL = brewEnvBackupURL
        self.vfoxConfigPermissionsTightened = vfoxConfigPermissionsTightened
        self.systemOverrideWarnings = systemOverrideWarnings
    }
}

// MARK: - ProxySyncService

/// Unified cross-engine proxy synchronization service for Homebrew 7.x (`brew.env`),
/// `vfox` 1.1.x (`vfox config`), and CmdRack's own subprocess / HTTP execution environment.
public struct ProxySyncService: Sendable {
    public typealias SystemProxyProvider = @Sendable () -> UnsafeDarwinBridge.SystemProxySettings?

    public static let vfoxCommandTimeout: Duration = .seconds(15)

    private static let supportedManualSchemes: Set<String> = ["http", "https"]

    public let paths: AppPaths
    private let commandRunner: any CommandRunning
    private let stateStore: StateStore?
    private let eventBus: RackEventBus?
    private let systemProxyProvider: SystemProxyProvider
    private let nowProvider: @Sendable () -> Date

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

        var vfoxProxyEnabled = false
        var vfoxProxyURL: String?
        var vfoxConfigAvailable = false

        let listSpec = CommandSpec(
            executablePath: paths.vfoxExecutableURL.path,
            arguments: ["config", "--list"],
            workingDirectory: paths.homeDirectoryURL.path,
            timeout: Self.vfoxCommandTimeout
        )
        if let output = try? await commandRunner.run(listSpec) {
            vfoxConfigAvailable = true
            let parsed = Self.parseVfoxConfigList(output.stdoutString)
            vfoxProxyEnabled = parsed["proxy.enable"]?.lowercased() == "true"
            if let rawURL = parsed["proxy.url"], !rawURL.isEmpty {
                vfoxProxyURL = rawURL
            }
        }

        let systemProxy = systemProxyProvider()
        let warnings = detectSystemOverrideWarnings()
        let systemEnvTakesPriority = isSystemEnvPriorityEnabled(warnings: warnings)

        let storedMode: ProxyMode? =
            if let stateStore {
                try stateStore.preference(for: .proxyMode, as: ProxyMode.self)
            } else {
                nil
            }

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
            effectiveConfig = Self.proxyConfig(fromSystemSettings: systemProxy)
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

        return ProxySyncSnapshot(
            mode: resolvedMode,
            effectiveConfig: effectiveConfig,
            brewEnvConfig: brewEnvConfig,
            vfoxProxyEnabled: vfoxProxyEnabled,
            vfoxProxyURL: vfoxProxyURL,
            vfoxConfigAvailable: vfoxConfigAvailable,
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

    /// Computes the subprocess environment dictionary (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`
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

    /// Synchronously resolves the current effective `ProxyConfig` (suitable for `EphemeralHTTPFetcher.defaultProxyProvider`).
    public func currentEffectiveProxyConfig() throws(RackError) -> ProxyConfig {
        let mode = try stateStore?.proxyMode() ?? .disabled
        switch mode {
        case .disabled:
            return ProxyConfig(mode: .disabled)
        case .system:
            return Self.proxyConfig(fromSystemSettings: systemProxyProvider())
        case .manual:
            return try BrewEnvPatcher.readProxyConfig(from: paths.authoritativeBrewEnvURL)
        }
    }

    // MARK: - Applying Proxy Configuration

    /// Applies `config` according to CmdRack's unified proxy contract:
    /// - `.disabled`: strips proxy keys from `brew.env` and unsets `vfox` proxy keys.
    /// - `.system`: computes runtime subprocess ENV from macOS system proxy without persisting to `brew.env` or `vfox`.
    /// - `.manual`: validates schemes FIRST (blocking `socks5://` / `socks5h://` / `socks://` for `vfox` before
    ///   mutating either file), patches `brew.env` (`0o600` + backup), configures `vfox`, tightens
    ///   `$HOME/.vfox/config.yaml` to `0o600` whenever credentials are present, updates `StateStore`,
    ///   and publishes `.proxyConfigChanged`.
    @discardableResult
    public func apply(
        _ config: ProxyConfig,
        syncVfox: Bool = true
    ) async throws(RackError) -> ProxyApplyResult {
        let now = nowProvider()
        let warnings = detectSystemOverrideWarnings()

        switch config.mode {
        case .disabled:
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

            if syncVfox {
                try await unsetVfoxProxy()
            }

            try stateStore?.setProxyMode(.disabled, updatedAt: now)
            await eventBus?.publish(.proxyConfigChanged(mode: .disabled, timestamp: now))

            return ProxyApplyResult(
                mode: .disabled,
                appliedConfig: ProxyConfig(mode: .disabled),
                runtimeEnvironment: [:],
                brewEnvBackupURL: patchResult.backupURL,
                vfoxConfigPermissionsTightened: false,
                systemOverrideWarnings: warnings
            )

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
                brewEnvBackupURL: nil,
                vfoxConfigPermissionsTightened: false,
                systemOverrideWarnings: warnings
            )

        case .manual:
            // Validate and normalize ALL manual proxy URLs BEFORE mutating either `brew.env` or `vfox`.
            let normalizedHTTP = try validateAndNormalizeManualURL(config.httpProxy)
            let normalizedHTTPS = try validateAndNormalizeManualURL(config.httpsProxy)
            let normalizedAll = try validateAndNormalizeManualURL(config.allProxy)
            let normalizedNoProxy = normalizeNoProxy(config.noProxy)

            let appliedConfig = ProxyConfig(
                mode: .manual,
                httpProxy: normalizedHTTP,
                httpsProxy: normalizedHTTPS,
                allProxy: normalizedAll,
                noProxy: normalizedNoProxy
            )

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

            var tightenedVfoxPermissions = false
            if syncVfox {
                let effectiveVfoxURL = normalizedHTTPS ?? normalizedHTTP ?? normalizedAll
                if let effectiveVfoxURL {
                    try await setVfoxProxy(url: effectiveVfoxURL)
                    if BrewEnvPatcher.containsCredentials(in: effectiveVfoxURL) {
                        try tightenVfoxConfigPermissions()
                        tightenedVfoxPermissions = true
                    }
                } else {
                    try await unsetVfoxProxy()
                }
            }

            try stateStore?.setProxyMode(.manual, updatedAt: now)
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
                brewEnvBackupURL: patchResult.backupURL,
                vfoxConfigPermissionsTightened: tightenedVfoxPermissions,
                systemOverrideWarnings: warnings
            )
        }
    }

    // MARK: - Private Helpers

    private func validateAndNormalizeManualURL(_ rawURL: String?) throws(RackError) -> String? {
        guard let rawURL else { return nil }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let scheme = BrewEnvPatcher.extractScheme(from: trimmed) else {
            throw .networkError(detail: "Manual proxy URL must include an http:// or https:// scheme.")
        }
        guard Self.supportedManualSchemes.contains(scheme) else {
            throw .proxyProtocolUnsupported(scheme: scheme, target: "vfox")
        }

        return try BrewEnvPatcher.normalizeAndEncodeProxyURL(trimmed)
    }

    private func normalizeNoProxy(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let items =
            raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return items.isEmpty ? nil : items.joined(separator: ",")
    }

    private func setVfoxProxy(url: String) async throws(RackError) {
        _ = try await commandRunner.run(
            CommandSpec(
                executablePath: paths.vfoxExecutableURL.path,
                arguments: ["config", "proxy.url", url],
                workingDirectory: paths.homeDirectoryURL.path,
                timeout: Self.vfoxCommandTimeout
            )
        )
        _ = try await commandRunner.run(
            CommandSpec(
                executablePath: paths.vfoxExecutableURL.path,
                arguments: ["config", "proxy.enable", "true"],
                workingDirectory: paths.homeDirectoryURL.path,
                timeout: Self.vfoxCommandTimeout
            )
        )
    }

    private func unsetVfoxProxy() async throws(RackError) {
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

    private func tightenVfoxConfigPermissions() throws(RackError) {
        let configPath = paths.vfoxConfigFileURL.path
        let status = UnsafeDarwinBridge.inspectPath(configPath)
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
