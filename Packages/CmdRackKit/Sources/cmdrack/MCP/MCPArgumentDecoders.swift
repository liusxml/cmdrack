import MCP

/// Strict typed argument decoders for CmdRack's 4 MCP tools.
enum MCPArgumentDecoders {
    static func requiredString(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> String {
        guard let value = arguments[key] else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Missing required argument '\(key)'.",
                recovery: "Provide a string value for '\(key)'."
            )
        }
        guard let str = value.stringValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be a string.",
                recovery: "Pass a JSON string for '\(key)'."
            )
        }
        return str
    }

    static func optionalString(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> String? {
        guard let value = arguments[key], !value.isNull else { return nil }
        guard let str = value.stringValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be a string.",
                recovery: "Pass a JSON string or omit '\(key)'."
            )
        }
        return str
    }

    static func optionalBool(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> Bool? {
        guard let value = arguments[key], !value.isNull else { return nil }
        guard let flag = value.boolValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be a boolean.",
                recovery: "Pass true, false, or omit '\(key)'."
            )
        }
        return flag
    }

    static func optionalInt(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> Int? {
        guard let value = arguments[key], !value.isNull else { return nil }
        guard let number = value.intValue else {
            throw CLIValidationFailure(
                code: "invalid_arguments",
                message: "Argument '\(key)' must be an integer.",
                recovery: "Pass an integer or omit '\(key)'."
            )
        }
        return number
    }

    static func requiredStringArray(
        _ arguments: [String: Value],
        key: String
    ) throws(CLIValidationFailure) -> [String] {
        guard let value = arguments[key] else {
            throw CLIValidationFailure(
                code: "invalid_target",
                message: "Missing required argument '\(key)'.",
                recovery: "Provide a non-empty array of target package or SDK names."
            )
        }
        guard let rawArray = value.arrayValue else {
            throw CLIValidationFailure(
                code: "invalid_target",
                message: "Argument '\(key)' must be an array of strings.",
                recovery: "Pass a JSON array of target names."
            )
        }
        var strings: [String] = []
        strings.reserveCapacity(rawArray.count)
        for element in rawArray {
            guard let text = element.stringValue else {
                throw CLIValidationFailure(
                    code: "invalid_target",
                    message: "Every item in '\(key)' must be a string.",
                    recovery: "Ensure all target names are JSON strings."
                )
            }
            strings.append(text)
        }
        return strings
    }
}
