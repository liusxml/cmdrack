public import Foundation

extension AIClientConfigAdapter {
    /// Audits Track 1 CLI symlink locations (`<homebrewPrefix>/bin/cmdrack` and `~/.local/bin/cmdrack`)
    /// for App Translocation targets, broken/non-executable targets, stale bundle drift, or conflicts.
    public func auditCLISymlinkDrift(expectedAppBundleURL: URL? = nil) -> [CLISymlinkDriftFinding] {
        let status = cliSymlinkStatus(expectedAppBundleURL: expectedAppBundleURL)
        let checks: [(URL, CLISymlinkLocationState)] = [
            (status.primaryURL, status.primaryState),
            (status.fallbackURL, status.fallbackState),
        ]
        var findings: [CLISymlinkDriftFinding] = []
        for (url, state) in checks {
            switch state {
            case .notPresent:
                continue
            case let .managedSymlink(targetPath, isExecutable, matchesExpected):
                let resolved = Self.resolveSymlinkTargetURL(targetPath, relativeTo: url).path
                if Self.isAppTranslocationPath(targetPath) || Self.isAppTranslocationPath(resolved) {
                    findings.append(
                        CLISymlinkDriftFinding(
                            path: url.path,
                            targetPath: targetPath,
                            kind: .appTranslocation,
                            detail: "CLI symlink points into a macOS App Translocation temporary path."
                        )
                    )
                } else if !FileManager.default.fileExists(atPath: resolved) {
                    findings.append(
                        CLISymlinkDriftFinding(
                            path: url.path,
                            targetPath: targetPath,
                            kind: .brokenTarget,
                            detail: "CLI symlink target does not exist."
                        )
                    )
                } else if !isExecutable {
                    findings.append(
                        CLISymlinkDriftFinding(
                            path: url.path,
                            targetPath: targetPath,
                            kind: .nonExecutableTarget,
                            detail: "CLI symlink target is not executable."
                        )
                    )
                } else if matchesExpected == false {
                    findings.append(
                        CLISymlinkDriftFinding(
                            path: url.path,
                            targetPath: targetPath,
                            kind: .staleBundlePath,
                            detail: "CLI symlink points to a different CmdRack.app bundle."
                        )
                    )
                }
            case let .unrelatedSymlink(targetPath):
                findings.append(
                    CLISymlinkDriftFinding(
                        path: url.path,
                        targetPath: targetPath,
                        kind: .unrelatedConflict,
                        detail: "Path is occupied by an unrelated symbolic link."
                    )
                )
            case .unrelatedFile:
                findings.append(
                    CLISymlinkDriftFinding(
                        path: url.path,
                        targetPath: nil,
                        kind: .unrelatedConflict,
                        detail: "Path is occupied by an unrelated file or directory."
                    )
                )
            }
        }
        return findings
    }

    internal static func isAppTranslocationPath(_ path: String) -> Bool {
        path.contains("/AppTranslocation/")
    }
}
