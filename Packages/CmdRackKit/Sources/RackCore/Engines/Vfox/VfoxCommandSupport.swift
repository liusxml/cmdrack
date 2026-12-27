import Foundation

extension VfoxService {

    internal func runVfoxScopedHookMutation(
        descriptor: TypedCommandDescriptor,
        extraEnvironment: [String: String] = [:]
    ) async throws(RackError) -> CommandOutput {
        let resolvedProxy = try resolveProxyConfig(explicit: nil)
        return try await CommandEnvironmentBuilder.withPreparedEnvironment(
            for: descriptor,
            paths: paths,
            processRole: processRole,
            proxyConfig: resolvedProxy,
            extraEnvironment: extraEnvironment
        ) { prepared throws(RackError) in
            var mergedAdditions = prepared.environment
            if let githubToken = Self.nonEmptyTrimmed(paths.environment["GITHUB_TOKEN"]) {
                mergedAdditions["GITHUB_TOKEN"] = githubToken
            }
            let spec = descriptor.toCommandSpec(
                environmentAdditions: mergedAdditions,
                environmentRemovals: prepared.removals.union(proxyEnvironmentRemovals)
            )
            return try await self.commandRunner.run(spec)
        }
    }

    internal static func isTrustedOfficial(plugin: String, verifier: VfoxProvenanceVerifier) -> Bool {
        guard let record = try? verifier.store.record(for: plugin) else { return false }
        return record.sourceKind == .official && record.trustedTreeSHA256 != nil
    }

    internal func runVfoxCommand(
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        workingDirectory: String? = nil,
        acceptedExitCodes: Set<Int32> = [0],
        timeout: Duration = VfoxService.standardCommandTimeout
    ) async throws(RackError) -> CommandOutput {
        var env = try runtimeSubprocessEnvironment()
        for (key, value) in extraEnvironment {
            env[key] = value
        }
        let spec = CommandSpec(
            executablePath: paths.vfoxExecutableURL.path,
            arguments: arguments,
            environmentAdditions: env,
            environmentRemovals: proxyEnvironmentRemovals,
            workingDirectory: workingDirectory ?? paths.homeDirectoryURL.path,
            timeout: timeout,
            acceptedExitCodes: acceptedExitCodes,
            outputByteLimit: CommandSpec.defaultOutputByteLimit
        )
        return try await commandRunner.run(spec)
    }

    internal var proxyEnvironmentRemovals: Set<String> {
        proxySyncService == nil ? [] : ProxySyncService.managedProxyEnvironmentKeys
    }

    internal func resolveProxyConfig(explicit: ProxyConfig?) throws(RackError) -> ProxyConfig? {
        if let explicit {
            return explicit
        }
        guard let proxySyncService else {
            return nil
        }
        return try proxySyncService.currentEffectiveProxyConfig()
    }

    internal func runtimeSubprocessEnvironment() throws(RackError) -> [String: String] {
        var env: [String: String] = [:]
        if let proxySyncService {
            let config = try proxySyncService.currentEffectiveProxyConfig()
            env = proxySyncService.runtimeEnvironment(for: config)
        }
        if let githubToken = Self.nonEmptyTrimmed(paths.environment["GITHUB_TOKEN"]) {
            env["GITHUB_TOKEN"] = githubToken
        }
        return env
    }

    internal static func decodeRegistryIndex(from data: Data) throws(RackError) -> [VfoxRegistryIndexEntryDTO] {
        do {
            return try JSONDecoder().decode([VfoxRegistryIndexEntryDTO].self, from: data)
        } catch {
            throw .jsonDecodeFailed(source: "vfox index.json", detail: error.localizedDescription)
        }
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

    internal static func validateIdentifier(_ raw: String, label: String) throws(RackError) {
        guard PlanOperation.isValidTarget(raw) else {
            throw .commandFailed(
                command: "vfox",
                exitCode: CLIExitCode.validationError.rawValue,
                stderrSummary:
                    "Invalid \(label) identifier '\(CredentialRedactor.sanitizeUntrustedText(raw, maxLength: 64))'."
            )
        }
    }

    internal static func isValidConfigKey(_ key: String) -> Bool {
        guard !key.isEmpty, !key.hasPrefix("-") else { return false }
        for scalar in key.unicodeScalars {
            let v = scalar.value
            let allowed =
                (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "."
                || scalar == "_"
                || scalar == "-"
            if !allowed {
                return false
            }
        }
        return true
    }

    internal static func isExistingDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey]) else {
            return false
        }
        return values.isDirectory == true
    }

    internal static func normalizedRegistryAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    internal static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    internal static func stripANSI(_ text: String) -> String {
        text
            .replacing(#/\u{1B}\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\)/#, with: "")
            .replacing(#/\u{1B}\[[0-?]*[ -/]*[@-~]/#, with: "")
    }

    internal static func cleanVfoxTreeToken(_ line: String, stripActiveAnnotation: Bool) -> String {
        let treeGlyphs: Set<Character> = ["│", "├", "└", "─", "┬", " ", "\t"]
        let dropped = line.drop { treeGlyphs.contains($0) }
        var token = String(dropped).trimmingCharacters(in: .whitespacesAndNewlines)
        if stripActiveAnnotation {
            if let arrowRange = token.range(of: "<-") {
                token = String(token[..<arrowRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if token.hasSuffix("*") {
                token.removeLast()
                token = token.trimmingCharacters(in: .whitespaces)
            }
            if let firstPart = token.split(whereSeparator: \.isWhitespace).first {
                token = String(firstPart)
            }
        }
        return token
    }

    internal static func extractRetryAfterSeconds(from text: String) -> Int? {
        if let match = text.firstMatch(of: #/(?i)retry[- ]after[:\s=]+(\d+)/#),
            let seconds = Int(match.output.1)
        {
            return seconds
        }
        if let match = text.firstMatch(of: #/(?i)retry in (\d+)\s*(?:s|sec|seconds)/#),
            let seconds = Int(match.output.1)
        {
            return seconds
        }
        return nil
    }

    internal static func mergeUniqueOrdered(_ existing: [String], _ additions: [String]) -> [String] {
        var merged = existing
        for item in additions where !merged.contains(item) {
            merged.append(item)
        }
        return merged
    }

    internal static func posixSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    internal static func redactedStderrSummary(from output: CommandOutput) -> String {
        let cleaned = CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(output.stderrString),
            maxLength: 500
        )
        return cleaned.isEmpty ? "Command exited with status \(output.exitCode)." : cleaned
    }

    internal static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let millis = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        return max(0, Int(millis))
    }
}

// MARK: - Internal Wire DTOs

internal struct VfoxRegistryIndexEntryDTO: Decodable, Sendable {
    let name: String
    let desc: String?
    let description: String?
    let homepage: String?
    let manifestUrl: String?
    let manifestURLSnake: String?

    enum CodingKeys: String, CodingKey {
        case name
        case desc
        case description
        case homepage
        case manifestUrl
        case manifestURLSnake = "manifest_url"
    }

    var resolvedDescription: String {
        desc ?? description ?? ""
    }

    func resolvedManifestURL(registryAddress: String) -> String {
        if let url = manifestUrl, !url.isEmpty {
            return url
        }
        if let url = manifestURLSnake, !url.isEmpty {
            return url
        }
        return "\(registryAddress)/\(name).json"
    }
}

internal struct VfoxCurrentWireDTO: Decodable, Sendable {
    let sdks: [VfoxCurrentSDK]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sdks = try container.decodeIfPresent([VfoxCurrentSDK].self, forKey: .sdks) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case sdks
    }
}

internal struct VfoxDoctorWireDTO: Decodable, Sendable {
    let ok: Bool
    let findings: [VfoxDoctorFinding]

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.findings = try container.decodeIfPresent([VfoxDoctorFinding].self, forKey: .findings) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case findings
    }
}
