import Foundation

/// Byte-level JSON object scanner and RFC 7797 (`b64: false`) `PS512` JWS envelope verifier.
/// Avoids allocating a full Foundation DOM for the 16+ MB Homebrew internal packages payload.
enum BrewJSONByteScanner {
    private static let homebrewKeyID = "homebrew-1"

    /// Verifies a Homebrew General JSON Serialization JWS (`b64: false`, `alg: PS512`, `kid: homebrew-1`)
    /// and returns the unescaped UTF-8 payload bytes strictly before any database mutation.
    static func verifyAndExtractJWSPayload(jwsData: Data, publicKeyPEM: Data) throws(RackError) -> Data {
        let source = "packages.jws.json"
        let envelopeRanges: [String: Range<Int>]
        do {
            envelopeRanges = try topLevelObjectRanges(in: jwsData, source: source)
        } catch {
            throw .pkgSignatureInvalid(detail: "Malformed JWS envelope.")
        }
        guard let payloadRange = envelopeRanges["payload"], let signaturesRange = envelopeRanges["signatures"] else {
            throw .pkgSignatureInvalid(detail: "JWS envelope is missing 'payload' or 'signatures'.")
        }
        let payloadBytes: Data
        do {
            let (decoded, _) = try readUnescapedString(
                in: jwsData, base: jwsData.startIndex, from: payloadRange.lowerBound,
                end: payloadRange.upperBound, source: source
            )
            payloadBytes = decoded
        } catch {
            throw .pkgSignatureInvalid(detail: "JWS 'payload' must be a valid JSON string.")
        }

        struct ProtectedHeader: Decodable {
            let alg: String?
            let b64: Bool?
            let crit: [String]?
        }
        guard
            let signatures = try? JSONSerialization.jsonObject(
                with: slice(jwsData, range: signaturesRange), options: []
            ) as? [[String: Any]],
            let entry = signatures.first(where: {
                ($0["header"] as? [String: Any])?["kid"] as? String == homebrewKeyID
            }),
            let protectedB64 = entry["protected"] as? String,
            let signatureB64 = entry["signature"] as? String,
            let protectedData = base64URLDecode(protectedB64),
            let protectedHeader = try? JSONDecoder().decode(ProtectedHeader.self, from: protectedData),
            protectedHeader.alg == "PS512",
            protectedHeader.b64 == false,
            protectedHeader.crit == ["b64"],
            let signatureBytes = base64URLDecode(signatureB64),
            !signatureBytes.isEmpty
        else {
            throw .pkgSignatureInvalid(
                detail: "Missing or invalid homebrew-1 PS512 (b64:false, crit:['b64']) JWS signature."
            )
        }

        var signingInput = Data(capacity: protectedB64.utf8.count + 1 + payloadBytes.count)
        signingInput.append(contentsOf: protectedB64.utf8)
        signingInput.append(0x2E)
        signingInput.append(payloadBytes)
        guard
            UnsafeDarwinBridge.verifyRSAPSSSHA512Signature(
                publicKeyPEM: publicKeyPEM, signingInput: signingInput, signature: signatureBytes
            )
        else {
            throw .pkgSignatureInvalid(detail: "Homebrew packages JWS PS512 signature verification failed.")
        }
        return payloadBytes
    }

    static func topLevelObjectRanges(in data: Data, source: String) throws(RackError) -> [String: Range<Int>] {
        var ranges: [String: Range<Int>] = [:]
        do {
            try forEachObjectEntry(in: data, objectRange: 0..<data.count, source: source) { key, valueRange in
                ranges[key] = valueRange
            }
        } catch let error as RackError {
            throw error
        } catch {
            throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
        }
        return ranges
    }

    static func forEachObjectEntry(
        in data: Data,
        objectRange: Range<Int>,
        source: String,
        body: (_ key: String, _ valueRange: Range<Int>) throws -> Void
    ) throws {
        let base = data.startIndex
        let end = objectRange.upperBound
        var cursor = skipWhitespace(in: data, base: base, from: objectRange.lowerBound, end: end)
        guard cursor < end, data[base + cursor] == 0x7B else {
            throw RackError.jsonDecodeFailed(source: source, detail: "Expected JSON object '{'.")
        }
        cursor = skipWhitespace(in: data, base: base, from: cursor + 1, end: end)
        if cursor < end, data[base + cursor] == 0x7D { return }

        while cursor < end {
            guard data[base + cursor] == 0x22 else {
                throw RackError.jsonDecodeFailed(source: source, detail: "Expected quoted JSON object key.")
            }
            let (keyBytes, afterKey) = try readUnescapedString(
                in: data, base: base, from: cursor, end: end, source: source)
            guard let key = String(data: keyBytes, encoding: .utf8) else {
                throw RackError.jsonDecodeFailed(source: source, detail: "Object key is not valid UTF-8.")
            }
            cursor = skipWhitespace(in: data, base: base, from: afterKey, end: end)
            guard cursor < end, data[base + cursor] == 0x3A else {
                throw RackError.jsonDecodeFailed(source: source, detail: "Expected ':' after JSON object key.")
            }
            let valueStart = skipWhitespace(in: data, base: base, from: cursor + 1, end: end)
            let valueEnd = try scanValueEnd(in: data, base: base, from: valueStart, end: end, source: source)
            try body(key, valueStart..<valueEnd)
            cursor = skipWhitespace(in: data, base: base, from: valueEnd, end: end)
            guard cursor < end else {
                throw RackError.jsonDecodeFailed(source: source, detail: "Unterminated JSON object.")
            }
            if data[base + cursor] == 0x7D { return }
            guard data[base + cursor] == 0x2C else {
                throw RackError.jsonDecodeFailed(source: source, detail: "Expected ',' or '}' in JSON object.")
            }
            cursor = skipWhitespace(in: data, base: base, from: cursor + 1, end: end)
        }
        throw RackError.jsonDecodeFailed(source: source, detail: "Unterminated JSON object.")
    }

    static func slice(_ data: Data, range: Range<Int>) -> Data {
        let base = data.startIndex
        return data[(base + range.lowerBound)..<(base + range.upperBound)]
    }

    static func readUnescapedString(
        in data: Data,
        base: Data.Index,
        from start: Int,
        end: Int,
        source: String
    ) throws(RackError) -> (Data, Int) {
        guard start < end, data[base + start] == 0x22 else {
            throw .jsonDecodeFailed(source: source, detail: "Expected opening quote for JSON string.")
        }
        var output = Data()
        var index = start + 1
        var runStart = index
        while index < end {
            let byte = data[base + index]
            if byte == 0x22 {
                if runStart < index { output.append(data[(base + runStart)..<(base + index)]) }
                return (output, index + 1)
            }
            if byte == 0x5C {
                if runStart < index { output.append(data[(base + runStart)..<(base + index)]) }
                index += 1
                guard index < end else {
                    throw .jsonDecodeFailed(source: source, detail: "Truncated escape sequence in JSON string.")
                }
                let esc = data[base + index]
                switch esc {
                case 0x22, 0x5C, 0x2F: output.append(esc)
                case 0x62: output.append(0x08)
                case 0x66: output.append(0x0C)
                case 0x6E: output.append(0x0A)
                case 0x72: output.append(0x0D)
                case 0x74: output.append(0x09)
                case 0x75:
                    let (bytes, next) = try decodeUnicodeEscape(
                        in: data, base: base, from: index + 1, end: end, source: source)
                    output.append(contentsOf: bytes)
                    index = next
                    runStart = index
                    continue
                default:
                    throw .jsonDecodeFailed(source: source, detail: "Invalid escape sequence in JSON string.")
                }
                index += 1
                runStart = index
                continue
            }
            index += 1
        }
        throw .jsonDecodeFailed(source: source, detail: "Unterminated JSON string.")
    }

    static func base64URLDecode(_ raw: String) -> Data? {
        guard !raw.isEmpty else { return nil }
        var normalized = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { normalized.append(String(repeating: "=", count: 4 - remainder)) }
        return Data(base64Encoded: normalized)
    }

    private static func skipWhitespace(in data: Data, base: Data.Index, from start: Int, end: Int) -> Int {
        var index = start
        while index < end, [0x20, 0x09, 0x0A, 0x0D].contains(data[base + index]) { index += 1 }
        return index
    }

    private static func scanValueEnd(
        in data: Data,
        base: Data.Index,
        from start: Int,
        end: Int,
        source: String
    ) throws(RackError) -> Int {
        guard start < end else { throw .jsonDecodeFailed(source: source, detail: "Unexpected end of JSON value.") }
        let first = data[base + start]
        if first == 0x22 { return try skipString(in: data, base: base, from: start, end: end, source: source) }
        if first == 0x7B || first == 0x5B {
            var depth = 0
            var index = start
            while index < end {
                let byte = data[base + index]
                if byte == 0x22 {
                    index = try skipString(in: data, base: base, from: index, end: end, source: source)
                    continue
                }
                if byte == 0x7B || byte == 0x5B { depth += 1 }
                if byte == 0x7D || byte == 0x5D {
                    depth -= 1
                    if depth == 0 { return index + 1 }
                }
                index += 1
            }
            throw .jsonDecodeFailed(source: source, detail: "Unterminated JSON container.")
        }
        var index = start
        while index < end, ![0x2C, 0x7D, 0x5D, 0x20, 0x09, 0x0A, 0x0D].contains(data[base + index]) { index += 1 }
        return index
    }

    private static func skipString(
        in data: Data,
        base: Data.Index,
        from start: Int,
        end: Int,
        source: String
    ) throws(RackError) -> Int {
        var index = start + 1
        while index < end {
            let byte = data[base + index]
            if byte == 0x5C {
                index += 2
                continue
            }
            if byte == 0x22 { return index + 1 }
            index += 1
        }
        throw .jsonDecodeFailed(source: source, detail: "Unterminated JSON string.")
    }

    private static func decodeUnicodeEscape(
        in data: Data,
        base: Data.Index,
        from start: Int,
        end: Int,
        source: String
    ) throws(RackError) -> ([UInt8], Int) {
        guard start + 4 <= end, let unit = parseHexUInt16(in: data, base: base, from: start) else {
            throw .jsonDecodeFailed(source: source, detail: "Invalid \\uXXXX escape in JSON string.")
        }
        var next = start + 4
        let scalarValue: UInt32
        if (0xD800...0xDBFF).contains(unit) {
            guard next + 6 <= end, data[base + next] == 0x5C, data[base + next + 1] == 0x75,
                let low = parseHexUInt16(in: data, base: base, from: next + 2), (0xDC00...0xDFFF).contains(low)
            else {
                throw .jsonDecodeFailed(source: source, detail: "Invalid UTF-16 surrogate pair in JSON string.")
            }
            scalarValue = 0x10000 + ((UInt32(unit - 0xD800) << 10) | UInt32(low - 0xDC00))
            next += 6
        } else {
            scalarValue = UInt32(unit)
        }
        guard let scalar = UnicodeScalar(scalarValue) else {
            throw .jsonDecodeFailed(source: source, detail: "Invalid Unicode scalar in JSON string.")
        }
        return (Array(String(scalar).utf8), next)
    }

    private static func parseHexUInt16(in data: Data, base: Data.Index, from start: Int) -> UInt16? {
        var value: UInt16 = 0
        for offset in 0..<4 {
            let byte = data[base + start + offset]
            let digit: UInt16
            switch byte {
            case 0x30...0x39: digit = UInt16(byte - 0x30)
            case 0x41...0x46: digit = UInt16(byte - 0x41 + 10)
            case 0x61...0x66: digit = UInt16(byte - 0x61 + 10)
            default: return nil
            }
            value = (value << 4) | digit
        }
        return value
    }
}
