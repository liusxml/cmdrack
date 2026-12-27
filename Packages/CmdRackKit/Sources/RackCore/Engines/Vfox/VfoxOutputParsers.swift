public import Foundation

extension VfoxService {

    // MARK: - Parsers (Internal for Direct Unit Testing)

    /// Strips ANSI escape sequences and parses `vfox ls` tree output into `[plugin: [versions]]`.
    public static func parseVfoxListOutput(_ raw: String) -> [String: [String]] {
        let cleaned = stripANSI(raw)
        var result: [String: [String]] = [:]
        var currentPlugin: String?

        for rawLine in cleaned.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.lowercased().hasPrefix("all installed sdk") {
                continue
            }

            // Child version line: starts with `│` or leading indentation before `├──`/`└──`
            if rawLine.hasPrefix("│") || rawLine.hasPrefix(" ") || rawLine.hasPrefix("\t") {
                guard let plugin = currentPlugin else { continue }
                let versionToken = cleanVfoxTreeToken(line, stripActiveAnnotation: true)
                if !versionToken.isEmpty {
                    var versions = result[plugin] ?? []
                    if !versions.contains(versionToken) {
                        versions.append(versionToken)
                    }
                    result[plugin] = versions
                }
                continue
            }

            // Top-level plugin line: `├─┬nodejs` or `└──rust`
            if line.contains("├") || line.contains("└") || line.contains("┬") {
                let pluginName = cleanVfoxTreeToken(line, stripActiveAnnotation: false)
                if !pluginName.isEmpty {
                    currentPlugin = pluginName
                    if result[pluginName] == nil {
                        result[pluginName] = []
                    }
                }
            }
        }

        return result
    }

    /// Parses plain-text `vfox available` output (stripping ANSI codes) into `VfoxPluginRecord`s.
    public static func parseVfoxAvailableOutput(
        _ raw: String,
        registryURL: String,
        updatedAt: Date = Date()
    ) -> [VfoxPluginRecord] {
        let cleaned = stripANSI(raw)
        var records: [VfoxPluginRecord] = []
        var seen: Set<String> = []

        for rawLine in cleaned.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let upper = line.uppercased()
            if upper == "AVAILABLE PLUGINS" || upper.hasPrefix("NAME ") || line.allSatisfy({ $0 == "-" || $0 == "=" }) {
                continue
            }

            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let name = tokens.first, PlanOperation.isValidTarget(name) else {
                continue
            }

            var hasStatusMarker = false
            var homepage = ""
            var descriptionParts: [String] = []
            for token in tokens.dropFirst() {
                if token == "✓" || token == "✗" || token == "✔" || token == "✖" || token == "YES" || token == "NO" {
                    hasStatusMarker = true
                    continue
                }
                if homepage.isEmpty && (token.hasPrefix("http://") || token.hasPrefix("https://")) {
                    homepage = token
                } else {
                    descriptionParts.append(token)
                }
            }

            // Require a plugin-table status column or homepage URL so CLI footers like
            // `Use 'vfox add <plugin>' to install` are never parsed as plugins.
            guard hasStatusMarker || !homepage.isEmpty else {
                continue
            }
            guard seen.insert(name).inserted else { continue }

            let manifestURL = "\(registryURL)/\(name).json"
            records.append(
                VfoxPluginRecord(
                    name: name,
                    description: descriptionParts.joined(separator: " "),
                    homepage: homepage,
                    manifestURL: manifestURL,
                    registryURL: registryURL,
                    updatedAt: updatedAt
                )
            )
        }

        return records
    }

    /// Maps command errors whose stderr/detail indicates HTTP 403 / 429 / GitHub API rate limiting
    /// into `RackError.rateLimited(source:retryAfter:)`.
    internal static func mapRateLimitIfApplicable(_ error: RackError, plugin: String) -> RackError {
        let text: String
        switch error {
        case let .commandFailed(_, _, stderrSummary):
            text = stderrSummary
        case let .networkError(detail):
            text = detail
        case .rateLimited:
            return error
        default:
            return error
        }

        let lowered = text.lowercased()
        let hasHTTP429Status =
            text.firstMatch(
                of:
                    #/(?i)(?:\bhttp(?:/\d(?:\.\d)?)?\s+429\b|\bstatus(?:\s+code)?[:\s]+429\b|\b429\s+too\s+many\s+requests\b)/#
            ) != nil
        let isRateLimited =
            lowered.contains("rate limit")
            || lowered.contains("ratelimit")
            || lowered.contains("too many requests")
            || lowered.contains("http 403")
            || lowered.contains("status 403")
            || lowered.contains("403 forbidden")
            || lowered.contains("status code: 403")
            || hasHTTP429Status

        guard isRateLimited else {
            return error
        }

        let retryAfter = extractRetryAfterSeconds(from: text)
        return .rateLimited(source: "vfox:\(plugin)", retryAfter: retryAfter)
    }

    internal static func computePluginFingerprint(at pluginDir: URL) -> String {
        guard
            let enumerator = FileManager.default.enumerator(
                at: pluginDir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        else {
            return "empty"
        }

        var luaCount = 0
        var luaTotalBytes: Int64 = 0
        var luaMaxMtimeMS: Int64 = 0

        var allCount = 0
        var allTotalBytes: Int64 = 0
        var allMaxMtimeMS: Int64 = 0

        for case let fileURL as URL in enumerator {
            guard
                let values = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
                ),
                values.isRegularFile == true
            else {
                continue
            }

            let size = Int64(values.fileSize ?? 0)
            let mtimeMS = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)

            allCount += 1
            allTotalBytes += size
            if mtimeMS > allMaxMtimeMS {
                allMaxMtimeMS = mtimeMS
            }

            if fileURL.pathExtension.lowercased() == "lua" {
                luaCount += 1
                luaTotalBytes += size
                if mtimeMS > luaMaxMtimeMS {
                    luaMaxMtimeMS = mtimeMS
                }
            }
        }

        if luaCount > 0 {
            return "lua-\(luaCount)-\(luaTotalBytes)-\(luaMaxMtimeMS)"
        }
        if allCount > 0 {
            return "files-\(allCount)-\(allTotalBytes)-\(allMaxMtimeMS)"
        }
        return "empty"
    }

}
