import Foundation

extension ShellConfigStore {
    // MARK: - Static Zsh Line Parsing & Conflict Detection

    internal struct OrderedInitLocation: Comparable {
        let fileRole: ZshStartupFileRole
        let anchorLine: Int
        let sourcedSubLine: Int
        let isConditionalGuard: Bool

        static func < (lhs: OrderedInitLocation, rhs: OrderedInitLocation) -> Bool {
            if lhs.fileRole != rhs.fileRole {
                return lhs.fileRole < rhs.fileRole
            }
            if lhs.anchorLine != rhs.anchorLine {
                return lhs.anchorLine < rhs.anchorLine
            }
            return lhs.sourcedSubLine < rhs.sourcedSubLine
        }
    }

    internal struct ParsedExportResult {
        let variable: DiscoveredEnvVariable
        let containsCredential: Bool
    }

    internal static func splitLinesPreservingEmpty(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    internal static func stripInlineComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaping = false
        var previousWasWhitespace = true

        for index in line.indices {
            let char = line[index]
            if escaping {
                escaping = false
                previousWasWhitespace = false
                continue
            }
            if !inSingle && char == "\\" {
                escaping = true
                previousWasWhitespace = false
                continue
            }
            if !inDouble && char == "'" {
                inSingle.toggle()
                previousWasWhitespace = false
                continue
            }
            if !inSingle && char == "\"" {
                inDouble.toggle()
                previousWasWhitespace = false
                continue
            }
            if !inSingle && !inDouble && char == "#" && previousWasWhitespace {
                return String(line[..<index]).trimmingCharacters(in: .whitespaces)
            }
            previousWasWhitespace = char.isWhitespace
        }
        return line
    }

    internal static func isPathDefinitionLine(_ code: String) -> Bool {
        code.contains(#/\b(?:export\s+)?PATH\+?=/#) || code.contains(#/\bpath\+?=\(/#)
    }

    internal static func parseExportStatement(
        _ code: String,
        filePath: String,
        fileRole: ZshStartupFileRole,
        lineNumber: Int
    ) -> ParsedExportResult? {
        guard let match = code.firstMatch(of: #/^\s*(?:export|typeset\s+-x)\s+([A-Za-z_][A-Za-z0-9_]*)=(.*)$/#) else {
            return nil
        }
        let name = String(match.output.1)
        let rawValue = String(match.output.2).trimmingCharacters(in: .whitespaces)
        let (rawLiteral, isDynamic) = evaluateStaticShellValue(rawValue)

        let redactedRaw = redactAssignmentValue(name: name, value: rawValue)
        let isSensitiveKey = isSensitiveEnvVarName(name)

        let safeLiteral: String?
        let containsCredential: Bool
        if let rawLiteral {
            let redactedLiteral = redactAssignmentValue(name: name, value: rawLiteral)
            let wasRedacted = redactedLiteral != rawLiteral
            if isSensitiveKey && !rawLiteral.isEmpty {
                safeLiteral = "[REDACTED]"
                containsCredential = true
            } else if wasRedacted {
                safeLiteral = redactedLiteral
                containsCredential = true
            } else {
                safeLiteral = rawLiteral
                containsCredential = isSensitiveKey
            }
        } else {
            safeLiteral = nil
            containsCredential = isSensitiveKey || redactedRaw != rawValue
        }

        let displayRaw =
            if isSensitiveKey && !rawValue.isEmpty && redactedRaw == rawValue {
                "[REDACTED]"
            } else {
                redactedRaw
            }

        let variable = DiscoveredEnvVariable(
            name: name,
            rawValue: displayRaw,
            literalValue: safeLiteral,
            isDynamicExpression: isDynamic,
            filePath: filePath,
            fileRole: fileRole,
            lineNumber: lineNumber
        )
        return ParsedExportResult(variable: variable, containsCredential: containsCredential)
    }

    internal static func redactAssignmentValue(name: String, value: String) -> String {
        guard !value.isEmpty else { return "" }
        let combined = "\(name)=\(value)"
        let redacted = CredentialRedactor.redact(combined)
        let prefix = "\(name)="
        if redacted.hasPrefix(prefix) {
            return String(redacted.dropFirst(prefix.count))
        }
        return CredentialRedactor.redact(value)
    }

    internal static func isSensitiveEnvVarName(_ name: String) -> Bool {
        let upper = name.uppercased()
        let sensitiveSubstrings = ["TOKEN", "SECRET", "PASSWORD", "PASSWD", "API_KEY", "PRIVATE_KEY", "AUTH_KEY"]
        return sensitiveSubstrings.contains { upper.contains($0) }
    }

    internal static func evaluateStaticShellValue(_ rawValue: String) -> (literal: String?, isDynamic: Bool) {
        if rawValue.isEmpty {
            return ("", false)
        }

        if rawValue.count >= 2 && rawValue.hasPrefix("'") && rawValue.hasSuffix("'") {
            let inner = String(rawValue.dropFirst().dropLast())
            return (inner, false)
        }

        if rawValue.count >= 2 && rawValue.hasPrefix("\"") && rawValue.hasSuffix("\"") {
            let inner = String(rawValue.dropFirst().dropLast())
            if containsDynamicExpansion(inner) {
                return (nil, true)
            }
            return (inner, false)
        }

        if containsDynamicExpansion(rawValue) {
            return (nil, true)
        }

        return (rawValue, false)
    }

    internal static func containsDynamicExpansion(_ value: String) -> Bool {
        value.contains("$(") || value.contains("`") || value.contains(#/\$[A-Za-z_{]/#)
    }

    internal static func redactShellPreview(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var result = CredentialRedactor.redact(text)
        result = result.replacing(
            #/(?i)(\b[A-Za-z_][A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|AUTH_KEY)[A-Za-z0-9_]*[ \t]*=[ \t]*")(?:[^"\\\r\n]|\\.)+(")/#
        ) { match in
            "\(match.output.1)[REDACTED]\(match.output.2)"
        }
        result = result.replacing(
            #/(?i)(\b[A-Za-z_][A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|AUTH_KEY)[A-Za-z0-9_]*[ \t]*=[ \t]*')[^'\r\n]+(')/#
        ) { match in
            "\(match.output.1)[REDACTED]\(match.output.2)"
        }
        result = result.replacing(
            #/(?i)(\b[A-Za-z_][A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|API_KEY|PRIVATE_KEY|AUTH_KEY)[A-Za-z0-9_]*[ \t]*=[ \t]*)(?!\[REDACTED\])(?!["'\r\n])[^\s#;]+/#
        ) { match in
            "\(match.output.1)[REDACTED]"
        }
        return result
    }

    internal static func isBrewShellenvLine(_ code: String) -> Bool {
        code.contains(#/\bbrew['"]?\s+shellenv\b/#)
    }

    internal static func isConditionalBrewGuardLine(_ code: String) -> Bool {
        code.contains(#/:\$PATH:/#) || code.contains(#/!=\s*\*":[^"]*\/bin:"\*/#)
    }

    internal static func isVfoxActivateLine(_ code: String) -> Bool {
        code.contains(#/\bvfox\s+activate\s+zsh\b/#)
    }

    internal static func detectConflictingVersionManagers(in code: String) -> [String] {
        let patterns: [(manager: String, regex: Regex<Substring>)] = [
            ("nvm", #/(?:\bNVM_DIR\b|nvm\.sh|\bnvm\s+use\b)/#),
            ("pyenv", #/(?:\bPYENV_ROOT\b|\bpyenv\s+(?:init|virtualenv-init)\b)/#),
            ("conda", #/(?:conda\.sh|\bconda\s+activate\b|__conda_setup|\bconda\s+shell\.zsh\b)/#),
            ("mise", #/(?:\bmise\s+activate\b|\bmise/shims\b)/#),
            ("asdf", #/(?:\bASDF_DIR\b|\bASDF_DATA_DIR\b|asdf\.sh|asdf/shims)/#),
            ("sdkman", #/(?:\bSDKMAN_DIR\b|sdkman-init\.sh)/#),
            ("rbenv", #/(?:\bRBENV_ROOT\b|\brbenv\s+init\b)/#),
            ("jenv", #/(?:\bJENV_ROOT\b|\bjenv\s+init\b)/#),
            ("fnm", #/(?:\bFNM_DIR\b|\bfnm\s+env\b)/#),
            ("volta", #/(?:\bVOLTA_HOME\b|volta/bin)/#),
            ("rosetta_brew", #/(?:/usr/local/bin/brew\b)/#),
        ]

        var matched: [String] = []
        for (manager, regex) in patterns where code.contains(regex) {
            matched.append(manager)
        }
        return matched
    }

    internal static func evaluateInitOrder(
        brewLocations: [OrderedInitLocation],
        vfoxLocations: [OrderedInitLocation]
    ) -> ShellInitOrderStatus {
        guard let firstVfox = vfoxLocations.min() else {
            return brewLocations.isEmpty ? .bothMissing : .missingVfox
        }
        guard !brewLocations.isEmpty else {
            return .missingBrew
        }
        let hasBrewBeforeVfox = brewLocations.contains { $0 < firstVfox }
        let unguardedBrewAfterVfox = brewLocations.contains { brewRef in
            !brewRef.isConditionalGuard && brewRef > firstVfox
        }
        return (hasBrewBeforeVfox && !unguardedBrewAfterVfox) ? .optimal : .outOfOrder
    }

    internal static func buildDiagnosticSummary(
        initOrderStatus: ShellInitOrderStatus,
        conflicts: [ShellVersionManagerConflict],
        dynamicExportNames: [String],
        hasManagedFence: Bool
    ) -> String {
        var parts: [String] = []
        switch initOrderStatus {
        case .optimal:
            parts.append("Init order OK: brew shellenv runs before vfox activate zsh.")
        case .outOfOrder:
            parts.append("Out-of-order init: brew shellenv runs after vfox activate zsh and may shadow vfox shims.")
        case .missingBrew:
            parts.append("Missing brew shellenv in Zsh startup chain.")
        case .missingVfox:
            parts.append("Missing vfox activate zsh in Zsh startup chain.")
        case .bothMissing:
            parts.append("Neither brew shellenv nor vfox activate zsh was found in Zsh startup files.")
        }

        if !conflicts.isEmpty {
            let managers = Array(Set(conflicts.map(\.manager))).sorted().joined(separator: ", ")
            parts.append("Conflicting version managers detected (\(conflicts.count) lines): \(managers).")
        }
        if !dynamicExportNames.isEmpty {
            parts.append("Dynamic exports requiring confirmation: \(dynamicExportNames.joined(separator: ", ")).")
        }
        parts.append(hasManagedFence ? "CmdRack managed fence is active." : "CmdRack managed fence is not installed.")
        return parts.joined(separator: " ")
    }
}
