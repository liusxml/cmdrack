import Foundation

/// Pure ADR-5 Option 1 self-upgrade guard constants and error builders shared by
/// `Execution/` (`CommandExecutionRouter`) and `Engines/Brew/` (`BrewService`).
public enum BrewSelfUpgradePolicy: Sendable {
    public static let caskToken = "cmdrack"
    public static let terminalCommand = "brew upgrade --cask cmdrack && open -a CmdRack"

    public static func isCmdRackCaskIdentifier(_ raw: String) -> Bool {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let base = normalized.split(separator: "/").last else {
            return false
        }
        return base == caskToken
    }

    public static func isSelfUpgradeBlockedError(_ error: RackError) -> Bool {
        guard case let .commandFailed(_, _, stderrSummary) = error else {
            return false
        }
        return stderrSummary.contains("ADR-5 Option 1") && stderrSummary.contains(terminalCommand)
    }

    public static func makeBlockedError(actionName: String, target: String) -> RackError {
        .commandFailed(
            command: "brew \(actionName) --cask \(target)",
            exitCode: CLIExitCode.validationError.rawValue,
            stderrSummary:
                "In-place self-upgrade of CmdRack is blocked (ADR-5 Option 1). Quit CmdRack and run: \(terminalCommand)"
        )
    }
}
