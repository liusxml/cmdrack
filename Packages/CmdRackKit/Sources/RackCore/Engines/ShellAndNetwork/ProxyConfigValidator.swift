import Foundation

extension BrewEnvPatcher {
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

    internal static func containsAuthorityDelimiter(_ host: String) -> Bool {
        host.unicodeScalars.contains { scalar in
            scalar == "@" || scalar == "/" || scalar == "?" || scalar == "#" || scalar == "\\"
        }
    }

    internal static func reconstructNormalizedURL(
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

    internal static func sanitizeSingleLineValue(_ value: String) -> String {
        let stripped = String(
            String.UnicodeScalarView(
                value.unicodeScalars.filter { scalar in
                    scalar.value != 0x0A && scalar.value != 0x0D && scalar.value != 0x00
                }
            )
        )
        return stripped.trimmingCharacters(in: .whitespaces)
    }

    internal static func nonEmptyValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    internal static func orderedAppendKeys(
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

    internal static func encodeRawUserInfo(_ rawUserInfo: String) -> String {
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

    internal static func percentEncodeUserInfoComponent(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: userInfoAllowedCharacters) ?? component
    }

    internal static func isValidHostAndRest(_ hostAndRest: String, scheme: String) -> Bool {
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

}
