import Foundation

extension ShellConfigStore {
    // MARK: - 2. Validation & POSIX Quoting Helpers

    /// Validates a POSIX shell environment variable identifier (`^[A-Za-z_][A-Za-z0-9_]*$`)
    /// and rejects protected overrides (`PATH`, `HOME`, `SHELL`).
    public static func validateEnvVarName(_ name: String) throws(RackError) {
        guard isValidPOSIXIdentifier(name) else {
            throw .invalidEnvVarName(name: name)
        }
        if forbiddenEnvVarNames.contains(name) {
            throw .forbiddenEnvVarOverwrite(name: name)
        }
    }

    public static func isValidPOSIXIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let validFirst =
            (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard validFirst else { return false }

        for scalar in name.unicodeScalars.dropFirst() {
            let val = scalar.value
            let isValidChar =
                (val >= 0x41 && val <= 0x5A)
                || (val >= 0x61 && val <= 0x7A)
                || (val >= 0x30 && val <= 0x39)
                || scalar == "_"
            if !isValidChar {
                return false
            }
        }
        return true
    }

    public static func isValidZshAliasOrFunctionName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        let validFirst =
            (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard validFirst, name.count <= 64 else { return false }

        for scalar in name.unicodeScalars.dropFirst() {
            let val = scalar.value
            let isValidChar =
                (val >= 0x41 && val <= 0x5A)
                || (val >= 0x61 && val <= 0x7A)
                || (val >= 0x30 && val <= 0x39)
                || scalar == "_"
                || scalar == "-"
                || scalar == "."
            if !isValidChar {
                return false
            }
        }
        return true
    }

    /// Escapes an arbitrary string using POSIX single-quoting (`'` -> `'\''`).
    public static func posixSingleQuoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    internal static func escapeDoubleQuoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }

    // MARK: - Fenced Block Manipulation (Line-Anchored, CRLF-Preserving)

    internal struct ManagedFenceMatch {
        let range: Range<String.Index>
        let startLineNumber: Int
        let body: String
    }

    internal static func applyManagedFence(to original: String) throws(RackError) -> String {
        if let match = try locateManagedFence(in: original) {
            var updated = original
            updated.replaceSubrange(match.range, with: managedFencedBlock)
            return ensureTrailingNewline(updated)
        }

        if original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return managedFencedBlock + "\n"
        }

        let withLineBreak = original.unicodeScalars.last == "\n" ? original : original + "\n"
        let hasBlankSeparator =
            Self.utf8HasSuffix(withLineBreak, "\r\n\r\n")
            || Self.utf8HasSuffix(withLineBreak, "\r\n\n")
            || Self.utf8HasSuffix(withLineBreak, "\n\r\n")
            || Self.utf8HasSuffix(withLineBreak, "\n\n")
        let separator = hasBlankSeparator ? "" : "\n"
        return withLineBreak + separator + managedFencedBlock + "\n"
    }

    internal static func removeManagedFence(from original: String) throws(RackError) -> String {
        guard let match = try locateManagedFence(in: original) else {
            return original
        }

        var prefixScalars = Substring(original[..<match.range.lowerBound]).unicodeScalars
        var suffixScalars = Substring(original[match.range.upperBound...]).unicodeScalars

        // Strip the single line break belonging to the closing fence line itself (using scalars so `\r\n` is 2 scalars).
        if suffixScalars.starts(with: "\r\n".unicodeScalars) {
            suffixScalars = suffixScalars.dropFirst(2)
        } else if suffixScalars.first == "\n" {
            suffixScalars = suffixScalars.dropFirst(1)
        }

        // Remove at most one separator blank line directly before the removed fence without altering CRLF lines.
        let prefixText = String(prefixScalars)
        if Self.utf8HasSuffix(prefixText, "\r\n\r\n") || Self.utf8HasSuffix(prefixText, "\n\r\n") {
            prefixScalars = prefixScalars.dropLast(2)
        } else if Self.utf8HasSuffix(prefixText, "\r\n\n") || Self.utf8HasSuffix(prefixText, "\n\n") {
            prefixScalars = prefixScalars.dropLast(1)
        }

        let combined = String(prefixScalars) + String(suffixScalars)
        if combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ""
        }
        return combined
    }

    /// Locates the CmdRack managed fence strictly on standalone complete lines (allowing optional `\r`),
    /// rejecting ambiguous or malformed marker pairs (end before begin, duplicate begins/ends, unclosed begin).
    internal static func locateManagedFence(in text: String) throws(RackError) -> ManagedFenceMatch? {
        var foundStart: (lowerBound: String.Index, lineNumber: Int)?
        var foundMatch: ManagedFenceMatch?

        let scalars = text.unicodeScalars
        var lineStart = scalars.startIndex
        var lineNumber = 0

        while lineStart < scalars.endIndex {
            lineNumber += 1
            let lineEnd: String.Index
            let nextLineStart: String.Index
            if let newlineIdx = scalars[lineStart...].firstIndex(of: "\n") {
                lineEnd = newlineIdx
                nextLineStart = scalars.index(after: newlineIdx)
            } else {
                lineEnd = scalars.endIndex
                nextLineStart = scalars.endIndex
            }

            var contentEnd = lineEnd
            if contentEnd > lineStart, scalars[scalars.index(before: contentEnd)] == "\r" {
                contentEnd = scalars.index(before: contentEnd)
            }

            let lineContent = String(scalars[lineStart..<contentEnd])
            if lineContent == fenceStartMarker {
                if foundStart != nil || foundMatch != nil {
                    throw .shellSyntaxInvalid(
                        stderr: "Duplicate CmdRack managed fence opening marker in target .zshrc.")
                }
                foundStart = (lineStart, lineNumber)
            } else if lineContent == fenceEndMarker {
                guard let start = foundStart else {
                    throw .shellSyntaxInvalid(
                        stderr: "Unexpected closing CmdRack fence marker without matching opening marker."
                    )
                }
                let body = String(scalars[start.lowerBound..<contentEnd])
                foundMatch = ManagedFenceMatch(
                    range: start.lowerBound..<contentEnd,
                    startLineNumber: start.lineNumber,
                    body: body
                )
                foundStart = nil
            }

            lineStart = nextLineStart
        }

        if foundStart != nil {
            throw .shellSyntaxInvalid(stderr: "Unclosed CmdRack managed fence marker in target .zshrc.")
        }

        return foundMatch
    }

    internal static func utf8HasSuffix(_ text: String, _ suffix: String) -> Bool {
        let textBytes = text.utf8
        let suffixBytes = suffix.utf8
        guard textBytes.count >= suffixBytes.count else { return false }
        return textBytes.suffix(suffixBytes.count).elementsEqual(suffixBytes)
    }

    internal static func fenceSourcesManagedShell(_ fenceBody: String) -> Bool {
        for rawLine in splitLinesPreservingEmpty(fenceBody) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            let code = stripInlineComment(trimmed)
            if (code.contains("source ") || code.contains(". ")) && code.contains("cmdrack/shell.zsh") {
                return true
            }
        }
        return false
    }

    internal static func ensureTrailingNewline(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        return text.unicodeScalars.last == "\n" ? text : text + "\n"
    }
}
