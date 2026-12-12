import CFNetwork
import Darwin
import Foundation
import Testing
import os

@testable import RackCore

// MARK: - Helpers

private func makeIsolatedTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// MARK: - Parallel-Safe Mock URLProtocol

private final class MockHTTPProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, [Data])

    private static let registry = OSAllocatedUnfairLock(initialState: [String: Handler]())

    static func register(host: String, handler: @escaping Handler) {
        registry.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        _ = registry.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.registry.withLock { $0[host] }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }

        do {
            let (response, chunks) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - 1. CredentialRedactor Tests

@Suite("CredentialRedactor")
struct CredentialRedactorTests {
    @Test("redact masks URL credentials across schemes without false positives")
    func redactURLCredentials() {
        #expect(CredentialRedactor.redact("") == "")

        let input = """
            http://alice:s3cr3t@127.0.0.1:7890
            https://bob:p%40ssword@proxy.corp.example:8443/api?email=test@example.com
            socks5://u:p@127.0.0.1:1080
            http://user:p@ss@proxy.local:8080/path
            http://emptyPass:@127.0.0.1:7890
            git+https://dev:tok123@git.example.com/org/repo.git
            two=http://a:b@h1:80 https://c:d@h2:443
            """
        let redacted = CredentialRedactor.redact(input)

        #expect(redacted.contains("http://***:***@127.0.0.1:7890"))
        #expect(redacted.contains("https://***:***@proxy.corp.example:8443/api?email=test@example.com"))
        #expect(redacted.contains("socks5://***:***@127.0.0.1:1080"))
        #expect(redacted.contains("http://***:***@proxy.local:8080/path"))
        #expect(redacted.contains("http://***:***@127.0.0.1:7890"))
        #expect(redacted.contains("git+https://***:***@git.example.com/org/repo.git"))
        #expect(redacted.contains("two=http://***:***@h1:80 https://***:***@h2:443"))
        #expect(!redacted.contains("s3cr3t"))
        #expect(!redacted.contains("p%40ssword"))
        #expect(!redacted.contains("emptyPass"))

        // Safe non-credential URLs and emails must stay untouched.
        let safe = "https://example.com:8443/path?email=foo@bar.com ssh://git@github.com user@example.com"
        #expect(CredentialRedactor.redact(safe) == safe)
    }

    @Test("redact masks all four protected env vars in shell, quoted, JSON, and YAML forms")
    func redactProtectedEnvVars() {
        let input = """
            export HOMEBREW_GITHUB_API_TOKEN="secret value with \\"quote\\""
            HOMEBREW_DOCKER_REGISTRY_TOKEN='single_secret_123'
            HOMEBREW_GITHUB_PACKAGES_TOKEN = unquoted_pkg_secret; echo done
            GITHUB_TOKEN=raw_token_999
            {"GITHUB_TOKEN": "json_secret_abc", "HOMEBREW_GITHUB_API_TOKEN":"compact_secret"}
            HOMEBREW_DOCKER_REGISTRY_TOKEN: yaml_secret_xyz
            GITHUB_TOKEN=""
            GITHUB_TOKEN=
            SAFE_NEXT_LINE=keep_me
            MY_GITHUB_TOKEN=preserve_different_var
            """
        let redacted = CredentialRedactor.redact(input)

        #expect(redacted.contains(#"export HOMEBREW_GITHUB_API_TOKEN="[REDACTED]""#))
        #expect(redacted.contains("HOMEBREW_DOCKER_REGISTRY_TOKEN='[REDACTED]'"))
        #expect(redacted.contains("HOMEBREW_GITHUB_PACKAGES_TOKEN = [REDACTED]; echo done"))
        #expect(redacted.contains("GITHUB_TOKEN=[REDACTED]"))
        #expect(redacted.contains(#"{"GITHUB_TOKEN": "[REDACTED]", "HOMEBREW_GITHUB_API_TOKEN":"[REDACTED]"}"#))
        #expect(redacted.contains("HOMEBREW_DOCKER_REGISTRY_TOKEN: [REDACTED]"))
        #expect(redacted.contains(#"GITHUB_TOKEN="""#))
        #expect(redacted.contains("SAFE_NEXT_LINE=keep_me"))
        #expect(redacted.contains("MY_GITHUB_TOKEN=preserve_different_var"))

        #expect(!redacted.contains("secret value"))
        #expect(!redacted.contains("single_secret_123"))
        #expect(!redacted.contains("unquoted_pkg_secret"))
        #expect(!redacted.contains("raw_token_999"))
        #expect(!redacted.contains("json_secret_abc"))
        #expect(!redacted.contains("compact_secret"))
        #expect(!redacted.contains("yaml_secret_xyz"))
    }

    @Test("redact masks Authorization Bearer headers, GitHub token prefixes, and is idempotent")
    func redactBearerAndGitHubTokensAndIdempotency() {
        let input = """
            Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig
            authorization: bearer lower_token_42
            {"Authorization": "Bearer json_bearer_tok"}
            tokens: ghp_abc123 gho_def456 ghu_ghi789 ghs_jkl012 ghr_mno345 github_pat_11AAA_bbbCCC
            embedded: https://ghp_inline999@github.com/org/repo
            preserved: custom_ghp_not_a_prefix
            """
        let once = CredentialRedactor.redact(input)
        let twice = CredentialRedactor.redact(once)

        #expect(once == twice)
        #expect(once.contains("Authorization: Bearer [REDACTED]"))
        #expect(once.contains("authorization: bearer [REDACTED]"))
        #expect(once.contains(#"{"Authorization": "Bearer [REDACTED]"}"#))
        #expect(once.contains("tokens: [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED]"))
        #expect(once.contains("embedded: https://[REDACTED]@github.com/org/repo"))
        #expect(once.contains("preserved: custom_ghp_not_a_prefix"))
        #expect(!once.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!once.contains("lower_token_42"))
        #expect(!once.contains("json_bearer_tok"))
        #expect(!once.contains("ghp_abc123"))
        #expect(!once.contains("github_pat_11AAA_bbbCCC"))
    }

    @Test("sanitizeUntrustedText strips ANSI, controls, bidi codepoints, collapses whitespace, and truncates safely")
    func sanitizeUntrustedTextEdgeCases() {
        #expect(CredentialRedactor.sanitizeUntrustedText("") == "")
        #expect(CredentialRedactor.sanitizeUntrustedText("hello", maxLength: 0) == "")
        #expect(CredentialRedactor.sanitizeUntrustedText("hello", maxLength: -3) == "")

        // ANSI CSI + OSC (BEL and ST terminators) + C0/C1 + Bidi + collapsible whitespace.
        let hostile =
            "  \u{1B}[31;1mFast\u{1B}[0m\t\r\n\u{1B}]0;Title\u{07}\u{1B}]8;;https://evil\u{1B}\\CLI\u{00}\u{07}\u{1F}"
            + "\u{7F}\u{80}\u{85}\u{9B}Tool\u{200E}\u{200F}\u{202A}A\u{202E}B\u{2066}C\u{2069}  "
        let cleaned = CredentialRedactor.sanitizeUntrustedText(hostile)
        #expect(cleaned == "Fast CLI ToolABC")

        // Only control/whitespace characters collapse cleanly to empty.
        #expect(CredentialRedactor.sanitizeUntrustedText("\n\t\u{00}\u{202E}\u{1B}[32m   ") == "")

        // Truncation boundaries including multi-scalar grapheme clusters.
        #expect(CredentialRedactor.sanitizeUntrustedText("exact", maxLength: 5) == "exact")
        #expect(CredentialRedactor.sanitizeUntrustedText("abcdef", maxLength: 1) == "…")
        #expect(CredentialRedactor.sanitizeUntrustedText("abcdef", maxLength: 4) == "abc…")

        let emojiText = "👨‍👩‍👧‍👦e\u{0301}🚀abc"
        let truncatedEmoji = CredentialRedactor.sanitizeUntrustedText(emojiText, maxLength: 3)
        #expect(truncatedEmoji == "👨‍👩‍👧‍👦e\u{0301}…")
        #expect(truncatedEmoji.count == 3)
    }
}

// MARK: - 2. DiagnosticsLogger Tests

@Suite("DiagnosticsLogger")
struct DiagnosticsLoggerTests {
    @Test("subsystem routing, correlation ID formatting, and OSLog level emission")
    func subsystemAndOSLogFormatting() throws {
        let root = try makeIsolatedTempDir(prefix: "diag-sub")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)

        let cid = UUID()
        let guiLogger = DiagnosticsLogger(processRole: .gui, correlationID: cid, category: "test", paths: paths)
        let cliLogger = DiagnosticsLogger(processRole: .cli, correlationID: cid, category: "test", paths: paths)
        let mcpLogger = DiagnosticsLogger(processRole: .mcp, correlationID: cid, category: "test", paths: paths)

        #expect(guiLogger.subsystem == "com.chonkybird.cmdrack")
        #expect(cliLogger.subsystem == "com.chonkybird.cmdrack.cli")
        #expect(mcpLogger.subsystem == "com.chonkybird.cmdrack.cli")

        let formatted = guiLogger.formatMessage("Syncing with https://user:pw@proxy:7890 GITHUB_TOKEN=ghp_123456")
        #expect(formatted.contains(cid.uuidString.lowercased()))
        #expect(formatted.contains("https://***:***@proxy:7890"))
        #expect(!formatted.contains("pw@"))
        #expect(!formatted.contains("ghp_123456"))

        let newCID = UUID()
        let derived = guiLogger.withCorrelationID(newCID, category: "derived")
        #expect(derived.correlationID == newCID)
        #expect(derived.category == "derived")
        #expect(derived.subsystem == guiLogger.subsystem)

        // Exercise all log level wrappers cleanly.
        guiLogger.debug("debug message ghp_secret1")
        guiLogger.info("info message")
        guiLogger.notice("notice message")
        guiLogger.warning("warning message")
        guiLogger.error("error message")
        guiLogger.fault("fault message")
    }

    @Test("appendMCPAuditEntry creates 0700 dir / 0600 file, redacts secrets, enforces <4KB, and tolerates bad lines")
    func mcpAuditAppendReadAndTrimming() throws {
        let root = try makeIsolatedTempDir(prefix: "diag-mcp")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let logger = DiagnosticsLogger(processRole: .mcp, paths: paths)

        // Missing file returns empty list gracefully.
        #expect(try logger.readMCPAuditEntries().isEmpty)
        #expect(try logger.readMCPAuditEntries(limit: 0).isEmpty)

        // Append normal entry containing secrets and newlines.
        let cid1 = UUID()
        let entry1 = MCPLogEntry(
            correlationID: cid1,
            tool: "rack_inspect_env",
            ok: true,
            durationMS: 18,
            summary: "Proxy http://admin:hunter2@127.0.0.1:7890\nGITHUB_TOKEN=ghp_topsecret999"
        )
        try logger.appendMCPAuditEntry(entry1)

        let dirStat = UnsafeDarwinBridge.inspectPath(paths.logsDirURL.path)
        #expect(dirStat.exists)
        #expect(dirStat.permissions == 0o700)

        let fileStat = UnsafeDarwinBridge.inspectPath(paths.mcpLogFileURL.path)
        #expect(fileStat.exists)
        #expect(fileStat.permissions == 0o600)

        // Append oversized (> 8 KB) multi-byte entry and confirm < 4096 B single JSONL line.
        let hugeSummary = String(repeating: "日志😀ghp_leak999 ", count: 600)
        let cid2 = UUID()
        let entry2 = MCPLogEntry(
            correlationID: cid2,
            tool: "rack_search_and_classify",
            ok: false,
            durationMS: 42,
            summary: hugeSummary,
            errorCode: "network_error"
        )
        try logger.appendMCPAuditEntry(entry2)

        let rawLines = try String(contentsOf: paths.mcpLogFileURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.isEmpty }
        #expect(rawLines.count == 2)
        for line in rawLines {
            #expect(line.utf8.count + 1 < DiagnosticsLogger.maxAuditEntryBytes)
            #expect(!line.contains("hunter2"))
            #expect(!line.contains("ghp_topsecret999"))
            #expect(!line.contains("ghp_leak999"))
        }

        // Inject a blank line and a malformed trailing line to test tolerant reader.
        try UnsafeDarwinBridge.appendBytesAtomically(
            Data("\n{\"truncated_malformed_json\":\n".utf8),
            toPath: paths.mcpLogFileURL.path,
            permissions: 0o600
        )

        let decodedAll = try logger.readMCPAuditEntries(limit: 10)
        #expect(decodedAll.count == 2)
        #expect(decodedAll[0].correlationID == cid1)
        #expect(decodedAll[0].summary.contains("http://***:***@127.0.0.1:7890"))
        #expect(decodedAll[1].correlationID == cid2)
        #expect(decodedAll[1].truncated == true)
        #expect(decodedAll[1].summary.hasSuffix("…"))

        // Limit returns trailing most-recent entries.
        let latestOnly = try logger.readMCPAuditEntries(limit: 1)
        #expect(latestOnly.count == 1)
        #expect(latestOnly[0].correlationID == cid2)

        // Impossibly tiny budget throws jsonDecodeFailed cleanly.
        #expect(throws: RackError.self) {
            _ = try DiagnosticsLogger.encodeRedactedAuditLine(entry1, maxBytes: 16)
        }
    }

    @Test("mcp.jsonl rotates atomically when exceeding 5 MB while preserving trailing entries and 0600 permissions")
    func mcpAuditLog5MBRotation() throws {
        let root = try makeIsolatedTempDir(prefix: "diag-rotate")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let logger = DiagnosticsLogger(processRole: .mcp, paths: paths)

        try FileManager.default.createDirectory(at: paths.logsDirURL, withIntermediateDirectories: true)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: paths.logsDirURL.path)

        // Build > 5 MB of valid JSONL entries (~2,000 lines * ~2,700 bytes ~= 5.4 MB).
        let encoder = ActionPlan.makeJSONEncoder()
        let padding = String(repeating: "x", count: 2500)
        var bulk = Data()
        bulk.reserveCapacity(5_500_000)

        var lastPreRotationID = UUID()
        for index in 0..<2050 {
            let cid = UUID()
            lastPreRotationID = cid
            let entry = MCPLogEntry(
                correlationID: cid,
                tool: "rack_inventory",
                ok: true,
                durationMS: index,
                summary: "entry-\(index)-\(padding)"
            )
            bulk.append(try encoder.encode(entry))
            bulk.append(0x0A)
        }
        #expect(bulk.count > DiagnosticsLogger.maxAuditLogFileBytes)

        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: paths.mcpLogFileURL.path,
            permissions: 0o600,
            contents: bulk
        )

        // Next append must rotate the > 5 MB log file and retain trailing complete lines + new entry.
        let postRotationID = UUID()
        try logger.appendMCPAuditEntry(
            MCPLogEntry(
                correlationID: postRotationID,
                tool: "rack_plan_action",
                ok: true,
                durationMS: 9,
                summary: "post-rotation-entry"
            )
        )

        let attrs = try FileManager.default.attributesOfItem(atPath: paths.mcpLogFileURL.path)
        let finalSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        #expect(finalSize < DiagnosticsLogger.maxAuditLogFileBytes)
        #expect(finalSize > 1_000_000)
        #expect(UnsafeDarwinBridge.inspectPath(paths.mcpLogFileURL.path).permissions == 0o600)

        let tail = try logger.readMCPAuditEntries(limit: 5)
        #expect(tail.count == 5)
        #expect(tail.last?.correlationID == postRotationID)
        #expect(tail[tail.count - 2].correlationID == lastPreRotationID)

        // Helper edge cases for extractTrailingCompleteLines.
        #expect(
            DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abc\n".utf8), maxBytes: 10) == Data("abc\n".utf8)
        )
        #expect(DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abcdef".utf8), maxBytes: 0).isEmpty)
        #expect(DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abcdef".utf8), maxBytes: 3).isEmpty)
        #expect(DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abc\n".utf8), maxBytes: 2).isEmpty)
    }

    @Test("exportSanitizedDiagnosticArchive writes 0600 redacted archive and rejects symlinks")
    func exportDiagnosticArchiveAndSymlinkGuards() throws {
        let root = try makeIsolatedTempDir(prefix: "diag-export")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let cid = UUID()
        let logger = DiagnosticsLogger(processRole: .gui, correlationID: cid, category: "export", paths: paths)

        logger.info("Diagnostic probe with ghp_oslogsecret777 and http://u:p@127.0.0.1:7890")
        try logger.appendMCPAuditEntry(
            MCPLogEntry(
                correlationID: cid,
                tool: "rack_inspect_env",
                ok: true,
                durationMS: 12,
                summary: "Authorization: Bearer super_secret_bearer_token"
            )
        )

        let exportURL = root.appendingPathComponent("exports/diag.json", isDirectory: false)
        let writtenURL = try logger.exportSanitizedDiagnosticArchive(
            to: exportURL,
            additionalSummaries: [
                "brew_config":
                    "HOMEBREW_GITHUB_API_TOKEN=ghp_brewsecret123\nhttp_proxy=http://alice:pw123@127.0.0.1:7890",
                "vfox_doctor": #"{"ok": true, "GITHUB_TOKEN": "gho_vfoxsecret456"}"#,
            ]
        )

        #expect(writtenURL == exportURL)
        #expect(UnsafeDarwinBridge.inspectPath(exportURL.path).permissions == 0o600)

        let rawExportText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!rawExportText.contains("ghp_oslogsecret777"))
        #expect(!rawExportText.contains("super_secret_bearer_token"))
        #expect(!rawExportText.contains("ghp_brewsecret123"))
        #expect(!rawExportText.contains("pw123"))
        #expect(!rawExportText.contains("gho_vfoxsecret456"))

        let archive = try ActionPlan.makeJSONDecoder().decode(
            SanitizedDiagnosticArchive.self,
            from: Data(rawExportText.utf8)
        )
        #expect(archive.schemaVersion == SanitizedDiagnosticArchive.currentSchemaVersion)
        #expect(archive.appVersion == RackCoreInfo.version)
        #expect(archive.processRole == .gui)
        #expect(archive.correlationID == cid)
        #expect(archive.mcpAuditTail.count == 1)
        #expect(archive.mcpAuditTail[0].summary.contains("Authorization: Bearer [REDACTED]"))
        #expect(archive.additionalSummaries["brew_config"]?.contains("http://***:***@127.0.0.1:7890") == true)

        // Symlink destination must be rejected.
        let decoy = root.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: decoy)
        let symlinkDest = root.appendingPathComponent("link-dest.json")
        try FileManager.default.createSymbolicLink(at: symlinkDest, withDestinationURL: decoy)

        #expect(throws: RackError.self) {
            _ = try logger.exportSanitizedDiagnosticArchive(to: symlinkDest)
        }

        // Symlink mcp.jsonl must be rejected by both read and rotate/append.
        try FileManager.default.removeItem(at: paths.mcpLogFileURL)
        try FileManager.default.createSymbolicLink(at: paths.mcpLogFileURL, withDestinationURL: decoy)
        #expect(throws: RackError.self) {
            _ = try logger.readMCPAuditEntries()
        }
        #expect(throws: RackError.self) {
            try logger.rotateMCPAuditLogIfNeeded()
        }
    }
}

// MARK: - 3. StructuredPipeRunner & InteractiveCommandRunning Tests

private actor MockInteractiveRunner: InteractiveCommandRunning {
    var cancelled = false

    func run(
        _ spec: InteractiveCommandSpec,
        onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
    ) async throws(RackError) -> InteractiveCommandResult {
        await onEvent?(.started(pid: 1234))
        await onEvent?(.exited(exitCode: 0, durationMS: 5))
        return InteractiveCommandResult(exitCode: 0, wasCancelled: false, durationMS: 5)
    }

    func cancelActiveProcess() async {
        cancelled = true
    }
}

@Suite("StructuredPipeRunner")
struct StructuredPipeRunnerTests {
    @Test("isolates stdout and stderr and supports >128 KB output without truncation")
    func stdoutStderrIsolationAndLargeOutput() async throws {
        let root = try makeIsolatedTempDir(prefix: "pipe-io")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = StructuredPipeRunner(processRole: .gui, paths: .isolated(root: root))

        // Write distinct data to stdout and stderr via a temporary executable script.
        let scriptURL = root.appendingPathComponent("emit.sh")
        let script = """
            #!/bin/sh
            printf 'STDOUT_ONLY_LINE\\n'
            printf 'STDERR_ONLY_LINE\\n' >&2
            """
        try Data(script.utf8).write(to: scriptURL)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: scriptURL.path)

        let ioResult = try await runner.run(CommandSpec(executablePath: scriptURL.path))
        #expect(ioResult.exitCode == 0)
        #expect(ioResult.stdoutString == "STDOUT_ONLY_LINE\n")
        #expect(ioResult.stderrString == "STDERR_ONLY_LINE\n")
        #expect(ioResult.durationMS >= 0)

        // Generate 256 KB stdout (> swift-subprocess's 128 KB default) using /bin/dd.
        let largeResult = try await runner.run(
            CommandSpec(
                executablePath: "/bin/dd",
                arguments: ["if=/dev/zero", "bs=1024", "count=256"]
            )
        )
        #expect(largeResult.exitCode == 0)
        #expect(largeResult.stdout.count == 256 * 1024)

        // Exceeding an explicit small outputByteLimit throws RackError.commandFailed.
        await #expect(throws: RackError.self) {
            _ = try await runner.run(
                CommandSpec(
                    executablePath: "/bin/dd",
                    arguments: ["if=/dev/zero", "bs=1024", "count=4"],
                    outputByteLimit: 64
                )
            )
        }
    }

    @Test("accepts configured non-zero exit codes and redacts secrets on command failure")
    func acceptedExitCodesAndFailureRedaction() async throws {
        let root = try makeIsolatedTempDir(prefix: "pipe-exit")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = StructuredPipeRunner(processRole: .cli, paths: .isolated(root: root))

        let scriptURL = root.appendingPathComponent("exit_with_code.sh")
        let script = """
            #!/bin/sh
            printf '{"ok":false,"findings":[]}'
            if [ -n "$2" ]; then
              printf '%s' "$2" >&2
            fi
            exit "$1"
            """
        try Data(script.utf8).write(to: scriptURL)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: scriptURL.path)

        // Exit code 1 allowed when acceptedExitCodes includes 1 (brew vulns / doctor / vfox doctor).
        let tolerated = try await runner.run(
            CommandSpec(
                executablePath: scriptURL.path,
                arguments: ["1", "warning"],
                acceptedExitCodes: [0, 1]
            )
        )
        #expect(tolerated.exitCode == 1)
        #expect(tolerated.stdoutString == #"{"ok":false,"findings":[]}"#)

        // Exit code 2 rejected with redacted command & stderr.
        do {
            _ = try await runner.run(
                CommandSpec(
                    executablePath: scriptURL.path,
                    arguments: ["2", "failed proxy http://user:topsecret@127.0.0.1:7890 ghp_leaked123"]
                )
            )
            Issue.record("Expected RackError.commandFailed for exit code 2")
        } catch {
            guard case let .commandFailed(command, exitCode, stderrSummary) = error else {
                Issue.record("Unexpected RackError: \(error)")
                return
            }
            #expect(exitCode == 2)
            #expect(!command.contains("topsecret"))
            #expect(!command.contains("ghp_leaked123"))
            #expect(!stderrSummary.contains("topsecret"))
            #expect(!stderrSummary.contains("ghp_leaked123"))
            #expect(stderrSummary.contains("http://***:***@127.0.0.1:7890"))
        }

        // Empty stderr non-zero exit produces fallback message.
        do {
            _ = try await runner.run(CommandSpec(executablePath: scriptURL.path, arguments: ["7"]))
            Issue.record("Expected RackError.commandFailed for exit code 7")
        } catch {
            guard case let .commandFailed(_, exitCode, stderrSummary) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(exitCode == 7)
            #expect(stderrSummary.contains("7"))
        }
    }

    @Test("injects Homebrew guard ENV variables, PATH prefix, working directory, and validates specs")
    func envInjectionAndSpecValidation() async throws {
        let root = try makeIsolatedTempDir(prefix: "pipe-env")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let cid = UUID()
        let runner = StructuredPipeRunner(
            processRole: .mcp,
            paths: paths,
            correlationID: cid
        )

        // Attempt to override HOMEBREW_NO_SUDO must be blocked for .mcp / non-interactive runner.
        let envResult = try await runner.run(
            CommandSpec(
                executablePath: "/usr/bin/env",
                environmentAdditions: [
                    "CMDRACK_CUSTOM_FLAG": "yes",
                    "HOMEBREW_NO_SUDO": "0",
                ]
            )
        )
        let envLines = Dictionary(
            uniqueKeysWithValues: envResult.stdoutString
                .split(separator: "\n")
                .compactMap { line -> (String, String)? in
                    guard let eq = line.firstIndex(of: "=") else { return nil }
                    return (String(line[..<eq]), String(line[line.index(after: eq)...]))
                }
        )

        #expect(envLines["CMDRACK_CUSTOM_FLAG"] == "yes")
        #expect(envLines["HOMEBREW_NO_SUDO"] == "1")
        #expect(envLines["HOMEBREW_NO_AUTO_UPDATE"] == "1")
        #expect(envLines["HOMEBREW_LOCK_CONTEXT"]?.contains("CmdRack(mcp,") == true)
        #expect(envLines["HOMEBREW_LOCK_CONTEXT"]?.contains(cid.uuidString.lowercased()) == true)
        let expectedBinPrefix = "\(paths.homebrewPrefixURL.path)/bin:\(paths.homebrewPrefixURL.path)/sbin"
        #expect(envLines["PATH"]?.hasPrefix(expectedBinPrefix) == true)

        // Working directory verification.
        let pwdResult = try await runner.run(
            CommandSpec(executablePath: "/bin/pwd", workingDirectory: root.path)
        )
        let actualPwd = pwdResult.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(URL(fileURLWithPath: actualPwd).resolvingSymlinksInPath() == root.resolvingSymlinksInPath())

        // Spec validation failures.
        await #expect(throws: RackError.self) {
            _ = try await runner.run(CommandSpec(executablePath: "relative/tool"))
        }
        await #expect(throws: RackError.self) {
            _ = try await runner.run(CommandSpec(executablePath: "/bin/echo", outputByteLimit: 0))
        }
        await #expect(throws: RackError.self) {
            _ = try await runner.run(CommandSpec(executablePath: "/bin/echo", timeout: .zero))
        }
        await #expect(throws: RackError.self) {
            _ = try await runner.run(CommandSpec(executablePath: "/nonexistent/cmdrack/binary"))
        }
    }

    @Test("timeout triggers process-group teardown leaving zero orphan grandchildren")
    func timeoutProcessGroupTeardownZeroOrphans() async throws {
        #expect(StructuredPipeRunner.defaultInterruptGracePeriod == .seconds(2))
        #expect(StructuredPipeRunner.defaultTerminateGracePeriod == .seconds(3))

        let root = try makeIsolatedTempDir(prefix: "pipe-timeout")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Default grace periods on a normal child exit rapidly on SIGINT without waiting 2 s.
        let defaultRunner = StructuredPipeRunner(processRole: .gui, paths: .isolated(root: root))
        do {
            _ = try await defaultRunner.run(
                CommandSpec(executablePath: "/bin/sleep", arguments: ["30"], timeout: .milliseconds(150))
            )
            Issue.record("Expected timeout error")
        } catch {
            guard case let .commandFailed(_, exitCode, stderrSummary) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(exitCode == StructuredPipeRunner.timeoutExitCode)
            #expect(stderrSummary.contains("timed out"))
        }

        // 2. Process tree where parent traps SIGINT and spawns a grandchild sleep:
        //    verifies escalation to process-group SIGTERM leaves zero orphan grandchildren.
        let pidFile = root.appendingPathComponent("grandchild.pid")
        let treeScript = root.appendingPathComponent("spawn_tree.sh")
        let script = """
            #!/bin/sh
            trap '' INT
            /bin/sleep 60 &
            CHILD_PID=$!
            printf '%s' "$CHILD_PID" > "$1.tmp"
            /bin/mv "$1.tmp" "$1"
            wait "$CHILD_PID"
            """
        try Data(script.utf8).write(to: treeScript)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: treeScript.path)

        let fastTeardownRunner = StructuredPipeRunner(
            processRole: .gui,
            paths: .isolated(root: root),
            interruptGracePeriod: .milliseconds(150),
            terminateGracePeriod: .milliseconds(250)
        )

        var recordedGrandchildPID: pid_t?
        defer {
            if let pid = recordedGrandchildPID {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }

        do {
            _ = try await fastTeardownRunner.run(
                CommandSpec(
                    executablePath: treeScript.path,
                    arguments: [pidFile.path],
                    timeout: .milliseconds(350)
                )
            )
            Issue.record("Expected timeout error for process tree")
        } catch {
            guard case let .commandFailed(_, exitCode, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(exitCode == StructuredPipeRunner.timeoutExitCode)
        }

        let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let grandchildPID = try #require(pid_t(pidText))
        recordedGrandchildPID = grandchildPID

        // Poll briefly for kernel process table cleanup (typically immediate after SIGTERM).
        var isGone = false
        for _ in 0..<20 {
            if Darwin.kill(grandchildPID, 0) != 0, Darwin.errno == ESRCH {
                isGone = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(isGone, "Grandchild PID \(grandchildPID) survived process-group teardown")
    }

    @Test("task cancellation terminates subprocess and InteractiveCommandRunning contract works")
    func cancellationAndInteractiveProtocol() async throws {
        let root = try makeIsolatedTempDir(prefix: "pipe-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = StructuredPipeRunner(
            processRole: .gui,
            paths: .isolated(root: root),
            interruptGracePeriod: .milliseconds(100),
            terminateGracePeriod: .milliseconds(150)
        )

        let task = Task { () throws -> CommandOutput in
            try await runner.run(
                CommandSpec(executablePath: "/bin/sleep", arguments: ["30"], timeout: .seconds(20))
            )
        }
        try await Task.sleep(for: .milliseconds(120))
        task.cancel()

        await #expect(throws: RackError.self) {
            _ = try await task.value
        }

        let interactive = MockInteractiveRunner()
        let spec = InteractiveCommandSpec(
            engine: .brew,
            taskTitle: "Install jq",
            executablePath: "/opt/homebrew/bin/brew",
            arguments: ["install", "jq"]
        )
        let result = try await interactive.run(spec)
        #expect(result.exitCode == 0)
        #expect(result.wasCancelled == false)
        await interactive.cancelActiveProcess()
        #expect(await interactive.cancelled == true)
    }
}

// MARK: - 4. EphemeralHTTPFetcher Tests

@Suite("EphemeralHTTPFetcher")
struct EphemeralHTTPFetcherTests {
    @Test("timeout tiers and ephemeral proxy dictionary configuration")
    func timeoutTiersAndProxyConfig() {
        #expect(HTTPTimeoutTier.probe.timeoutInterval == 5)
        #expect(HTTPTimeoutTier.apiMetadata.timeoutInterval == 30)
        #expect(HTTPTimeoutTier.largeDownload.timeoutInterval == 300)
        #expect(HTTPTimeoutTier.largeDownload.requestTimeout == 30)
        #expect(HTTPTimeoutTier.largeDownload.resourceTimeout == 300)

        let disabledConfig = EphemeralHTTPFetcher.buildEphemeralConfiguration(
            timeoutTier: .probe,
            proxyConfig: ProxyConfig(mode: .disabled)
        )
        #expect(disabledConfig.urlCache == nil)
        #expect(disabledConfig.httpShouldSetCookies == false)
        #expect(disabledConfig.timeoutIntervalForRequest == 5)
        #expect(disabledConfig.timeoutIntervalForResource == 5)
        #expect((disabledConfig.connectionProxyDictionary?.isEmpty) == true)

        let systemConfig = EphemeralHTTPFetcher.buildEphemeralConfiguration(
            timeoutTier: .apiMetadata,
            proxyConfig: ProxyConfig(mode: .system)
        )
        #expect(systemConfig.connectionProxyDictionary == nil)
        #expect(systemConfig.timeoutIntervalForRequest == 30)

        let manualConfig = EphemeralHTTPFetcher.buildEphemeralConfiguration(
            timeoutTier: .largeDownload,
            proxyConfig: ProxyConfig(
                mode: .manual,
                httpProxy: "http://127.0.0.1:7890",
                httpsProxy: "https://proxy.example.com",
                noProxy: "localhost, 127.0.0.1 , .corp.internal"
            )
        )
        let dict = manualConfig.connectionProxyDictionary
        #expect(dict?[kCFNetworkProxiesHTTPEnable as String] as? Int == 1)
        #expect(dict?[kCFNetworkProxiesHTTPProxy as String] as? String == "127.0.0.1")
        #expect(dict?[kCFNetworkProxiesHTTPPort as String] as? Int == 7890)
        #expect(dict?[kCFNetworkProxiesHTTPSEnable as String] as? Int == 1)
        #expect(dict?[kCFNetworkProxiesHTTPSProxy as String] as? String == "proxy.example.com")
        #expect(dict?[kCFNetworkProxiesHTTPSPort as String] as? Int == 443)
        #expect(
            dict?[kCFNetworkProxiesExceptionsList as String] as? [String] == [
                "localhost", "127.0.0.1", ".corp.internal",
            ]
        )

        // `allProxy` fallback with default HTTP port 80; unsupported socks5 scheme ignored for HTTP/HTTPS dict.
        let fallbackDict = EphemeralHTTPFetcher.buildProxyDictionary(
            from: ProxyConfig(mode: .manual, allProxy: "http://proxy.local")
        )
        #expect(fallbackDict?[kCFNetworkProxiesHTTPPort as String] as? Int == 80)
        #expect(fallbackDict?[kCFNetworkProxiesHTTPSPort as String] as? Int == 80)

        let socksIgnored = EphemeralHTTPFetcher.buildProxyDictionary(
            from: ProxyConfig(mode: .manual, httpProxy: "socks5://127.0.0.1:1080", httpsProxy: "not a url")
        )
        #expect(socksIgnored?.isEmpty == true)

        // Default proxy provider is applied when per-call proxyConfig is nil.
        let fetcher = EphemeralHTTPFetcher(
            defaultProxyProvider: { ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:8888") }
        )
        let resolvedConfig = fetcher.makeSessionConfiguration(timeoutTier: .probe, proxyConfig: nil)
        #expect(resolvedConfig.connectionProxyDictionary?[kCFNetworkProxiesHTTPPort as String] as? Int == 8888)
    }

    @Test("fetch supports 200 OK, 304 ETag If-None-Match, 429/403 rate limits, and redacted errors offline")
    func fetchOfflineProtocolScenarios() async throws {
        let host = "fetch-\(UUID().uuidString.lowercased()).cmdrack.invalid"
        let fetcher = EphemeralHTTPFetcher(
            configurationMutator: { config in
                config.protocolClasses = [MockHTTPProtocol.self]
            }
        )

        defer { MockHTTPProtocol.unregister(host: host) }

        MockHTTPProtocol.register(host: host) { request in
            let url = request.url!
            switch url.path {
            case "/catalog.json":
                if request.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 304,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["ETag": "\"v1\""]
                    )!
                    return (response, [])
                }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": "\"v1\"", "X-Custom": "ok"]
                )!
                return (response, [Data("{\"items\":[1,2,3]}".utf8)])
            case "/rate-429":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 429,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Retry-After": "42"]
                )!
                return (response, [])
            case "/rate-403":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 403,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["X-RateLimit-Remaining": "0"]
                )!
                return (response, [])
            case "/server-500":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 500,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return (response, [])
            default:
                throw URLError(.timedOut)
            }
        }

        // 1. 200 OK
        let catalogURL = try #require(URL(string: "https://\(host)/catalog.json"))
        let okResp = try await fetcher.fetch(
            url: catalogURL,
            headers: ["Accept": "application/json"],
            timeoutTier: .apiMetadata
        )
        #expect(okResp.statusCode == 200)
        #expect(okResp.isNotModified == false)
        #expect(okResp.etag == "\"v1\"")
        #expect(okResp.headerValue(for: "X-Custom") == "ok")
        #expect(okResp.headerValue(for: "x-custom") == "ok")
        #expect(HTTPDownloadProgress(bytesWritten: 10, totalBytesExpected: nil).fractionCompleted == nil)
        #expect(String(decoding: okResp.body, as: UTF8.self) == "{\"items\":[1,2,3]}")

        // 2. 304 Not Modified via If-None-Match
        let notMod = try await fetcher.fetch(url: catalogURL, etag: "\"v1\"", timeoutTier: .apiMetadata)
        #expect(notMod.statusCode == 304)
        #expect(notMod.isNotModified == true)
        #expect(notMod.etag == "\"v1\"")
        #expect(notMod.body.isEmpty)

        // 3. 429 Too Many Requests
        let rate429URL = try #require(URL(string: "https://\(host)/rate-429"))
        do {
            _ = try await fetcher.fetch(url: rate429URL, timeoutTier: .probe)
            Issue.record("Expected rateLimited error")
        } catch {
            #expect(error == .rateLimited(source: host, retryAfter: 42))
        }

        // 4. 403 GitHub rate-limit header
        let rate403URL = try #require(URL(string: "https://\(host)/rate-403"))
        do {
            _ = try await fetcher.fetch(url: rate403URL, timeoutTier: .probe)
            Issue.record("Expected rateLimited error for 403 remaining=0")
        } catch {
            #expect(error == .rateLimited(source: host, retryAfter: nil))
        }

        // 5. 500 Internal Server Error redacts URL credentials.
        let secret500URL = try #require(URL(string: "https://alice:pw999@\(host)/server-500"))
        do {
            _ = try await fetcher.fetch(url: secret500URL, timeoutTier: .probe)
            Issue.record("Expected networkError for HTTP 500")
        } catch {
            guard case let .networkError(detail) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(detail.contains("500"))
            #expect(!detail.contains("pw999"))
        }

        // 6. Transport failure maps to networkError.
        let timeoutURL = try #require(URL(string: "https://\(host)/timeout"))
        await #expect(throws: RackError.self) {
            _ = try await fetcher.fetch(url: timeoutURL, timeoutTier: .probe)
        }
    }

    @Test("streaming download reports progress, checks disk space, enforces 0600, and rejects symlinks")
    func streamingDownloadProgressAndDiskChecks() async throws {
        let root = try makeIsolatedTempDir(prefix: "http-dl")
        defer { try? FileManager.default.removeItem(at: root) }

        let host = "dl-\(UUID().uuidString.lowercased()).cmdrack.invalid"
        defer { MockHTTPProtocol.unregister(host: host) }

        let chunk1 = Data(repeating: 0x41, count: 16_384)
        let chunk2 = Data(repeating: 0x42, count: 16_384)
        let totalSize = chunk1.count + chunk2.count

        MockHTTPProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/pkg.bin" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Length": "\(totalSize)",
                        "ETag": "\"pkg-etag\"",
                    ]
                )!
                return (response, [chunk1, chunk2])
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 404,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (response, [])
        }

        // 1. Successful multi-chunk streaming download with real default disk space check.
        let fetcher = EphemeralHTTPFetcher(
            configurationMutator: { config in
                config.protocolClasses = [MockHTTPProtocol.self]
            }
        )
        let destURL = root.appendingPathComponent("downloads/homebrew.pkg")
        let recordedProgress = OSAllocatedUnfairLock(initialState: [HTTPDownloadProgress]())
        let pkgURL = try #require(URL(string: "https://\(host)/pkg.bin"))

        let result = try await fetcher.download(
            url: pkgURL,
            to: destURL,
            headers: ["User-Agent": "CmdRackTests"],
            minimumRequiredBytes: Int64(totalSize),
            timeoutTier: .largeDownload
        ) { progress in
            recordedProgress.withLock { $0.append(progress) }
        }

        #expect(result.fileURL == destURL)
        #expect(result.statusCode == 200)
        #expect(result.etag == "\"pkg-etag\"")
        #expect(result.bytesWritten == Int64(totalSize))
        #expect(UnsafeDarwinBridge.inspectPath(destURL.path).permissions == 0o600)
        #expect(try Data(contentsOf: destURL) == chunk1 + chunk2)

        let events = recordedProgress.withLock { $0 }
        #expect(!events.isEmpty)
        #expect(events.last?.bytesWritten == Int64(totalSize))
        #expect(events.last?.fractionCompleted == 1.0)

        // Re-downloading over an existing file atomically replaces it.
        let overwriteResult = try await fetcher.download(url: pkgURL, to: destURL)
        #expect(overwriteResult.bytesWritten == Int64(totalSize))

        // 2. Pre-flight insufficient disk space fails BEFORE hitting network.
        let lowDiskFetcher = EphemeralHTTPFetcher(
            configurationMutator: { $0.protocolClasses = [MockHTTPProtocol.self] },
            diskSpaceChecker: { _ in 1_024 }
        )
        let preflightDest = root.appendingPathComponent("downloads/too-big.pkg")
        await #expect(throws: RackError.self) {
            _ = try await lowDiskFetcher.download(
                url: pkgURL,
                to: preflightDest,
                minimumRequiredBytes: 100_000
            )
        }
        #expect(!FileManager.default.fileExists(atPath: preflightDest.path))

        // 3. Mid-stream Content-Length disk space check rejects oversized response.
        await #expect(throws: RackError.self) {
            _ = try await lowDiskFetcher.download(
                url: pkgURL,
                to: preflightDest,
                minimumRequiredBytes: nil
            )
        }

        // 4. Non-2xx status fails cleanly.
        let missingURL = try #require(URL(string: "https://\(host)/missing"))
        await #expect(throws: RackError.self) {
            _ = try await fetcher.download(url: missingURL, to: root.appendingPathComponent("downloads/missing.pkg"))
        }

        // 5. Symlink destination rejected with configSymlinkDetected.
        let symlinkDest = root.appendingPathComponent("downloads/link.pkg")
        try FileManager.default.createSymbolicLink(at: symlinkDest, withDestinationURL: destURL)
        do {
            _ = try await fetcher.download(url: pkgURL, to: symlinkDest)
            Issue.record("Expected configSymlinkDetected")
        } catch {
            guard case .configSymlinkDetected = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }

        // 6. Disk space checker error propagates cleanly and task cancellation aborts download.
        let failingDiskFetcher = EphemeralHTTPFetcher(
            configurationMutator: { $0.protocolClasses = [MockHTTPProtocol.self] },
            diskSpaceChecker: { _ in throw URLError(.cannotOpenFile) }
        )
        await #expect(throws: RackError.self) {
            _ = try await failingDiskFetcher.download(
                url: pkgURL,
                to: root.appendingPathComponent("downloads/err-disk.pkg"),
                minimumRequiredBytes: 100
            )
        }
        await #expect(throws: RackError.self) {
            _ = try await failingDiskFetcher.download(
                url: pkgURL,
                to: root.appendingPathComponent("downloads/err-disk2.pkg"),
                minimumRequiredBytes: nil
            )
        }

        let cancelledTask = Task { () throws -> HTTPDownloadResult in
            try await fetcher.download(
                url: pkgURL,
                to: root.appendingPathComponent("downloads/cancelled.pkg")
            )
        }
        cancelledTask.cancel()
        _ = try? await cancelledTask.value
    }
}

// MARK: - 5. RackEventBus & EngineCoordinator Tests

@Suite("RackEventBus & EngineCoordinator")
struct EventBusAndCoordinatorTests {
    @Test("RackEventBus broadcasts to multiple subscribers and cleans up on cancellation")
    func eventBusMultiSubscriberAndCleanup() async throws {
        let bus = RackEventBus()
        let now = Date()
        let expectedEvents: [RackDomainEvent] = [
            .caskInventoryChanged(CaskInventoryChanged(installedTokens: ["keka"], timestamp: now)),
            .brewInventoryChanged(timestamp: now),
            .vfoxInventoryChanged(plugin: "nodejs", timestamp: now),
            .catalogUpdated(source: .brewFormula, recordCount: 42, timestamp: now),
            .diagnosticsUpdated(source: .brewDoctor, ok: true, timestamp: now),
            .proxyConfigChanged(mode: .manual, timestamp: now),
            .shellConfigChanged(timestamp: now),
            .preferencesChanged(viewMode: .advanced, timestamp: now),
            .networkStatusChanged(isOnline: false, timestamp: now),
        ]

        // Subscriber A reads all events and exits its scope (deallocating AsyncStream).
        let readerA = Task { () -> [RackDomainEvent] in
            let streamA = await bus.subscribe()
            var received: [RackDomainEvent] = []
            for await event in streamA {
                received.append(event)
                if received.count == expectedEvents.count {
                    break
                }
            }
            return received
        }

        // Subscriber B stays suspended awaiting events until explicitly cancelled.
        let readerB = Task { () -> [RackDomainEvent] in
            let streamB = await bus.subscribe()
            var received: [RackDomainEvent] = []
            for await event in streamB {
                received.append(event)
            }
            return received
        }

        // Wait for both subscribers to register before publishing.
        var bothSubscribed = false
        for _ in 0..<40 {
            if await bus.subscriberCount == 2 {
                bothSubscribed = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(bothSubscribed)

        for event in expectedEvents {
            await bus.publish(event)
        }

        let gotA = await readerA.value
        #expect(gotA == expectedEvents)

        // Cancel subscriber B while suspended on the stream.
        readerB.cancel()
        let gotB = await readerB.value
        #expect(gotB.count <= expectedEvents.count)

        // Both subscribers should be cleaned up automatically via onTermination.
        var cleanedUp = false
        for _ in 0..<40 {
            if await bus.subscriberCount == 0 {
                cleanedUp = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(cleanedUp)

        // finishAll completes remaining subscribers cleanly.
        let streamC = await bus.subscribe()
        #expect(await bus.subscriberCount == 1)
        await bus.finishAll()
        #expect(await bus.subscriberCount == 0)

        var cCount = 0
        for await _ in streamC {
            cCount += 1
        }
        #expect(cCount == 0)
    }

    @Test("EngineCoordinator enforces per-engine mutex, allows cross-engine parallelism, and broadcasts lifecycle")
    func coordinatorMutexLifecycleAndConcurrency() async throws {
        let bus = RackEventBus()
        let coordinator = EngineCoordinator(eventBus: bus)
        let eventStream = await bus.subscribe()

        let collector = Task { () -> [ActiveTaskSnapshot?] in
            var snapshots: [ActiveTaskSnapshot?] = []
            for await event in eventStream {
                if case let .activeTaskChanged(snapshot) = event {
                    snapshots.append(snapshot)
                    if snapshots.count == 4 {
                        break
                    }
                }
            }
            return snapshots
        }

        // Hold .brew lock while testing concurrent rejection on .brew AND parallel success on .vfox.
        let brewTask = Task { () throws -> String in
            try await coordinator.runExclusive(
                engine: .brew,
                title: "Install ripgrep",
                target: "ripgrep",
                requiresElevation: false
            ) { snapshot in
                #expect(snapshot.engine == .brew)
                try? await Task.sleep(for: .milliseconds(120))
                return "brew-ok"
            }
        }

        // Wait until .brew task has acquired its slot.
        var brewAcquired = false
        for _ in 0..<40 {
            if await coordinator.activeTask(for: .brew) != nil {
                brewAcquired = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(brewAcquired)
        #expect(await coordinator.hasAnyActiveTask == true)

        // Concurrent write on .brew must throw RackError.engineBusy.
        do {
            _ = try await coordinator.runExclusive(engine: .brew, title: "Upgrade jq") { _ in
                "should-not-run"
            }
            Issue.record("Expected RackError.engineBusy for concurrent .brew write")
        } catch {
            #expect(error == .engineBusy(engine: "brew", activeTask: "Install ripgrep"))
        }

        // Independent engine (.vfox) must execute concurrently without blocking on .brew.
        let vfoxResult = try await coordinator.runExclusive(engine: .vfox, title: "Install nodejs 22") { _ in
            "vfox-ok"
        }
        #expect(vfoxResult == "vfox-ok")

        let brewResult = try await brewTask.value
        #expect(brewResult == "brew-ok")
        #expect(await coordinator.hasAnyActiveTask == false)
        #expect(await coordinator.allActiveTasks().isEmpty)

        let lifecycleEvents = await collector.value
        #expect(lifecycleEvents.count == 4)
        #expect(lifecycleEvents.first??.title == "Install ripgrep")
        #expect(lifecycleEvents.last! == nil)

        // Error inside operation must still release the engine lock cleanly.
        await #expect(throws: RackError.self) {
            _ = try await coordinator.runExclusive(engine: .brew, title: "Failing op") { _ throws(RackError) -> Int in
                throw .networkError(detail: "offline")
            }
        }
        #expect(await coordinator.activeTask(for: .brew) == nil)

        // Mismatched endTask ignores stale snapshots safely.
        let activeSnap = try await coordinator.beginTask(engine: .vfox, title: "Hold vfox")
        await coordinator.endTask(ActiveTaskSnapshot(engine: .vfox, title: "Stale"))
        #expect(await coordinator.activeTask(for: .vfox)?.taskID == activeSnap.taskID)
        await coordinator.endTask(activeSnap)
        #expect(await coordinator.activeTask(for: .vfox) == nil)
    }

    @Test("EngineCoordinator stress test under parallel task contention (TSan)")
    func coordinatorContentionStressTest() async {
        let coordinator = EngineCoordinator()
        let activeCounter = OSAllocatedUnfairLock(
            initialState: (current: 0, maxObserved: 0, successes: 0, busyCount: 0))

        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<24 {
                group.addTask {
                    do {
                        _ = try await coordinator.runExclusive(engine: .brew, title: "Task \(idx)") { _ in
                            activeCounter.withLock { state in
                                state.current += 1
                                state.maxObserved = max(state.maxObserved, state.current)
                            }
                            try? await Task.sleep(for: .milliseconds(10))
                            activeCounter.withLock { state in
                                state.current -= 1
                                state.successes += 1
                            }
                        }
                    } catch RackError.engineBusy {
                        activeCounter.withLock { $0.busyCount += 1 }
                    } catch {
                        Issue.record("Unexpected error: \(error)")
                    }
                }
            }
        }

        let summary = activeCounter.withLock { $0 }
        #expect(summary.maxObserved == 1)
        #expect(summary.current == 0)
        #expect(summary.successes >= 1)
        #expect(summary.successes + summary.busyCount == 24)
        #expect(await coordinator.hasAnyActiveTask == false)
    }
}
