import Foundation

extension BrewTapAndTrustManager {
    static func parseGitConfigMetadata(_ text: String) -> (remoteURL: String?, tapReference: String?) {
        let details = parseGitConfigDetails(text)
        return (details.remoteURL, details.tapReference)
    }

    /// Verifies that `rawURL` points to the canonical GitHub Homebrew repository for `repo`.
    static func isCanonicalHomebrewOrigin(_ rawURL: String?, repo: String) -> Bool {
        guard let raw = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return false }
        let expectedPath = "homebrew/homebrew-\(repo.lowercased())"
        if raw.lowercased().hasPrefix("git@github.com:") {
            let path = normalizeCanonicalRepoPath(String(raw.dropFirst("git@github.com:".count)))
            return path == expectedPath
        }
        guard let parsed = URL(string: raw),
            let scheme = parsed.scheme?.lowercased(),
            parsed.host?.lowercased() == "github.com",
            parsed.password == nil, parsed.query == nil, parsed.fragment == nil
        else { return false }
        switch scheme {
        case "https":
            guard parsed.user == nil, parsed.port == nil || parsed.port == 443 else { return false }
        case "ssh":
            guard parsed.user == nil || parsed.user == "git", parsed.port == nil || parsed.port == 22 else {
                return false
            }
        case "git":
            guard parsed.user == nil, parsed.port == nil || parsed.port == 9418 else { return false }
        default:
            return false
        }
        return normalizeCanonicalRepoPath(parsed.path) == expectedPath
    }

    static func parseGitConfigDetails(
        _ text: String
    ) -> (originURL: String?, remoteURL: String?, tapReference: String?) {
        var currentSection = ""
        var originURL: String?
        var firstRemoteURL: String?
        var tapReference: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                    .lowercased()
                continue
            }
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { continue }

            if currentSection == #"remote "origin""# && key == "url" {
                originURL = value
            } else if currentSection.hasPrefix("remote ") && key == "url" && firstRemoteURL == nil {
                firstRemoteURL = value
            } else if currentSection == "tap" && key == "reference" {
                tapReference = value
            }
        }
        return (originURL, originURL ?? firstRemoteURL, tapReference)
    }

    private static func normalizeCanonicalRepoPath(_ rawPath: String) -> String? {
        var trimmed = rawPath
        while trimmed.hasPrefix("/") { trimmed.removeFirst() }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty, !trimmed.contains(".."), !trimmed.contains("\\") else { return nil }
        let lowered = trimmed.lowercased()
        let withoutGit = lowered.hasSuffix(".git") ? String(lowered.dropLast(4)) : lowered
        let segments = withoutGit.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2, !segments[0].isEmpty, !segments[1].isEmpty else { return nil }
        return withoutGit
    }
}
