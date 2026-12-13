import Foundation
import RackCore

/// Validates untrusted external URL strings before exposing them as clickable links.
enum RackURLValidator {
    static func validatedHTTPURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = url.host,
            !host.isEmpty
        else {
            return nil
        }
        return url
    }

    /// Returns the official `formulae.brew.sh` web page for core/cask packages when live
    /// `brew info` homepage metadata has not been loaded yet.
    static func brewCatalogPageURL(for record: BrewCatalogRecord) -> URL? {
        guard record.tap == "homebrew/core" || record.tap == "homebrew/cask" else {
            return nil
        }
        let category = record.kind == .cask ? "cask" : "formula"
        var components = URLComponents()
        components.scheme = "https"
        components.host = "formulae.brew.sh"
        components.path = "/\(category)/\(record.token)"
        return components.url
    }
}
