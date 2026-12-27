import Foundation

extension BrewService {

    // MARK: - Serial Streaming Catalog Sync

    internal static let catalogSyncSerializers = PathAsyncFIFOSerializerTable()

    /// Serially downloads and streams `cask.json` followed by `formula.json` into `CatalogStore`
    /// using an incremental top-level JSON array byte framer (`65_536`-byte reads, `200`-record batches),
    /// domain-bound `ETag`/`If-None-Match` (`304 Not Modified`), and `StateStore.brewCatalogCooldownSeconds()`.
    @discardableResult
    public func syncCatalog(
        force: Bool = false,
        apiDomainOverride: String? = nil,
        proxyConfig: ProxyConfig? = nil,
        batchSize: Int = BrewService.defaultBatchSize,
        chunkSize: Int = BrewService.streamReadChunkSize
    ) async throws(RackError) -> BrewCatalogSyncReport {
        let serializer = Self.catalogSyncSerializers.serializer(for: paths.catalogDBURL)
        return try await serializer.withLock { () async throws(RackError) in
            let totalClock = ContinuousClock()
            let totalStart = totalClock.now
            let domain = self.resolvedAPIDomain(override: apiDomainOverride)
            let resolvedProxy = try self.resolveProxyConfig(explicit: proxyConfig)

            // Strict serial ingestion: `cask.json` first, then `formula.json`.
            let caskResult = try await self.syncCatalogSource(
                kind: .cask,
                source: .brewCask,
                filename: "cask.json",
                apiDomain: domain,
                force: force,
                proxyConfig: resolvedProxy,
                batchSize: max(1, batchSize),
                chunkSize: max(1, chunkSize)
            )
            let formulaResult = try await self.syncCatalogSource(
                kind: .formula,
                source: .brewFormula,
                filename: "formula.json",
                apiDomain: domain,
                force: force,
                proxyConfig: resolvedProxy,
                batchSize: max(1, batchSize),
                chunkSize: max(1, chunkSize)
            )

            let totalDurationMS = Self.milliseconds(from: totalStart.duration(to: totalClock.now))
            return BrewCatalogSyncReport(
                apiDomain: domain,
                cask: caskResult,
                formula: formulaResult,
                durationMS: totalDurationMS
            )
        }
    }

    // MARK: - Streaming JSON Array Framing (Internal for Direct Unit Testing)

    /// Streams top-level JSON objects from a UTF-8 JSON array file by reading `chunkSize`-byte chunks
    /// via `FileHandle.read(upToCount:)`, emitting each object's exact UTF-8 `Data` slice without
    /// ever loading or decoding the full array into memory.
    internal static func streamTopLevelJSONObjects(
        from fileURL: URL,
        source: String,
        chunkSize: Int = BrewService.streamReadChunkSize,
        onObject: (Data) throws -> Void
    ) throws(RackError) {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }
        defer { try? handle.close() }

        enum FramerState {
            case beforeArray
            case expectElementOrEnd
            case expectCommaOrEnd
            case expectElement
            case inObject
            case afterArray
        }

        let effectiveChunkSize = max(1, chunkSize)
        var state: FramerState = .beforeArray
        var bomResolved = false
        var bomBuffer: [UInt8] = []
        bomBuffer.reserveCapacity(3)
        var braceDepth = 0
        var inString = false
        var escaping = false
        var currentObjectBytes: [UInt8] = []
        currentObjectBytes.reserveCapacity(4096)

        func processBytes(_ bytes: [UInt8], startingAt startIndex: Int) throws(RackError) {
            var index = startIndex
            var objectSliceStart: Int? = (state == .inObject) ? index : nil

            while index < bytes.count {
                let byte = bytes[index]
                switch state {
                case .beforeArray:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x5B {  // '['
                        state = .expectElementOrEnd
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(source: source, detail: "Expected '[' at start of JSON array.")
                    }

                case .expectElementOrEnd:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x5D {  // ']'
                        state = .afterArray
                        index += 1
                    } else if byte == 0x7B {  // '{'
                        state = .inObject
                        braceDepth = 1
                        inString = false
                        escaping = false
                        currentObjectBytes.removeAll(keepingCapacity: true)
                        objectSliceStart = index
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(source: source, detail: "Expected '{' or ']' inside JSON array.")
                    }

                case .expectCommaOrEnd:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x2C {  // ','
                        state = .expectElement
                        index += 1
                    } else if byte == 0x5D {  // ']'
                        state = .afterArray
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(
                            source: source,
                            detail: "Expected ',' or ']' after JSON object in array."
                        )
                    }

                case .expectElement:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else if byte == 0x7B {  // '{'
                        state = .inObject
                        braceDepth = 1
                        inString = false
                        escaping = false
                        currentObjectBytes.removeAll(keepingCapacity: true)
                        objectSliceStart = index
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(
                            source: source,
                            detail: "Expected '{' after ',' in JSON array."
                        )
                    }

                case .inObject:
                    if inString {
                        if escaping {
                            escaping = false
                        } else if byte == 0x5C {  // '\'
                            escaping = true
                        } else if byte == 0x22 {  // '"'
                            inString = false
                        }
                    } else if byte == 0x22 {  // '"'
                        inString = true
                    } else if byte == 0x7B {  // '{'
                        braceDepth += 1
                    } else if byte == 0x7D {  // '}'
                        braceDepth -= 1
                        if braceDepth == 0 {
                            if let start = objectSliceStart {
                                currentObjectBytes.append(contentsOf: bytes[start...index])
                            }
                            objectSliceStart = nil
                            let objectData = Data(currentObjectBytes)
                            currentObjectBytes.removeAll(keepingCapacity: true)
                            do {
                                try onObject(objectData)
                            } catch let rackError as RackError {
                                throw rackError
                            } catch {
                                throw .jsonDecodeFailed(source: source, detail: error.localizedDescription)
                            }
                            state = .expectCommaOrEnd
                        }
                    }
                    index += 1

                case .afterArray:
                    if isJSONWhitespace(byte) {
                        index += 1
                    } else {
                        throw .jsonDecodeFailed(
                            source: source,
                            detail: "Unexpected trailing byte after closing ']' of JSON array."
                        )
                    }
                }
            }

            if state == .inObject, let start = objectSliceStart, start < bytes.count {
                currentObjectBytes.append(contentsOf: bytes[start..<bytes.count])
            }
        }

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: effectiveChunkSize)
            } catch {
                throw .ioError(path: fileURL.path, detail: error.localizedDescription)
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }

            let bytes = [UInt8](chunk)
            var startIndex = 0

            if !bomResolved {
                let needed = 3 - bomBuffer.count
                let take = min(needed, bytes.count)
                bomBuffer.append(contentsOf: bytes[0..<take])
                startIndex = take
                if bomBuffer.count < 3 {
                    continue
                }
                bomResolved = true
                let isBOM = bomBuffer[0] == 0xEF && bomBuffer[1] == 0xBB && bomBuffer[2] == 0xBF
                if !isBOM {
                    try processBytes(bomBuffer, startingAt: 0)
                }
                bomBuffer.removeAll(keepingCapacity: false)
            }

            if startIndex < bytes.count {
                try processBytes(bytes, startingAt: startIndex)
            }
        }

        if !bomResolved && !bomBuffer.isEmpty {
            try processBytes(bomBuffer, startingAt: 0)
        }

        guard state == .afterArray else {
            throw .jsonDecodeFailed(source: source, detail: "Unexpected end of stream before closing ']'.")
        }
    }

}
