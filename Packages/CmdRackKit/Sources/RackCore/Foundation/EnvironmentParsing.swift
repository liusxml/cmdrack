public import Foundation

/// Pure environment, proxy-key, and `vfox` `config.yaml` parsing helpers shared across layers
/// without introducing upward dependencies from `Execution/` into `Engines/`.
public enum EnvironmentParsing: Sendable {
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

    /// Parses valid `KEY=VALUE` assignments from `brew.env` content, ignoring comments and blank lines.
    /// When a key appears multiple times, the last assignment wins (matching shell `export` semantics).
    public static func parseBrewEnv(content: String) -> [String: String] {
        var entries: [String: String] = [:]
        for line in splitLines(content) {
            if let (key, value) = parseAssignmentLine(line) {
                entries[key] = value
            }
        }
        return entries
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

    /// Pure-Swift read of `storage.sdkPath` from `$HOME/.vfox/config.yaml` (no YAML library, ignores symlinks).
    public static func readVfoxConfiguredSDKPath(from configURL: URL) -> String? {
        let status = UnsafeDarwinBridge.inspectPath(configURL.path)
        guard status.exists, !status.isSymlink, let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            return nil
        }
        return parseVfoxSDKPath(fromConfigYAML: text)
    }

    /// Pure-Swift extraction of `storage.sdkPath` from `config.yaml` text (no YAML library).
    public static func parseVfoxSDKPath(fromConfigYAML text: String) -> String? {
        var inStorage = false
        var storageIndent = -1
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let lineStr = String(rawLine)
            let stripped = stripInlineComment(lineStr)
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let indent = lineStr.prefix(while: { $0 == " " || $0 == "\t" }).count

            if !inStorage {
                if trimmed == "storage:" {
                    inStorage = true
                    storageIndent = indent
                }
                continue
            }
            if indent <= storageIndent {
                inStorage = trimmed == "storage:"
                storageIndent = inStorage ? indent : -1
                continue
            }
            if trimmed.hasPrefix("sdkPath:") {
                let rawVal = String(trimmed.dropFirst("sdkPath:".count)).trimmingCharacters(in: .whitespaces)
                let unquoted = unquoteScalar(rawVal)
                return unquoted.isEmpty ? nil : unquoted
            }
        }
        return nil
    }

    // MARK: - Internal Shared Line & Key Helpers

    internal static func splitLines(_ content: String) -> [String] {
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

    internal static func parseAssignmentLine(_ line: String) -> (String, String)? {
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

    internal static func isValidEnvKey(_ key: String) -> Bool {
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

    internal static func stripInlineComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var result = ""
        for ch in line {
            if ch == "'" && !inDouble { inSingle.toggle() }
            if ch == "\"" && !inSingle { inDouble.toggle() }
            if ch == "#" && !inSingle && !inDouble { break }
            result.append(ch)
        }
        return result
    }

    internal static func unquoteScalar(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2,
            (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
                || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))
        {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }
}
