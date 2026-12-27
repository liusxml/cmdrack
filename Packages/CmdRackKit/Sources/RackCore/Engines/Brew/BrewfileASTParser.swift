import Foundation

public enum BrewfileDirectiveKind: String, Codable, Sendable, Equatable {
    case tap
    case caskArgs = "cask_args"
    case brew
    case cask
}

public indirect enum BrewfileLiteralValue: Codable, Sendable, Equatable {
    case string(String)
    case symbol(String)
    case bool(Bool)
    case int(Int)
    case array([BrewfileLiteralValue])
    case hash([String: BrewfileLiteralValue])
}

public struct BrewfileEntry: Codable, Sendable, Equatable {
    public let kind: BrewfileDirectiveKind
    public let name: String
    public let options: [String: BrewfileLiteralValue]
    public let lineNumber: Int

    public init(
        kind: BrewfileDirectiveKind, name: String,
        options: [String: BrewfileLiteralValue] = [:], lineNumber: Int
    ) {
        (self.kind, self.name, self.options, self.lineNumber) = (kind, name, options, lineNumber)
    }
}

public struct BrewfileStrippedExtension: Codable, Sendable, Equatable {
    public let kind: String
    public let lineNumber: Int
    public let rawLine: String

    public init(kind: String, lineNumber: Int, rawLine: String) {
        (self.kind, self.lineNumber, self.rawLine) = (kind, lineNumber, rawLine)
    }
}

public struct BrewfileSecurityRejection: Codable, Sendable, Equatable {
    public let reason: String
    public let lineNumber: Int
    public let snippet: String

    public init(reason: String, lineNumber: Int, snippet: String) {
        (self.reason, self.lineNumber, self.snippet) = (reason, lineNumber, snippet)
    }
}

public struct BrewfileParseResult: Codable, Sendable, Equatable {
    public let entries: [BrewfileEntry]
    public let strippedExtensions: [BrewfileStrippedExtension]
    public let rejections: [BrewfileSecurityRejection]
    public var isSafe: Bool { rejections.isEmpty }

    public init(
        entries: [BrewfileEntry],
        strippedExtensions: [BrewfileStrippedExtension],
        rejections: [BrewfileSecurityRejection]
    ) {
        (self.entries, self.strippedExtensions, self.rejections) = (entries, strippedExtensions, rejections)
    }
}

/// Pure-Swift strict lexical Brewfile AST parser (zero Ruby subprocesses, zero `brew bundle list`).
///
/// Accepts ONLY literal `tap`, `cask_args`, `brew`, and `cask` declarations with literal arguments.
/// Strips all 10 non-Brew extensions and hard-rejects dynamic Ruby (`#{}`, backticks, `%x`, `;`,
/// `do/end`, `{}` blocks, arbitrary method calls such as `system`/`exec`/`eval`/`ENV[...]`).
public enum BrewfileASTParser: Sendable {
    public static let strippedExtensionNames: Set<String> = [
        "mas", "whalebrew", "vscode", "go", "cargo", "uv", "flatpak", "krew", "npm", "gem",
    ]

    private static let blockKeywords: Set<String> = [
        "do", "end", "if", "unless", "else", "elsif", "while", "until", "for", "begin", "rescue",
        "ensure", "def", "class", "module", "case", "when", "require", "require_relative", "load",
    ]

    private enum Token: Equatable {
        case ident(String)
        case string(String)
        case symbol(String)
        case int(Int)
        case bool(Bool)
        case comma, colon, fatArrow, lParen, rParen, lBracket, rBracket
    }

    private static let punctuationTokens: [Character: Token] = [
        ",": .comma, "(": .lParen, ")": .rParen, "[": .lBracket, "]": .rBracket,
    ]
    private static let forbiddenChars: Set<Character> = [
        ";", "`", "{", "}", "$", "@", ".", "+", "|", "&", "!", "?", "%",
    ]

    private static let allowedOptionKeysByDirective: [BrewfileDirectiveKind: Set<String>] = [
        .brew: ["link", "restart_service", "start_service", "conflicts_with", "pin", "args"],
        .cask: ["greedy", "pin", "args"],
        .caskArgs: ["appdir", "require_sha", "fontdir", "language"],
        .tap: [],
    ]

    private struct ParseFailure: Error { let reason: String }

    public static func rubySingleQuoted(_ value: String) -> String {
        let filteredScalars = value.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20 && v != 0x7F && v != 0x2028 && v != 0x2029
        }
        let cleaned = String(String.UnicodeScalarView(filteredScalars))
        let escaped = cleaned.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    static func isSafeOptionKey(_ key: String) -> Bool {
        guard let first = key.utf8.first, isASCIIIdentStart(first) else { return false }
        return key.utf8.dropFirst().allSatisfy(isASCIIIdentContinue)
    }

    public static func parse(_ content: String) -> BrewfileParseResult {
        var entries: [BrewfileEntry] = []
        var stripped: [BrewfileStrippedExtension] = []
        var rejections: [BrewfileSecurityRejection] = []
        var rejectedBlockDepth = 0
        let blockOpeners: Set<String> = [
            "do", "if", "unless", "while", "until", "for", "begin", "def", "class", "module", "case",
        ]

        for (index, rawSub) in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated()
        {
            let lineNo = index + 1
            let trimmed = String(rawSub).trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let snippet = CredentialRedactor.sanitizeUntrustedText(trimmed, maxLength: 120)

            let tokens: [Token]
            do throws(ParseFailure) {
                tokens = try tokenizeLine(trimmed)
            } catch {
                rejections.append(BrewfileSecurityRejection(reason: error.reason, lineNumber: lineNo, snippet: snippet))
                continue
            }
            guard !tokens.isEmpty else { continue }
            if rejectedBlockDepth > 0 {
                if tokens.contains(.ident("end")) {
                    rejectedBlockDepth -= 1
                } else if tokens.contains(where: {
                    if case let .ident(id) = $0 { blockOpeners.contains(id) } else { false }
                }) {
                    rejectedBlockDepth += 1
                }
                rejections.append(
                    BrewfileSecurityRejection(
                        reason: "Statement inside forbidden Ruby block.", lineNumber: lineNo, snippet: snippet))
                continue
            }
            guard case let .ident(head) = tokens[0] else {
                rejections.append(
                    BrewfileSecurityRejection(
                        reason: "Expected literal Brewfile directive.", lineNumber: lineNo, snippet: snippet))
                continue
            }
            if blockKeywords.contains(head) || tokens.contains(where: { $0 == .ident("do") }) {
                if blockOpeners.contains(head) || tokens.contains(where: { $0 == .ident("do") }) {
                    rejectedBlockDepth += 1
                }
                rejections.append(
                    BrewfileSecurityRejection(
                        reason: "Forbidden Ruby keyword '\(head)'.", lineNumber: lineNo, snippet: snippet))
                continue
            }
            if strippedExtensionNames.contains(head) {
                if let bad = findDynamicTokenRejection(in: tokens) {
                    rejections.append(BrewfileSecurityRejection(reason: bad, lineNumber: lineNo, snippet: snippet))
                } else {
                    stripped.append(BrewfileStrippedExtension(kind: head, lineNumber: lineNo, rawLine: snippet))
                }
                continue
            }
            guard let directive = BrewfileDirectiveKind(rawValue: head) else {
                rejections.append(
                    BrewfileSecurityRejection(
                        reason: "Forbidden or unsupported directive '\(head)'.", lineNumber: lineNo, snippet: snippet))
                continue
            }
            do throws(ParseFailure) {
                entries.append(try parseDirective(directive, tokens: Array(tokens.dropFirst()), lineNumber: lineNo))
            } catch {
                rejections.append(BrewfileSecurityRejection(reason: error.reason, lineNumber: lineNo, snippet: snippet))
            }
        }
        return BrewfileParseResult(entries: entries, strippedExtensions: stripped, rejections: rejections)
    }

    private static func tokenizeLine(_ line: String) throws(ParseFailure) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }
            if ch == "#" { break }
            if forbiddenChars.contains(ch) {
                throw ParseFailure(reason: "Forbidden dynamic Ruby syntax '\(ch)'.")
            }
            if ch == "=" {
                guard i + 1 < chars.count && chars[i + 1] == ">" else {
                    throw ParseFailure(reason: "Assignment '=' is forbidden.")
                }
                tokens.append(.fatArrow)
                i += 2
                continue
            }
            if let punct = punctuationTokens[ch] {
                tokens.append(punct)
                i += 1
                continue
            }
            if ch == ":" {
                if i + 1 < chars.count, isIdentStart(chars[i + 1]) {
                    let (sym, next) = readIdent(chars, from: i + 1)
                    tokens.append(.symbol(sym))
                    i = next
                } else {
                    tokens.append(.colon)
                    i += 1
                }
            } else if ch == "'" || ch == "\"" {
                let (str, next) = try readQuoted(chars, from: i + 1, delimiter: ch)
                tokens.append(.string(str))
                i = next
            } else if let ascii = ch.asciiValue, (0x30...0x39).contains(ascii) {
                var end = i
                while end < chars.count, let d = chars[end].asciiValue, (0x30...0x39).contains(d) { end += 1 }
                guard let value = Int(String(chars[i..<end])) else {
                    throw ParseFailure(reason: "Invalid integer literal.")
                }
                tokens.append(.int(value))
                i = end
            } else if isIdentStart(ch) {
                let (id, next) = readIdent(chars, from: i)
                tokens.append(id == "true" ? .bool(true) : (id == "false" ? .bool(false) : .ident(id)))
                i = next
            } else {
                throw ParseFailure(reason: "Unexpected character '\(ch)'.")
            }
        }
        return tokens
    }

    private static func readQuoted(
        _ chars: [Character], from start: Int, delimiter: Character
    ) throws(ParseFailure) -> (String, Int) {
        var result = ""
        var i = start
        while i < chars.count {
            let ch = chars[i]
            if delimiter == "\"", ch == "#", i + 1 < chars.count, chars[i + 1] == "{" {
                throw ParseFailure(reason: "Ruby string interpolation '#{...}' is forbidden.")
            }
            if ch == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                if next == delimiter || next == "\\" || (delimiter == "\"" && next == "#") {
                    result.append(next)
                    i += 2
                    continue
                }
                if delimiter == "\"" { throw ParseFailure(reason: "Unsupported escape sequence '\\\(next)'.") }
            }
            if ch == delimiter { return (result, i + 1) }
            if ch == "\n" || ch == "\r" || ch == "\0" { throw ParseFailure(reason: "Control byte in string literal.") }
            result.append(ch)
            i += 1
        }
        throw ParseFailure(reason: "Unterminated string literal.")
    }

    private static func readIdent(_ chars: [Character], from start: Int) -> (String, Int) {
        var i = start
        while i < chars.count, let ascii = chars[i].asciiValue, isASCIIIdentContinue(ascii) { i += 1 }
        return (String(chars[start..<i]), i)
    }

    private static func isIdentStart(_ ch: Character) -> Bool {
        ch.asciiValue.map(isASCIIIdentStart) ?? false
    }

    private static func isASCIIIdentStart(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || byte == 0x5F
    }

    private static func isASCIIIdentContinue(_ byte: UInt8) -> Bool {
        isASCIIIdentStart(byte) || (0x30...0x39).contains(byte)
    }

    private static func findDynamicTokenRejection(in tokens: [Token]) -> String? {
        for (i, tok) in tokens.dropFirst().enumerated() {
            guard case let .ident(id) = tok else { continue }
            if blockKeywords.contains(id) {
                return "Forbidden Ruby keyword '\(id)' on stripped extension line."
            }
            let nextIsColon = i + 2 < tokens.count && tokens[i + 2] == .colon
            if !nextIsColon {
                return "Forbidden dynamic identifier '\(id)' on stripped extension line."
            }
        }
        return nil
    }

    private static func parseDirective(
        _ kind: BrewfileDirectiveKind, tokens: [Token], lineNumber: Int
    ) throws(ParseFailure) -> BrewfileEntry {
        var idx = 0
        var hasParen = false
        if idx < tokens.count && tokens[idx] == .lParen {
            hasParen = true
            idx += 1
        }
        var name = ""
        if kind != .caskArgs {
            guard idx < tokens.count, case let .string(rawName) = tokens[idx] else {
                throw ParseFailure(reason: "Directive '\(kind.rawValue)' requires a literal string target.")
            }
            guard isSafeDirectiveTarget(rawName, kind: kind) else {
                throw ParseFailure(reason: "Unsafe or invalid target name '\(rawName)'.")
            }
            name = rawName
            idx += 1
            if idx < tokens.count && tokens[idx] == .comma { idx += 1 }
        }
        var options: [String: BrewfileLiteralValue] = [:]
        while idx < tokens.count {
            if tokens[idx] == .rParen {
                guard hasParen else { throw ParseFailure(reason: "Unexpected ')'.") }
                hasParen = false
                idx += 1
                break
            }
            let key: String
            if case let .ident(id) = tokens[idx], idx + 1 < tokens.count, tokens[idx + 1] == .colon {
                (key, idx) = (id, idx + 2)
            } else if case let .symbol(sym) = tokens[idx], idx + 1 < tokens.count, tokens[idx + 1] == .fatArrow {
                (key, idx) = (sym, idx + 2)
            } else if case let .string(sKey) = tokens[idx], idx + 1 < tokens.count, tokens[idx + 1] == .fatArrow {
                (key, idx) = (sKey, idx + 2)
            } else if kind == .tap, options["remote_url"] == nil, case let .string(url) = tokens[idx] {
                guard isSafeTapRemoteURL(url) else {
                    throw ParseFailure(reason: "Unsupported tap remote URL scheme (only https:// allowed).")
                }
                options["remote_url"] = .string(url)
                idx += 1
                if idx < tokens.count && tokens[idx] == .comma { idx += 1 }
                continue
            } else {
                throw ParseFailure(reason: "Unexpected token in '\(kind.rawValue)' arguments.")
            }
            let allowedKeys = allowedOptionKeysByDirective[kind] ?? []
            guard isSafeOptionKey(key), !blockKeywords.contains(key), allowedKeys.contains(key) else {
                throw ParseFailure(reason: "Unsafe or disallowed option key '\(key)' for '\(kind.rawValue)'.")
            }
            options[key] = try parseValue(tokens, index: &idx)
            if idx < tokens.count && tokens[idx] == .comma { idx += 1 }
        }
        guard !hasParen, idx == tokens.count else {
            throw ParseFailure(reason: hasParen ? "Unclosed '('." : "Trailing tokens after directive.")
        }
        return BrewfileEntry(kind: kind, name: name, options: options, lineNumber: lineNumber)
    }

    private static func parseValue(_ tokens: [Token], index: inout Int) throws(ParseFailure) -> BrewfileLiteralValue {
        guard index < tokens.count else { throw ParseFailure(reason: "Expected literal value.") }
        switch tokens[index] {
        case let .string(s):
            index += 1
            return .string(s)
        case let .symbol(s):
            index += 1
            return .symbol(s)
        case let .bool(b):
            index += 1
            return .bool(b)
        case let .int(n):
            index += 1
            return .int(n)
        case .lBracket:
            index += 1
            var items: [BrewfileLiteralValue] = []
            while index < tokens.count && tokens[index] != .rBracket {
                items.append(try parseValue(tokens, index: &index))
                if index < tokens.count && tokens[index] == .comma { index += 1 }
            }
            guard index < tokens.count, tokens[index] == .rBracket else {
                throw ParseFailure(reason: "Unclosed '[' in array literal.")
            }
            index += 1
            return .array(items)
        default:
            throw ParseFailure(reason: "Expected literal value (no expressions or method calls).")
        }
    }

    static func isSafeTapRemoteURL(_ raw: String) -> Bool {
        guard raw.hasPrefix("https://"), !raw.contains("\0"), !raw.contains("\n"), !raw.contains("\r"),
            let parsed = URL(string: raw), parsed.scheme?.lowercased() == "https",
            let host = parsed.host, !host.isEmpty
        else { return false }
        return true
    }

    private static func isSafeDirectiveTarget(_ name: String, kind: BrewfileDirectiveKind) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"), !trimmed.contains(".."), !trimmed.contains("\0"),
            !trimmed.contains("\n"), !trimmed.contains("\r")
        else { return false }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        return (kind == .tap ? parts.count == 2 : (1...3).contains(parts.count))
            && parts.allSatisfy { PlanOperation.isValidTarget(String($0)) }
    }
}
