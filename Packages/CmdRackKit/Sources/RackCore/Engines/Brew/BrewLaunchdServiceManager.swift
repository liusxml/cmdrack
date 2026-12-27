public import Foundation

public enum BrewLaunchdServiceStatus: String, Codable, Sendable, Equatable {
    case running
    case stopped
    case error
    case unloaded
    case unknown
}

public enum BrewServicePlistKind: String, Codable, Sendable, Equatable {
    case modern
    case legacy
    case custom
}

public enum BrewServiceAction: String, Codable, Sendable, Equatable, CaseIterable {
    case start, stop, restart, run, kill
}

public struct BrewServiceEnvEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct BrewLaunchdServiceRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(label):\(formula)" }
    public let formula: String
    public let label: String
    public let plistURL: URL
    public let plistKind: BrewServicePlistKind
    public let status: BrewLaunchdServiceStatus
    public let pid: Int?
    public let exitCode: Int?
    public let hasCustomEnv: Bool
    public let envFileURL: URL

    public init(
        formula: String, label: String, plistURL: URL, plistKind: BrewServicePlistKind,
        status: BrewLaunchdServiceStatus = .unknown, pid: Int? = nil, exitCode: Int? = nil,
        hasCustomEnv: Bool = false, envFileURL: URL
    ) {
        (self.formula, self.label, self.plistURL, self.plistKind) = (formula, label, plistURL, plistKind)
        (self.status, self.pid, self.exitCode) = (status, pid, exitCode)
        (self.hasCustomEnv, self.envFileURL) = (hasCustomEnv, envFileURL)
    }
}

/// Native Homebrew 7.x launchd service manager (zero Ruby subprocesses for discovery & `.env` I/O).
///
/// Discovers `sh.brew.<formula>.plist`, legacy `homebrew.mxcl.<formula>.plist`, and custom `plist_name`
/// entries from `service_meta_json` / Cellar; probes live status via `CommandRunning` (`launchctl print gui/`
/// -> `user/` -> `launchctl list`); manages `0o600` symlink-guarded per-service `.env` files preserving raw
/// quotes verbatim; and constructs official `TypedCommandDescriptor` actions.
public struct BrewLaunchdServiceManager: Sendable {
    public static let modernPrefix = "sh.brew."
    public static let legacyPrefix = "homebrew.mxcl."
    public static let defaultLaunchctlPath = "/bin/launchctl"

    public let paths: AppPaths
    public let commandRunner: any CommandRunning
    public let launchctlPath: String
    public let additionalLaunchAgentDirs: [URL]
    private let uidProvider: @Sendable () -> UInt32

    public init(
        paths: AppPaths, commandRunner: any CommandRunning,
        launchctlPath: String = BrewLaunchdServiceManager.defaultLaunchctlPath,
        additionalLaunchAgentDirs: [URL] = [],
        uidProvider: @escaping @Sendable () -> UInt32 = { UnsafeDarwinBridge.currentUserID() }
    ) {
        (self.paths, self.commandRunner, self.launchctlPath) = (paths, commandRunner, launchctlPath)
        (self.additionalLaunchAgentDirs, self.uidProvider) = (additionalLaunchAgentDirs, uidProvider)
    }

    public func envFileURL(for formula: String) throws(RackError) -> URL {
        try Self.validateFormulaName(formula)
        return paths.brewServicesEnvDirURL.appendingPathComponent("\(formula).env", isDirectory: false)
    }

    /// Pure-disk discovery across `~/Library/LaunchAgents`, optional additional directories, and Cellar plists.
    public func discoverServices(catalogDetails: [BrewCatalogDetailRecord] = []) -> [BrewLaunchdServiceRecord] {
        var customByFormula: [String: String] = [:]
        var formulaByCustom: [String: String] = [:]
        for detail in catalogDetails {
            guard let json = detail.serviceMetaJSON,
                let plistName = Self.extractCustomPlistName(from: json),
                let slash = detail.id.lastIndex(of: "/")
            else { continue }
            let formula = String(detail.id[detail.id.index(after: slash)...]).trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !formula.isEmpty else { continue }
            let label = plistName.hasSuffix(".plist") ? String(plistName.dropLast(6)) : plistName
            customByFormula[formula] = label
            formulaByCustom[label] = formula
        }

        let agentDirs =
            [paths.homeDirectoryURL.appendingPathComponent("Library/LaunchAgents", isDirectory: true)]
            + additionalLaunchAgentDirs
        var byFormula: [String: BrewLaunchdServiceRecord] = [:]
        for dir in agentDirs {
            scanPlistDirectory(dir, formulaByCustom: formulaByCustom, into: &byFormula)
        }
        scanCellarPlists(customByFormula: customByFormula, formulaByCustom: formulaByCustom, into: &byFormula)
        return byFormula.values.sorted {
            $0.formula.localizedCaseInsensitiveCompare($1.formula) == .orderedAscending
        }
    }

    public func listServicesWithStatus(
        catalogDetails: [BrewCatalogDetailRecord] = []
    ) async -> [BrewLaunchdServiceRecord] {
        await probeStatuses(for: discoverServices(catalogDetails: catalogDetails))
    }

    /// Probes live status via `launchctl print gui/<uid>/<label>` -> `user/<uid>/<label>` -> `launchctl list`.
    public func probeStatuses(for services: [BrewLaunchdServiceRecord]) async -> [BrewLaunchdServiceRecord] {
        guard !services.isEmpty else { return [] }
        let uid = uidProvider()
        var listCache: [String: ProbeOutcome]?
        var didFetchList = false
        var updated: [BrewLaunchdServiceRecord] = []
        updated.reserveCapacity(services.count)
        for service in services {
            if let gui = await runLaunchctlPrint(domain: "gui/\(uid)/\(service.label)") {
                updated.append(Self.applyingProbe(gui, to: service))
            } else if let user = await runLaunchctlPrint(domain: "user/\(uid)/\(service.label)") {
                updated.append(Self.applyingProbe(user, to: service))
            } else {
                if !didFetchList {
                    listCache = await runLaunchctlList()
                    didFetchList = true
                }
                let fallback = listCache?[service.label] ?? (.unloaded, nil, nil)
                updated.append(Self.applyingProbe(fallback, to: service))
            }
        }
        return updated
    }

    // MARK: - Per-Service Raw `.env` I/O (`0o600`, `O_NOFOLLOW`)

    /// Reads raw unquoted `KEY=VALUE` lines preserving quotes verbatim like Homebrew 7.x.
    public func readServiceEnv(for formula: String) throws(RackError) -> [BrewServiceEnvEntry] {
        let url = try envFileURL(for: formula)
        try ensureNotSymlink(paths.authoritativeBrewUserConfigDirURL)
        try ensureNotSymlink(paths.brewServicesEnvDirURL)
        let status = try ensureNotSymlinkReturningStatus(url)
        guard status.exists, let data = try BrewSecureFileReader.readDataNoFollow(at: url) else { return [] }
        guard let text = String(data: data, encoding: .utf8) else {
            throw .ioError(path: url.path, detail: "Service .env file is not valid UTF-8.")
        }
        return Self.parseRawEnvLines(text)
    }

    public func writeServiceEnv(for formula: String, entries: [BrewServiceEnvEntry]) throws(RackError) {
        let url = try envFileURL(for: formula)
        for entry in entries { try Self.validateEnvEntry(entry) }
        try PathSyncLockTable.shared.withLock(for: url) { () throws(RackError) in
            try ensureNotSymlink(paths.authoritativeBrewUserConfigDirURL)
            let dir = paths.brewServicesEnvDirURL
            let dirStatus = try ensureNotSymlinkReturningStatus(dir)
            if !dirStatus.exists {
                do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
                    throw .ioError(path: dir.path, detail: error.localizedDescription)
                }
            }
            try ensureNotSymlink(url)
            let joined = entries.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
            let content = joined.isEmpty ? Data() : Data((joined + "\n").utf8)
            try UnsafeDarwinBridge.createSecureFileAtomically(atPath: url.path, permissions: 0o600, contents: content)
        }
    }

    public func deleteServiceEnv(for formula: String) throws(RackError) {
        let url = try envFileURL(for: formula)
        try PathSyncLockTable.shared.withLock(for: url) { () throws(RackError) in
            try ensureNotSymlink(paths.brewServicesEnvDirURL)
            let status = try ensureNotSymlinkReturningStatus(url)
            guard status.exists else { return }
            do { try FileManager.default.removeItem(at: url) } catch {
                throw .ioError(path: url.path, detail: error.localizedDescription)
            }
        }
    }

    // MARK: - Official CLI Action Descriptors

    public func actionDescriptor(
        action: BrewServiceAction, formula: String
    ) throws(RackError) -> TypedCommandDescriptor {
        try Self.validateFormulaName(formula)
        return TypedCommandDescriptor(
            engine: .brew, intentKind: .mutation, lane: .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: ["services", action.rawValue, formula],
            dryRunCapability: .unsupported,
            externalLocks: [.brewFormula(formula)],
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoSudo],
            reconcileTargets: [.brewServices],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    // MARK: - Private Internals

    typealias ProbeOutcome = (status: BrewLaunchdServiceStatus, pid: Int?, exitCode: Int?)

    private func runLaunchctlPrint(domain: String) async -> ProbeOutcome? {
        let spec = CommandSpec(
            executablePath: launchctlPath, arguments: ["print", domain], timeout: .seconds(5), acceptedExitCodes: [0]
        )
        guard let output = try? await commandRunner.run(spec), !output.stdoutString.isEmpty else { return nil }
        return Self.parseLaunchctlPrintOutput(output.stdoutString)
    }

    private func runLaunchctlList() async -> [String: ProbeOutcome] {
        let spec = CommandSpec(
            executablePath: launchctlPath, arguments: ["list"], timeout: .seconds(5), acceptedExitCodes: [0]
        )
        guard let output = try? await commandRunner.run(spec) else { return [:] }
        return Self.parseLaunchctlListOutput(output.stdoutString)
    }

    private func scanPlistDirectory(
        _ directory: URL, formulaByCustom: [String: String], into byFormula: inout [String: BrewLaunchdServiceRecord]
    ) {
        let dirStatus = UnsafeDarwinBridge.inspectPath(directory.path)
        guard dirStatus.exists, !dirStatus.isSymlink,
            let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }
        for fileURL in entries where fileURL.pathExtension == "plist" {
            let st = UnsafeDarwinBridge.inspectPath(fileURL.path)
            guard st.exists, !st.isSymlink else { continue }
            let label = fileURL.deletingPathExtension().lastPathComponent
            guard let match = Self.classifyPlist(label: label, formulaByCustom: formulaByCustom) else { continue }
            let envURL = paths.brewServicesEnvDirURL.appendingPathComponent("\(match.formula).env", isDirectory: false)
            let envSt = UnsafeDarwinBridge.inspectPath(envURL.path)
            let record = BrewLaunchdServiceRecord(
                formula: match.formula, label: label, plistURL: fileURL, plistKind: match.kind,
                hasCustomEnv: envSt.exists && !envSt.isSymlink, envFileURL: envURL
            )
            if let existing = byFormula[match.formula], Self.kindRank(existing.plistKind) >= Self.kindRank(match.kind) {
                continue
            }
            byFormula[match.formula] = record
        }
    }

    private func scanCellarPlists(
        customByFormula: [String: String], formulaByCustom: [String: String],
        into byFormula: inout [String: BrewLaunchdServiceRecord]
    ) {
        let fm = FileManager.default
        let cellarStatus = UnsafeDarwinBridge.inspectPath(paths.homebrewCellarURL.path)
        guard cellarStatus.exists, !cellarStatus.isSymlink,
            let formulae = try? fm.contentsOfDirectory(
                at: paths.homebrewCellarURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return }
        for formulaDir in formulae where byFormula[formulaDir.lastPathComponent] == nil {
            let fStatus = UnsafeDarwinBridge.inspectPath(formulaDir.path)
            guard fStatus.exists, !fStatus.isSymlink else { continue }
            let formula = formulaDir.lastPathComponent
            guard
                let versions = try? fm.contentsOfDirectory(
                    at: formulaDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            else { continue }
            var lookup = formulaByCustom
            if let declared = customByFormula[formula] { lookup[declared] = formula }
            for verDir in versions where !verDir.lastPathComponent.hasSuffix(".upgrading") {
                let vStatus = UnsafeDarwinBridge.inspectPath(verDir.path)
                guard vStatus.exists, !vStatus.isSymlink,
                    let entries = try? fm.contentsOfDirectory(
                        at: verDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                else { continue }
                for fileURL in entries where fileURL.pathExtension == "plist" {
                    let st = UnsafeDarwinBridge.inspectPath(fileURL.path)
                    guard st.exists, !st.isSymlink else { continue }
                    let stem = fileURL.deletingPathExtension().lastPathComponent
                    guard let match = Self.classifyPlist(label: stem, formulaByCustom: lookup) else { continue }
                    if let existing = byFormula[match.formula],
                        Self.kindRank(existing.plistKind) >= Self.kindRank(match.kind)
                    {
                        continue
                    }
                    let envURL = paths.brewServicesEnvDirURL.appendingPathComponent(
                        "\(match.formula).env", isDirectory: false)
                    let envSt = UnsafeDarwinBridge.inspectPath(envURL.path)
                    byFormula[match.formula] = BrewLaunchdServiceRecord(
                        formula: match.formula, label: stem, plistURL: fileURL, plistKind: match.kind,
                        hasCustomEnv: envSt.exists && !envSt.isSymlink, envFileURL: envURL
                    )
                }
            }
        }
    }

    private static func classifyPlist(
        label: String, formulaByCustom: [String: String]
    ) -> (formula: String, kind: BrewServicePlistKind)? {
        if let mapped = formulaByCustom[label] { return (mapped, .custom) }
        for (prefix, kind) in [(modernPrefix, BrewServicePlistKind.modern), (legacyPrefix, .legacy)]
        where label.hasPrefix(prefix) {
            let f = String(label.dropFirst(prefix.count))
            return f.isEmpty ? nil : (f, kind)
        }
        return nil
    }

    private static func kindRank(_ kind: BrewServicePlistKind) -> Int {
        switch kind {
        case .modern: 3
        case .custom: 2
        case .legacy: 1
        }
    }

    private static func applyingProbe(
        _ p: ProbeOutcome, to s: BrewLaunchdServiceRecord
    ) -> BrewLaunchdServiceRecord {
        BrewLaunchdServiceRecord(
            formula: s.formula, label: s.label, plistURL: s.plistURL, plistKind: s.plistKind,
            status: p.status, pid: p.pid, exitCode: p.exitCode,
            hasCustomEnv: s.hasCustomEnv, envFileURL: s.envFileURL
        )
    }

    private func ensureNotSymlink(_ url: URL) throws(RackError) {
        _ = try ensureNotSymlinkReturningStatus(url)
    }

    private func ensureNotSymlinkReturningStatus(
        _ url: URL
    ) throws(RackError) -> UnsafeDarwinBridge.SymlinkStatus {
        let status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: target)
        }
        return status
    }

    private static func validateFormulaName(_ formula: String) throws(RackError) {
        guard PlanOperation.isValidTarget(formula), !formula.contains("/"), !formula.contains("..") else {
            throw .commandFailed(
                command: "brew services \(formula)", exitCode: 2,
                stderrSummary: "Invalid Homebrew service formula name '\(formula)'."
            )
        }
    }

    private static func validateEnvEntry(_ entry: BrewServiceEnvEntry) throws(RackError) {
        let badChars: [Character] = ["\n", "\r", "\0"]
        guard !entry.key.isEmpty, !entry.key.hasPrefix("#"), !entry.key.contains("="),
            !entry.key.contains(where: \.isWhitespace), !entry.key.contains(where: badChars.contains),
            !entry.value.contains(where: badChars.contains)
        else { throw .invalidEnvVarName(name: entry.key) }
    }
}
