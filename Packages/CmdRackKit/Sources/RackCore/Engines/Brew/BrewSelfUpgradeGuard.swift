import Foundation

extension BrewService {

    // MARK: - Self-Upgrade Guard (ADR-5 Option 1) & Uninstall Safety

    public static let selfUpgradeCaskToken = "cmdrack"
    public static let selfUpgradeTerminalCommand = "brew upgrade --cask cmdrack && open -a CmdRack"
    internal static let uninstallCommandAliases: Set<String> = ["uninstall", "remove", "rm"]

    public static func isSelfUpgradeTarget(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        adoptExistingApp: Bool = false,
        isAlreadyInstalled: Bool = false
    ) -> Bool {
        guard kind == .cask, isCmdRackCaskIdentifier(target) else {
            return false
        }
        switch action {
        case .upgrade, .reinstall:
            return true
        case .install:
            return adoptExistingApp || isAlreadyInstalled
        case .uninstall, .upgradeAll, .upgradeVulnerable:
            return false
        }
    }

    internal static func isBareUpgradeArguments(_ arguments: [String]) -> Bool {
        guard arguments.first == "upgrade" else { return false }
        let rest = arguments.dropFirst()
        if rest.contains("--vulnerable") || rest.contains("--formula") {
            return false
        }
        return rest.allSatisfy { $0.hasPrefix("-") }
    }

    internal func isCmdRackCaskInstalled() -> Bool {
        if (try? catalogStore.installedRecord(kind: .cask, token: Self.selfUpgradeCaskToken)) != nil {
            return true
        }
        let allCasks = (try? catalogStore.listInstalledInventory(kind: .cask)) ?? []
        return allCasks.contains { Self.isCmdRackCaskIdentifier($0.token) }
    }

    internal func isCmdRackCaskOutdated() -> Bool {
        if let record = try? catalogStore.installedRecord(kind: .cask, token: Self.selfUpgradeCaskToken),
            record.outdated
        {
            return true
        }
        let allCasks = (try? catalogStore.listInstalledInventory(kind: .cask)) ?? []
        return allCasks.contains { Self.isCmdRackCaskIdentifier($0.token) && $0.outdated }
    }

    public static func isSelfUpgradeBlockedError(_ error: RackError) -> Bool {
        guard case let .commandFailed(_, _, stderrSummary) = error else {
            return false
        }
        return stderrSummary.contains("ADR-5 Option 1") && stderrSummary.contains(selfUpgradeTerminalCommand)
    }

    internal static func isCmdRackCaskIdentifier(_ raw: String) -> Bool {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let base = normalized.split(separator: "/").last else {
            return false
        }
        return base == selfUpgradeCaskToken
    }

    internal static func makeSelfUpgradeBlockedError(action: BrewMutationAction, target: String) -> RackError {
        .commandFailed(
            command: "brew \(action.rawValue) --cask \(target)",
            exitCode: CLIExitCode.validationError.rawValue,
            stderrSummary:
                "In-place self-upgrade of CmdRack is blocked (ADR-5 Option 1). Quit CmdRack and run: \(selfUpgradeTerminalCommand)"
        )
    }

    internal static func enforcedEnvironmentAdditions(
        for arguments: [String],
        base: [String: String]
    ) -> [String: String] {
        var env = base
        if let first = arguments.first,
            uninstallCommandAliases.contains(first) || first == "cleanup"
        {
            env["HOMEBREW_NO_AUTOREMOVE"] = "1"
        }
        return env
    }

    internal static func mutationArguments(
        action: BrewMutationAction,
        kind: PackageKind,
        target: String,
        dryRun: Bool,
        adoptExistingApp: Bool = false
    ) -> [String] {
        var args = [action.rawValue]
        if dryRun {
            args.append("--dry-run")
        }
        if kind == .cask {
            args.append("--cask")
            if action == .install && adoptExistingApp {
                args.append("--adopt")
            }
        } else if action == .upgrade || action == .reinstall {
            args.append("--formula")
        }
        args.append(target)
        return args
    }

    internal static func buildCaskInventoryEvent(
        before: [String: String],
        after: [String: String],
        timestamp: Date
    ) -> CaskInventoryChanged {
        let beforeKeys = Set(before.keys)
        let afterKeys = Set(after.keys)

        let installed = Array(afterKeys.subtracting(beforeKeys)).sorted()
        let uninstalled = Array(beforeKeys.subtracting(afterKeys)).sorted()
        let upgraded = afterKeys.intersection(beforeKeys)
            .filter { before[$0] != after[$0] }
            .sorted()

        return CaskInventoryChanged(
            installedTokens: installed,
            uninstalledTokens: uninstalled,
            upgradedTokens: upgraded,
            timestamp: timestamp
        )
    }

    internal static func combineDryRunText(stdout: String, stderr: String) -> String {
        [stdout, stderr]
            .map { Self.stripANSIAndRedact($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    internal static func parseDryRunAffectedPackages(from text: String, fallbackTarget: String) -> [String] {
        var packages: [String] = []
        var captureNextLine = false

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("==> Would ") {
                captureNextLine = true
                continue
            }
            if line.hasPrefix("Would uninstall Cask ") {
                let token = String(line.dropFirst("Would uninstall Cask ".count))
                    .trimmingCharacters(in: .whitespaces)
                if !token.isEmpty && !packages.contains(token) {
                    packages.append(token)
                }
                captureNextLine = false
                continue
            }
            if captureNextLine {
                if line.isEmpty || line.hasPrefix("==>") {
                    captureNextLine = false
                    continue
                }
                if let firstToken = line.split(whereSeparator: \.isWhitespace).first {
                    let pkg = String(firstToken)
                    if !packages.contains(pkg) {
                        packages.append(pkg)
                    }
                }
            }
        }

        if packages.isEmpty {
            packages.append(fallbackTarget)
        }
        return packages
    }

    internal static func parseCleanupDryRunEntries(from text: String) -> [String] {
        var entries: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Would remove:") {
                let item = String(line.dropFirst("Would remove:".count)).trimmingCharacters(in: .whitespaces)
                if !item.isEmpty {
                    entries.append(item)
                }
            }
        }
        return entries
    }

    internal static func parseAutoremoveDryRunPackages(from text: String) -> [String] {
        var packages: [String] = []
        var captureSection = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else {
                captureSection = false
                continue
            }
            if line.hasPrefix("==> Would autoremove") {
                captureSection = true
                continue
            }
            if line.hasPrefix("==>") {
                captureSection = false
                continue
            }
            if captureSection {
                if let token = line.split(whereSeparator: \.isWhitespace).first {
                    let name = String(token)
                    if PlanOperation.isValidTarget(name), !packages.contains(name) {
                        packages.append(name)
                    }
                }
            }
        }
        return packages
    }

    internal static func decodeBrewInfoPayload(from data: Data, source: String) throws(RackError) -> BrewInfoWireDTO {
        try decodeJSON(BrewInfoWireDTO.self, from: data, source: source)
    }

    internal static func decodeJSON<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        source: String
    ) throws(RackError) -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
        }
    }

    internal static func encodeJSONString<T: Encodable>(_ value: T, source: String) throws(RackError) -> String {
        let encoder = ActionPlan.makeJSONEncoder()
        do {
            let data = try encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
        }
    }

    internal static func validatePackageTarget(_ target: String, action: String) throws(RackError) {
        guard PlanOperation.isValidTarget(target) else {
            throw .commandFailed(
                command: "brew \(action)",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary:
                    "Invalid package target '\(CredentialRedactor.sanitizeUntrustedText(target, maxLength: 64))'."
            )
        }
    }

    internal static func normalizedAPIDomain(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    internal static func isHTTP304Error(_ error: RackError) -> Bool {
        if case let .networkError(detail) = error {
            return detail.hasPrefix("HTTP 304 ")
        }
        return false
    }

    internal static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    internal static func isProxyKey(_ key: String) -> Bool {
        forbiddenProxyKeysLowercased.contains(key.lowercased())
    }

    internal static func isValidEnvIdentifier(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first else { return false }
        let validStart =
            (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
            || first == "_"
        guard validStart else { return false }
        for scalar in key.unicodeScalars.dropFirst() {
            let v = scalar.value
            let valid =
                (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "_"
            if !valid {
                return false
            }
        }
        return true
    }

    /// Matches Homebrew 7.0.21 `env_config.rb` presence-flag semantics: any non-empty value (including `"0"`
    /// or `"false"`) enables the flag; disabling removes the key cleanly in `applyBrewEnvSettings`.
    internal static func isTruthyBrewFlag(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.isEmpty
    }

    internal static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    internal static func redactedStderrSummary(from output: CommandOutput) -> String {
        let cleaned = CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(output.stderrString),
            maxLength: 500
        )
        return cleaned.isEmpty ? "Command exited with status \(output.exitCode)." : cleaned
    }

    internal static func stripANSIAndRedact(_ text: String) -> String {
        let redacted = CredentialRedactor.redact(text)
        return
            redacted
            .replacing(#/\u{1B}\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\)/#, with: "")
            .replacing(#/\u{1B}\[[0-?]*[ -/]*[@-~]/#, with: "")
    }

    internal static func defaultIsDirectoryWritable(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]),
            values.isDirectory == true
        else {
            return false
        }
        return FileManager.default.isWritableFile(atPath: url.path)
    }

    internal static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let millis = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        return max(0, Int(millis))
    }
}
