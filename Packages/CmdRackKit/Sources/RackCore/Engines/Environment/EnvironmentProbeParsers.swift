import Foundation

extension EnvironmentProbeService {
    internal static func isTimeoutError(_ error: RackError) -> Bool {
        if case let .commandFailed(_, exitCode, _) = error {
            return exitCode == StructuredPipeRunner.timeoutExitCode
        }
        return false
    }

    internal static func isConfirmedMissingBinary(executablePath: String, error: RackError) -> Bool {
        guard case let .commandFailed(_, exitCode, stderrSummary) = error else {
            return false
        }
        if exitCode == StructuredPipeRunner.timeoutExitCode {
            return false
        }
        if exitCode == 127 {
            return true
        }
        let lowered = stderrSummary.lowercased()
        if lowered.contains("no such file or directory") || lowered.contains("enoent") {
            return true
        }
        return !FileManager.default.fileExists(atPath: executablePath)
    }

    internal static func isConfirmedCLTAbsenceError(executablePath: String, error: RackError) -> Bool {
        guard case let .commandFailed(_, exitCode, stderrSummary) = error else {
            return false
        }
        if exitCode == StructuredPipeRunner.timeoutExitCode {
            return false
        }
        let lowered = stderrSummary.lowercased()
        if exitCode == 127
            || lowered.contains("no developer tools were found")
            || lowered.contains("no such file or directory")
            || lowered.contains("enoent")
        {
            return true
        }
        return !FileManager.default.fileExists(atPath: executablePath)
    }

    internal static func firstNonEmptyLine(of text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    internal static func parseHomebrewVersion(_ output: String) -> String? {
        guard let firstLine = firstNonEmptyLine(of: output) else {
            return nil
        }
        let tokens = firstLine.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2, tokens[0].lowercased() == "homebrew" else {
            return nil
        }
        return String(tokens[1])
    }

    internal static func parseVfoxVersion(_ output: String) -> String? {
        guard let firstLine = firstNonEmptyLine(of: output) else {
            return nil
        }
        let tokens = firstLine.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = tokens.first, first.lowercased() == "vfox" else {
            return nil
        }
        if tokens.count >= 3, tokens[1].lowercased() == "version" {
            return tokens[2]
        }
        if tokens.count >= 2 {
            return tokens[1]
        }
        return nil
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

    internal static func binaryFingerprint(atPath path: String) -> String? {
        guard let fp = UnsafeDarwinBridge.fileFingerprint(path) else {
            return nil
        }
        return "\(fp.deviceID):\(fp.inode):\(fp.mtimeNS):\(fp.size)"
    }

    internal func cachedVersion(forKey key: String, fingerprint: String) -> String? {
        guard let catalogStore,
            let record = try? catalogStore.envSnapshots.snapshot(forKey: key),
            record.fingerprint == fingerprint,
            let data = record.payloadJSON.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(VersionSnapshotPayload.self, from: data)
        else {
            return nil
        }
        return decoded.version
    }

    internal func storeVersion(_ version: String, forKey key: String, fingerprint: String) {
        guard let catalogStore,
            let data = try? JSONEncoder().encode(VersionSnapshotPayload(version: version)),
            let json = String(data: data, encoding: .utf8)
        else {
            return
        }
        try? catalogStore.envSnapshots.upsertSnapshot(
            EnvironmentSnapshotRecord(
                key: key,
                fingerprint: fingerprint,
                payloadJSON: json,
                updatedAt: nowProvider()
            )
        )
    }

    private struct VersionSnapshotPayload: Codable, Sendable {
        let version: String
    }
}
