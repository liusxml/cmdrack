public import Foundation

public enum BrewTrustKind: String, Codable, Sendable, Equatable, CaseIterable {
    case tap
    case formula
    case cask
    case command

    public var cliFlag: String {
        switch self {
        case .tap: "--tap"
        case .formula: "--formula"
        case .cask: "--cask"
        case .command: "--command"
        }
    }
}

/// Decoded Homebrew 7.0.22 `trust.json` manifest using exact verified JSON keys.
public struct BrewTrustManifest: Codable, Sendable, Equatable {
    public let trustedTaps: Set<String>
    public let trustedFormulae: Set<String>
    public let trustedCasks: Set<String>
    public let trustedCommands: Set<String>

    enum CodingKeys: String, CodingKey {
        case trustedTaps = "trustedtaps"
        case trustedFormulae = "trustedformulae"
        case trustedCasks = "trustedcasks"
        case trustedCommands = "trustedcommands"
    }

    public init(
        trustedTaps: Set<String> = [],
        trustedFormulae: Set<String> = [],
        trustedCasks: Set<String> = [],
        trustedCommands: Set<String> = []
    ) {
        self.trustedTaps = Set(trustedTaps.map { $0.lowercased() })
        self.trustedFormulae = Set(trustedFormulae.map { $0.lowercased() })
        self.trustedCasks = Set(trustedCasks.map { $0.lowercased() })
        self.trustedCommands = Set(trustedCommands.map { $0.lowercased() })
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let taps = try container.decodeIfPresent([String].self, forKey: .trustedTaps) ?? []
        let formulae = try container.decodeIfPresent([String].self, forKey: .trustedFormulae) ?? []
        let casks = try container.decodeIfPresent([String].self, forKey: .trustedCasks) ?? []
        let commands = try container.decodeIfPresent([String].self, forKey: .trustedCommands) ?? []
        self.init(
            trustedTaps: Set(taps),
            trustedFormulae: Set(formulae),
            trustedCasks: Set(casks),
            trustedCommands: Set(commands)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(trustedTaps.sorted(), forKey: .trustedTaps)
        try container.encode(trustedFormulae.sorted(), forKey: .trustedFormulae)
        try container.encode(trustedCasks.sorted(), forKey: .trustedCasks)
        try container.encode(trustedCommands.sorted(), forKey: .trustedCommands)
    }

    public var isEmpty: Bool {
        trustedTaps.isEmpty && trustedFormulae.isEmpty && trustedCasks.isEmpty && trustedCommands.isEmpty
    }
}

public struct BrewTapRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let directoryURL: URL
    public let remoteURL: String?
    public let tapReference: String?
    public let isOfficial: Bool
    public let isTrusted: Bool
    public let isPartiallyTrusted: Bool
    public let trustedFormulaeCount: Int
    public let trustedCasksCount: Int
    public let trustedItems: [String]

    public init(
        name: String,
        directoryURL: URL,
        remoteURL: String? = nil,
        tapReference: String? = nil,
        isOfficial: Bool = false,
        isTrusted: Bool = false,
        isPartiallyTrusted: Bool = false,
        trustedFormulaeCount: Int = 0,
        trustedCasksCount: Int = 0,
        trustedItems: [String] = []
    ) {
        self.name = name
        self.directoryURL = directoryURL
        self.remoteURL = remoteURL
        self.tapReference = tapReference
        self.isOfficial = isOfficial
        self.isTrusted = isTrusted
        self.isPartiallyTrusted = isPartiallyTrusted
        self.trustedFormulaeCount = trustedFormulaeCount
        self.trustedCasksCount = trustedCasksCount
        self.trustedItems = trustedItems
    }
}

/// Pure-Swift Homebrew 7.x installed tap & `trust.json` inventory manager (zero subprocesses for reads).
///
/// Parses exact Homebrew 7.0.22 `trust.json` keys (`trustedtaps`, `trustedformulae`, `trustedcasks`,
/// `trustedcommands`), scans `<prefix>/Library/Taps/<user>/homebrew-<repo>`, extracts git remote &
/// `tap.reference` without spawning `git`, computes `isPartiallyTrusted`, and emits official CLI descriptors.
public struct BrewTapAndTrustManager: Sendable {
    public let paths: AppPaths

    public init(paths: AppPaths) {
        self.paths = paths
    }

    public var tapsDirectoryURL: URL {
        paths.homebrewPrefixURL.appendingPathComponent("Library/Taps", isDirectory: true)
    }

    /// Loads `$HOMEBREW_USER_CONFIG_HOME/trust.json`. Missing file cleanly returns an empty manifest.
    public func loadTrustManifest() throws(RackError) -> BrewTrustManifest {
        let url = paths.brewTrustJSONURL
        let dirStatus = try UnsafeDarwinBridge.inspectPathStrict(paths.authoritativeBrewUserConfigDirURL.path)
        if dirStatus.isSymlink {
            let target =
                (try? UnsafeDarwinBridge.readSymlinkDestination(
                    atPath: paths.authoritativeBrewUserConfigDirURL.path)) ?? ""
            throw .configSymlinkDetected(path: paths.authoritativeBrewUserConfigDirURL.path, target: target)
        }
        let status = try UnsafeDarwinBridge.inspectPathStrict(url.path)
        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: target)
        }
        guard status.exists else {
            return BrewTrustManifest()
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        guard !data.isEmpty else { return BrewTrustManifest() }
        do {
            return try JSONDecoder().decode(BrewTrustManifest.self, from: data)
        } catch {
            throw .jsonDecodeFailed(source: url.lastPathComponent, detail: error.localizedDescription)
        }
    }

    /// Scans installed taps and joins against `trust.json` (returning empty trust sets when missing).
    public func scanInstalledTaps(manifest: BrewTrustManifest? = nil) throws(RackError) -> [BrewTapRecord] {
        let effectiveManifest: BrewTrustManifest
        if let manifest {
            effectiveManifest = manifest
        } else {
            effectiveManifest = try loadTrustManifest()
        }
        let root = tapsDirectoryURL
        let rootStatus = UnsafeDarwinBridge.inspectPath(root.path)
        guard rootStatus.exists, !rootStatus.isSymlink else { return [] }

        let fm = FileManager.default
        guard
            let users = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }

        var records: [BrewTapRecord] = []
        for userURL in users {
            let userStatus = UnsafeDarwinBridge.inspectPath(userURL.path)
            guard userStatus.exists, !userStatus.isSymlink else { continue }
            let user = userURL.lastPathComponent
            guard
                let repos = try? fm.contentsOfDirectory(
                    at: userURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            else { continue }

            for repoURL in repos {
                let repoStatus = UnsafeDarwinBridge.inspectPath(repoURL.path)
                guard repoStatus.exists, !repoStatus.isSymlink else { continue }
                let rawRepo = repoURL.lastPathComponent
                guard rawRepo.hasPrefix("homebrew-") else { continue }
                let repo = String(rawRepo.dropFirst("homebrew-".count))
                guard !repo.isEmpty else { continue }

                let tapName = "\(user)/\(repo)".lowercased()
                let isOfficial = user.lowercased() == "homebrew"
                let gitMeta = readGitConfigMetadata(at: repoURL)
                let prefix = "\(tapName)/"
                let matchingFormulae = effectiveManifest.trustedFormulae.filter { $0.hasPrefix(prefix) }.sorted()
                let matchingCasks = effectiveManifest.trustedCasks.filter { $0.hasPrefix(prefix) }.sorted()
                let isTrusted = isOfficial || effectiveManifest.trustedTaps.contains(tapName)
                let isPartiallyTrusted = !isTrusted && (!matchingFormulae.isEmpty || !matchingCasks.isEmpty)

                records.append(
                    BrewTapRecord(
                        name: tapName,
                        directoryURL: repoURL,
                        remoteURL: gitMeta.remoteURL,
                        tapReference: gitMeta.tapReference,
                        isOfficial: isOfficial,
                        isTrusted: isTrusted,
                        isPartiallyTrusted: isPartiallyTrusted,
                        trustedFormulaeCount: matchingFormulae.count,
                        trustedCasksCount: matchingCasks.count,
                        trustedItems: matchingFormulae + matchingCasks
                    )
                )
            }
        }
        return records.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Official CLI Action Descriptors

    public func tapDescriptor(tap: String, remoteURL: String? = nil) throws(RackError) -> TypedCommandDescriptor {
        let trimmedTap = tap.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidTapName(trimmedTap) else {
            throw .commandFailed(
                command: "brew tap \(tap)", exitCode: 2,
                stderrSummary: "Invalid Homebrew tap name '\(tap)'. Expected '<user>/<repo>'."
            )
        }
        var args = ["tap", trimmedTap]
        if let remoteURL {
            let trimmedURL = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedURL.isEmpty {
                guard let parsed = URL(string: trimmedURL),
                    let scheme = parsed.scheme?.lowercased(),
                    scheme == "https" || scheme == "http" || scheme == "ssh" || scheme == "git"
                else {
                    throw .commandFailed(
                        command: "brew tap \(trimmedTap)", exitCode: 2,
                        stderrSummary: "Invalid tap remote URL '\(trimmedURL)'."
                    )
                }
                args.append(trimmedURL)
            }
        }
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: args,
            dryRunCapability: .unsupported,
            externalLocks: [.brewUpdate],
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoSudo],
            reconcileTargets: [.brewTapsAndTrust],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    public func untapDescriptor(tap: String) throws(RackError) -> TypedCommandDescriptor {
        let trimmedTap = tap.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidTapName(trimmedTap) else {
            throw .commandFailed(
                command: "brew untap \(tap)", exitCode: 2,
                stderrSummary: "Invalid Homebrew tap name '\(tap)'. Expected '<user>/<repo>'."
            )
        }
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: ["untap", trimmedTap],
            dryRunCapability: .unsupported,
            externalLocks: [.brewUpdate],
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoSudo],
            reconcileTargets: [.brewTapsAndTrust],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    public func trustDescriptor(target: String, kind: BrewTrustKind) throws(RackError) -> TypedCommandDescriptor {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidTrustTarget(trimmed) else {
            throw .commandFailed(
                command: "brew trust \(target)", exitCode: 2,
                stderrSummary: "Invalid Homebrew trust target '\(target)'."
            )
        }
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: ["trust", kind.cliFlag, trimmed],
            dryRunCapability: .unsupported,
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoSudo],
            reconcileTargets: [.brewTapsAndTrust],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    public func untrustDescriptor(target: String, kind: BrewTrustKind) throws(RackError) -> TypedCommandDescriptor {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidTrustTarget(trimmed) else {
            throw .commandFailed(
                command: "brew untrust \(target)", exitCode: 2,
                stderrSummary: "Invalid Homebrew untrust target '\(target)'."
            )
        }
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: ["untrust", kind.cliFlag, trimmed],
            dryRunCapability: .unsupported,
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoSudo],
            reconcileTargets: [.brewTapsAndTrust],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    // MARK: - Pure-Swift `.git/config` Parsing

    static func parseGitConfigMetadata(_ text: String) -> (remoteURL: String?, tapReference: String?) {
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
        return (originURL ?? firstRemoteURL, tapReference)
    }

    private func readGitConfigMetadata(at tapURL: URL) -> (remoteURL: String?, tapReference: String?) {
        let gitConfigURL = tapURL.appendingPathComponent(".git/config", isDirectory: false)
        let status = UnsafeDarwinBridge.inspectPath(gitConfigURL.path)
        guard status.exists, !status.isSymlink,
            let data = try? Data(contentsOf: gitConfigURL),
            let text = String(data: data, encoding: .utf8)
        else { return (nil, nil) }
        return Self.parseGitConfigMetadata(text)
    }

    private static func isValidTapName(_ tap: String) -> Bool {
        let parts = tap.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let user = String(parts[0])
        let repo = String(parts[1])
        return PlanOperation.isValidTarget(user) && PlanOperation.isValidTarget(repo)
    }

    private static func isValidTrustTarget(_ target: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("-"), !target.contains(".."), !target.contains("\0") else {
            return false
        }
        let segments = target.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...3).contains(segments.count) else { return false }
        return segments.allSatisfy { PlanOperation.isValidTarget(String($0)) }
    }
}
