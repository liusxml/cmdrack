import Foundation

extension BrewLaunchdServiceManager {
    public static func parseRawEnvLines(_ content: String) -> [BrewServiceEnvEntry] {
        content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).compactMap { rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
            let parts = rawLine.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !key.hasPrefix("#"), !key.contains(where: \.isWhitespace) else { return nil }
            return BrewServiceEnvEntry(key: key, value: String(parts[1]))
        }
    }

    static func parseLaunchctlPrintOutput(_ output: String) -> ProbeOutcome {
        var pid: Int?
        var exitCode: Int?
        var stateValue: String?
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("state = ") {
                stateValue = String(line.dropFirst(8)).lowercased()
            } else if line.hasPrefix("pid = ") {
                pid = Int(line.dropFirst(6).trimmingCharacters(in: .whitespaces))
            } else if line.hasPrefix("last exit code = ") {
                exitCode = Int(line.dropFirst(17).trimmingCharacters(in: .whitespaces))
            }
        }
        if stateValue == "running" || pid != nil { return (.running, pid, exitCode) }
        if let stateValue, !stateValue.isEmpty {
            return ((exitCode ?? 0) != 0 ? .error : .stopped, nil, exitCode)
        }
        return (.unknown, nil, exitCode)
    }

    static func parseLaunchctlListOutput(_ output: String) -> [String: ProbeOutcome] {
        var result: [String: ProbeOutcome] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 3 else { continue }
            let pidStr = cols[0].trimmingCharacters(in: .whitespaces)
            let codeStr = cols[1].trimmingCharacters(in: .whitespaces)
            let label = cols[2].trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty, label != "Label" else { continue }
            if let pid = Int(pidStr), pid > 0 {
                result[label] = (.running, pid, Int(codeStr))
            } else if let code = Int(codeStr), code != 0 {
                result[label] = (.error, nil, code)
            } else {
                result[label] = (.stopped, nil, Int(codeStr))
            }
        }
        return result
    }

    static func extractCustomPlistName(from json: String) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
        if let macosName = extractMacOSServiceName(from: obj["service_name_args"]) {
            return macosName
        }
        return sanitizedPlistName(obj["plist_name"] as? String)
    }

    private static func extractMacOSServiceName(from raw: Any?) -> String? {
        if let dict = raw as? [String: Any] {
            return sanitizedPlistName((dict["macos"] as? String) ?? (dict[":macos"] as? String))
        }
        guard let array = raw as? [Any] else { return nil }
        for element in array {
            if let dict = element as? [String: Any],
                let name = sanitizedPlistName((dict["macos"] as? String) ?? (dict[":macos"] as? String))
            {
                return name
            }
            if let pair = element as? [Any], pair.count >= 2, let key = pair[0] as? String,
                key == "macos" || key == ":macos", let name = sanitizedPlistName(pair[1] as? String)
            {
                return name
            }
        }
        return nil
    }

    private static func sanitizedPlistName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("..")
        else { return nil }
        return trimmed
    }
}
