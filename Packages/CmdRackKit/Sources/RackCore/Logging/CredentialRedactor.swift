/// Stateless credential redaction and untrusted text sanitization utilities.
public enum CredentialRedactor: Sendable {
    /// Masks embedded URL credentials (`scheme://user:pass@host` and user-only `scheme://token@host`),
    /// sensitive Homebrew/GitHub environment variable assignments (including quoted, YAML-escaped, and
    /// JSON forms), `Authorization: Bearer` headers, and GitHub personal/app token prefixes.
    public static func redact(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        var result = text

        // 1a. Mask `scheme://user:pass@host` authority credentials without crossing `/`, `?`, `#`, or whitespace.
        result = result.replacing(
            #/([A-Za-z][A-Za-z0-9+.-]*://)([^/\s:@?#]+):([^/\s?#]*)@/#
        ) { match in
            "\(match.output.1)***:***@"
        }

        // 1b. Mask user-only `scheme://token@host` authority credentials while keeping host & port visible.
        result = result.replacing(
            #/([A-Za-z][A-Za-z0-9+.-]*://)([^/\s:@?#]+)@/#
        ) { match in
            "\(match.output.1)***@"
        }

        // 2. Mask double-quoted values for protected Homebrew/GitHub token env vars (shell/env/JSON/YAML).
        result = result.replacing(
            #/((?:["'])?\b(?:HOMEBREW_GITHUB_API_TOKEN|HOMEBREW_DOCKER_REGISTRY_TOKEN|HOMEBREW_GITHUB_PACKAGES_TOKEN|GITHUB_TOKEN)(?:["'])?[ \t]*[=:][ \t]*")(?:[^"\\\r\n]|\\.)+(")/#
        ) { match in
            "\(match.output.1)[REDACTED]\(match.output.2)"
        }

        // 3. Mask single-quoted values for protected Homebrew/GitHub token env vars (supports YAML `''` escapes).
        result = result.replacing(
            #/((?:["'])?\b(?:HOMEBREW_GITHUB_API_TOKEN|HOMEBREW_DOCKER_REGISTRY_TOKEN|HOMEBREW_GITHUB_PACKAGES_TOKEN|GITHUB_TOKEN)(?:["'])?[ \t]*[=:][ \t]*')(?:[^'\r\n]|'')+(')/#
        ) { match in
            "\(match.output.1)[REDACTED]\(match.output.2)"
        }

        // 4. Mask unquoted values for protected Homebrew/GitHub token env vars (idempotent against `[REDACTED]`).
        result = result.replacing(
            #/((?:["'])?\b(?:HOMEBREW_GITHUB_API_TOKEN|HOMEBREW_DOCKER_REGISTRY_TOKEN|HOMEBREW_GITHUB_PACKAGES_TOKEN|GITHUB_TOKEN)(?:["'])?[ \t]*[=:][ \t]*)(?!\[REDACTED\])(?!["'\r\n])[^\s"',;}\]]+/#
        ) { match in
            "\(match.output.1)[REDACTED]"
        }

        // 5. Mask `Authorization: Bearer <token>` in HTTP headers or JSON objects (case-insensitive, idempotent).
        result = result.replacing(
            #/(?i)((?:["'])?\bAuthorization(?:["'])?[ \t]*:[ \t]*(?:["'])?Bearer[ \t]+)(?!\[REDACTED\])[^\s"',;}\]]+/#
        ) { match in
            "\(match.output.1)[REDACTED]"
        }

        // 6. Mask GitHub classic, OAuth, app, refresh, and fine-grained PAT token prefixes.
        result = result.replacing(
            #/\b(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+)/#
        ) { _ in
            "[REDACTED]"
        }

        return result
    }

    /// Strips 7-bit and 8-bit C1 ANSI CSI/OSC escape sequences, C0/C1 control characters, and
    /// Unicode bidirectional override/isolate/mark codepoints, collapses whitespace control runs,
    /// and truncates safely on `Character` boundaries (appending `…` when truncated).
    public static func sanitizeUntrustedText(_ text: String, maxLength: Int = 200) -> String {
        guard maxLength > 0, !text.isEmpty else { return "" }

        let strippedANSI = stripANSISequences(text)

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(strippedANSI.unicodeScalars.count)
        var pendingSpace = false

        for scalar in strippedANSI.unicodeScalars {
            let value = scalar.value
            if isCollapsibleWhitespace(value) {
                pendingSpace = true
                continue
            }
            if isForbiddenControlOrBidi(value) {
                continue
            }
            if pendingSpace, !scalars.isEmpty {
                scalars.append(" ")
            }
            pendingSpace = false
            scalars.append(scalar)
        }

        let cleaned = String(scalars)
        guard cleaned.count > maxLength else { return cleaned }
        guard maxLength > 1 else { return "…" }

        let prefix = String(cleaned.prefix(maxLength - 1))
        return "\(prefix)…"
    }

    /// Strips ANSI CSI/OSC sequences and non-newline control/bidi characters FIRST (so ANSI codes
    /// cannot break redaction boundaries while newlines still delimit env lines), then applies
    /// `redact(_:)`, then collapses whitespace and truncates cleanly to `maxLength`.
    public static func sanitizeAndRedact(_ text: String, maxLength: Int = 200) -> String {
        guard maxLength > 0, !text.isEmpty else { return "" }
        let controlStripped = stripANSIAndNonNewlineControls(text)
        let redacted = redact(controlStripped)
        return sanitizeUntrustedText(redacted, maxLength: maxLength)
    }

    // MARK: - Internal / Private Helpers

    /// Strips 7-bit (`ESC [` / `ESC ]`) and 8-bit C1 (`0x9B` / `0x9D`) ANSI sequences and non-whitespace
    /// control/bidi scalars while preserving `\n`/`\r`/`\t`/spaces so downstream line-oriented redaction stays accurate.
    internal static func stripANSIAndNonNewlineControls(_ text: String) -> String {
        let strippedANSI = stripANSISequences(text)
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(strippedANSI.unicodeScalars.count)
        for scalar in strippedANSI.unicodeScalars {
            let value = scalar.value
            if isCollapsibleWhitespace(value) || !isForbiddenControlOrBidi(value) {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static func stripANSISequences(_ text: String) -> String {
        text
            .replacing(#/(?:\u{1B}\]|\u{9D})[^\u{07}\u{1B}\u{9C}]*(?:\u{07}|\u{1B}\\|\u{9C})/#, with: "")
            .replacing(#/(?:\u{1B}\[|\u{9B})[0-?]*[ -/]*[@-~]/#, with: "")
    }

    private static func isCollapsibleWhitespace(_ value: UInt32) -> Bool {
        switch value {
        case 0x09...0x0D, 0x20, 0x85:
            true
        default:
            false
        }
    }

    private static func isForbiddenControlOrBidi(_ value: UInt32) -> Bool {
        switch value {
        case 0x00...0x1F,
            0x7F...0x9F,
            0x200E,
            0x200F,
            0x202A...0x202E,
            0x2066...0x2069:
            true
        default:
            false
        }
    }
}
