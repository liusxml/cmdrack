public import Foundation

public struct HomebrewWritePermissionReport: Sendable, Equatable {
    public let cellarPath: String
    public let varHomebrewPath: String
    public let repositoryPath: String
    public let cellarWritable: Bool
    public let varHomebrewWritable: Bool
    public let repositoryWritable: Bool

    public var canManagePackages: Bool { cellarWritable && varHomebrewWritable }
    public var canUpdateRepository: Bool { repositoryWritable }

    public init(
        cellarPath: String, varHomebrewPath: String, repositoryPath: String,
        cellarWritable: Bool, varHomebrewWritable: Bool, repositoryWritable: Bool
    ) {
        (self.cellarPath, self.varHomebrewPath, self.repositoryPath) = (cellarPath, varHomebrewPath, repositoryPath)
        (self.cellarWritable, self.varHomebrewWritable, self.repositoryWritable) = (
            cellarWritable, varHomebrewWritable, repositoryWritable
        )
    }

    public static func probe(
        paths: AppPaths,
        writabilityChecker: (URL) -> Bool = { FileManager.default.isWritableFile(atPath: $0.path) }
    ) -> HomebrewWritePermissionReport {
        let cellarURL = paths.homebrewCellarURL
        let varURL = paths.varHomebrewDirURL
        let repoRaw = paths.environment["HOMEBREW_REPOSITORY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let repoURL =
            if let repoRaw, !repoRaw.isEmpty {
                AppPaths.expandTilde(repoRaw, homeDirectoryURL: paths.homeDirectoryURL)
            } else {
                paths.homebrewPrefixURL
            }
        func check(_ url: URL) -> Bool {
            let candidate = UnsafeDarwinBridge.inspectPath(url.path).exists ? url : url.deletingLastPathComponent()
            return writabilityChecker(candidate)
        }
        return HomebrewWritePermissionReport(
            cellarPath: cellarURL.path, varHomebrewPath: varURL.path, repositoryPath: repoURL.path,
            cellarWritable: check(cellarURL), varHomebrewWritable: check(varURL), repositoryWritable: check(repoURL)
        )
    }

    public static func isAppManagementPermissionDenied(path: String? = nil, detail: String) -> Bool {
        let lowered = detail.lowercased()
        let isEPERM =
            lowered.contains("operation not permitted")
            || lowered.contains("eperm")
            || lowered.contains("ktccservicesystempolicyappbundles")
            || lowered.contains("app management")
        guard isEPERM else { return false }
        if lowered.contains("ktccservicesystempolicyappbundles") || lowered.contains("app management")
            || lowered.contains("/applications")
        {
            return true
        }
        if let path, path.lowercased().contains("/applications") {
            return true
        }
        return false
    }
}
