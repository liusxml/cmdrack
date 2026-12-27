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
    enum Behavior: Sendable {
        case immediate(HTTPURLResponse, [Data])
        case redirect(HTTPURLResponse, to: URLRequest)
        case holdUntilCancelled(HTTPURLResponse, [Data], onStarted: @Sendable () -> Void)
    }

    typealias Handler = @Sendable (URLRequest) throws -> Behavior

    private static let registry = OSAllocatedUnfairLock(initialState: [String: Handler]())
    private let cancelled = OSAllocatedUnfairLock(initialState: false)
    private let holdSemaphore = DispatchSemaphore(value: 0)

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
            let behavior = try handler(request)
            switch behavior {
            case let .immediate(response, chunks):
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                for chunk in chunks {
                    client?.urlProtocol(self, didLoad: chunk)
                }
                client?.urlProtocolDidFinishLoading(self)
            case let .redirect(response, targetRequest):
                client?.urlProtocol(self, wasRedirectedTo: targetRequest, redirectResponse: response)
            case let .holdUntilCancelled(response, initialChunks, onStarted):
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                for chunk in initialChunks {
                    client?.urlProtocol(self, didLoad: chunk)
                }
                onStarted()
                // Wait asynchronously off the CFNetwork loader queue so stopLoading() fires immediately on cancel.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    _ = self.holdSemaphore.wait(timeout: .now() + .seconds(5))
                    if self.cancelled.withLock({ $0 }) {
                        self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                    } else {
                        self.client?.urlProtocolDidFinishLoading(self)
                    }
                }
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        cancelled.withLock { $0 = true }
        holdSemaphore.signal()
    }
}

// MARK: - Async Gate Helper

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened {
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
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
            http://opaque-token@proxy:8080
            https://api_tok_99@proxy.corp.example:8443/v1
            ssh://deploy-token@git.example.com/repo.git
            git+https://dev:tok123@git.example.com/org/repo.git
            two=http://a:b@h1:80 https://c:d@h2:443
            """
        let redacted = CredentialRedactor.redact(input)

        #expect(redacted.contains("http://***:***@127.0.0.1:7890"))
        #expect(redacted.contains("https://***:***@proxy.corp.example:8443/api?email=test@example.com"))
        #expect(redacted.contains("socks5://***:***@127.0.0.1:1080"))
        #expect(redacted.contains("http://***:***@proxy.local:8080/path"))
        #expect(redacted.contains("http://***:***@127.0.0.1:7890"))
        #expect(redacted.contains("http://***@proxy:8080"))
        #expect(redacted.contains("https://***@proxy.corp.example:8443/v1"))
        #expect(redacted.contains("ssh://***@git.example.com/repo.git"))
        #expect(redacted.contains("git+https://***:***@git.example.com/org/repo.git"))
        #expect(redacted.contains("two=http://***:***@h1:80 https://***:***@h2:443"))
        #expect(!redacted.contains("s3cr3t"))
        #expect(!redacted.contains("p%40ssword"))
        #expect(!redacted.contains("emptyPass"))
        #expect(!redacted.contains("opaque-token"))
        #expect(!redacted.contains("api_tok_99"))
        #expect(!redacted.contains("deploy-token"))
        #expect(CredentialRedactor.redact(redacted) == redacted)

        // Safe non-credential URLs and emails must stay untouched.
        let safe = "https://example.com:8443/path?email=foo@bar.com user@example.com"
        #expect(CredentialRedactor.redact(safe) == safe)
    }

    @Test("redact masks all four protected env vars including YAML escaped apostrophes")
    func redactProtectedEnvVars() {
        let input = """
            export HOMEBREW_GITHUB_API_TOKEN="secret value with \\"quote\\""
            HOMEBREW_DOCKER_REGISTRY_TOKEN='single_secret_123'
            GITHUB_TOKEN: 'yaml_secret''escaped_suffix'
            HOMEBREW_GITHUB_PACKAGES_TOKEN = unquoted_pkg_secret; echo done
            GITHUB_TOKEN=raw_token_999
            {"GITHUB_TOKEN": "json_secret_abc", "HOMEBREW_GITHUB_API_TOKEN":"compact_secret"}
            HOMEBREW_DOCKER_REGISTRY_TOKEN: yaml_secret_xyz
            GITHUB_TOKEN=""
            GITHUB_TOKEN=''
            GITHUB_TOKEN=
            SAFE_NEXT_LINE=keep_me
            MY_GITHUB_TOKEN=preserve_different_var
            """
        let redacted = CredentialRedactor.redact(input)

        #expect(redacted.contains(#"export HOMEBREW_GITHUB_API_TOKEN="[REDACTED]""#))
        #expect(redacted.contains("HOMEBREW_DOCKER_REGISTRY_TOKEN='[REDACTED]'"))
        #expect(redacted.contains("GITHUB_TOKEN: '[REDACTED]'"))
        #expect(redacted.contains("HOMEBREW_GITHUB_PACKAGES_TOKEN = [REDACTED]; echo done"))
        #expect(redacted.contains("GITHUB_TOKEN=[REDACTED]"))
        #expect(redacted.contains(#"{"GITHUB_TOKEN": "[REDACTED]", "HOMEBREW_GITHUB_API_TOKEN":"[REDACTED]"}"#))
        #expect(redacted.contains("HOMEBREW_DOCKER_REGISTRY_TOKEN: [REDACTED]"))
        #expect(redacted.contains(#"GITHUB_TOKEN="""#))
        #expect(redacted.contains("GITHUB_TOKEN=''"))
        #expect(redacted.contains("SAFE_NEXT_LINE=keep_me"))
        #expect(redacted.contains("MY_GITHUB_TOKEN=preserve_different_var"))

        #expect(!redacted.contains("secret value"))
        #expect(!redacted.contains("single_secret_123"))
        #expect(!redacted.contains("yaml_secret"))
        #expect(!redacted.contains("escaped_suffix"))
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
        #expect(once.contains("embedded: https://***@github.com/org/repo"))
        #expect(!once.contains("ghp_inline999"))
        #expect(once.contains("preserved: custom_ghp_not_a_prefix"))
        #expect(!once.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!once.contains("lower_token_42"))
        #expect(!once.contains("json_bearer_tok"))
        #expect(!once.contains("ghp_abc123"))
        #expect(!once.contains("github_pat_11AAA_bbbCCC"))
    }

    @Test("sanitizeUntrustedText and sanitizeAndRedact strip 7-bit/C1 ANSI, controls, bidi, and redact cleanly")
    func sanitizeUntrustedTextAndSanitizeAndRedactEdgeCases() {
        #expect(CredentialRedactor.sanitizeUntrustedText("") == "")
        #expect(CredentialRedactor.sanitizeUntrustedText("hello", maxLength: 0) == "")
        #expect(CredentialRedactor.sanitizeUntrustedText("hello", maxLength: -3) == "")
        #expect(CredentialRedactor.sanitizeAndRedact("") == "")
        #expect(CredentialRedactor.sanitizeAndRedact("ghp_abc", maxLength: 0) == "")

        // 7-bit ANSI CSI/OSC (BEL + ST) + 8-bit C1 ANSI CSI (`\u{9B}`) and OSC (`\u{9D}...\u{9C}`) + C0/C1 + Bidi.
        let hostile =
            "  \u{1B}[31;1mFast\u{1B}[0m\t\r\n\u{1B}]0;Title\u{07}\u{1B}]8;;https://evil\u{1B}\\CLI\u{00}\u{07}\u{1F}"
            + "\u{7F}\u{80}\u{85}\u{9B}31mWarning\u{9B}0m\u{9D}0;OscC1\u{9C}Tool\u{200E}\u{200F}\u{202A}A\u{202E}B\u{2066}C\u{2069}  "
        let cleaned = CredentialRedactor.sanitizeUntrustedText(hostile)
        #expect(cleaned == "Fast CLI WarningToolABC")

        // ANSI-prefixed secrets must be stripped BEFORE redaction so `\b` matches and tokens never leak.
        let ansiSecret = "\u{1B}[31mghp_ansiSecret999\u{1B}[0m \u{9B}33mGITHUB_TOKEN=ansi_tok\u{9B}0m\nSAFE_LINE=ok"
        let safeRedacted = CredentialRedactor.sanitizeAndRedact(ansiSecret, maxLength: 200)
        #expect(safeRedacted == "[REDACTED] GITHUB_TOKEN=[REDACTED] SAFE_LINE=ok")
        #expect(!safeRedacted.contains("ansiSecret999"))
        #expect(!safeRedacted.contains("ansi_tok"))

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

    @Test("appendMCPAuditEntry hardens dir/file perms, repairs missing LF, preserves U+2028/2029, and validates early")
    func mcpAuditAppendReadHardeningAndRecovery() throws {
        let root = try makeIsolatedTempDir(prefix: "diag-mcp")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let logger = DiagnosticsLogger(processRole: .mcp, paths: paths)

        // Missing file returns empty list gracefully.
        #expect(try logger.readMCPAuditEntries().isEmpty)
        #expect(try logger.readMCPAuditEntries(limit: 0).isEmpty)

        // Existing logs directory with loose permissions (0755) is tightened to 0700.
        try FileManager.default.createDirectory(at: paths.logsDirURL, withIntermediateDirectories: true)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o755, atPath: paths.logsDirURL.path)

        // Existing audit file with loose 0644 permissions AND an incomplete trailing fragment without LF.
        try Data("{\"interrupted_partial\":true".utf8).write(to: paths.mcpLogFileURL)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o644, atPath: paths.mcpLogFileURL.path)

        // Append normal entry containing secrets, newlines, AND literal U+2028/U+2029 line/paragraph separators.
        let cid1 = UUID()
        let entry1 = MCPLogEntry(
            correlationID: cid1,
            tool: "rack_inspect_env",
            ok: true,
            durationMS: 18,
            summary: "Proxy http://admin:hunter2@127.0.0.1:7890\nGITHUB_TOKEN=ghp_topsecret999\u{2028}sep\u{2029}end"
        )
        try logger.appendMCPAuditEntry(entry1)

        // Directory tightened to 0700 and file tightened to 0600.
        #expect(UnsafeDarwinBridge.inspectPath(paths.logsDirURL.path).permissions == 0o700)
        #expect(UnsafeDarwinBridge.inspectPath(paths.mcpLogFileURL.path).permissions == 0o600)

        // Oversized (> 8 KB) multi-byte entry trims to < 4096 B single JSONL line.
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

        // Verify raw LF-delimited lines: first is the repaired partial fragment, next two are valid < 4 KB lines.
        let rawData = try Data(contentsOf: paths.mcpLogFileURL)
        let rawLines = rawData.split(separator: 0x0A, omittingEmptySubsequences: true)
        #expect(rawLines.count == 3)
        for line in rawLines.dropFirst() {
            #expect(line.count + 1 < DiagnosticsLogger.maxAuditEntryBytes)
            let lineStr = String(decoding: line, as: UTF8.self)
            #expect(!lineStr.contains("hunter2"))
            #expect(!lineStr.contains("ghp_topsecret999"))
            #expect(!lineStr.contains("ghp_leak999"))
        }

        // Reader skips the incomplete first fragment, preserves U+2028/U+2029 in entry1, and decodes entry2.
        let decodedAll = try logger.readMCPAuditEntries(limit: 10)
        #expect(decodedAll.count == 2)
        #expect(decodedAll[0].correlationID == cid1)
        #expect(decodedAll[0].summary.contains("http://***:***@127.0.0.1:7890"))
        #expect(decodedAll[0].summary.contains("\u{2028}sep\u{2029}end"))
        #expect(decodedAll[1].correlationID == cid2)
        #expect(decodedAll[1].truncated == true)
        #expect(decodedAll[1].summary.hasSuffix("…"))

        // Limit returns trailing most-recent entries.
        let latestOnly = try logger.readMCPAuditEntries(limit: 1)
        #expect(latestOnly.count == 1)
        #expect(latestOnly[0].correlationID == cid2)

        // Validation runs BEFORE touching disk/rotation: oversized tool name fails without altering file size.
        let sizeBeforeInvalid = try Data(contentsOf: paths.mcpLogFileURL).count
        let impossibleEntry = MCPLogEntry(
            correlationID: UUID(),
            tool: String(repeating: "t", count: 5000),
            ok: true,
            durationMS: 1,
            summary: "ok"
        )
        #expect(throws: RackError.self) {
            try logger.appendMCPAuditEntry(impossibleEntry)
        }
        #expect(try Data(contentsOf: paths.mcpLogFileURL).count == sizeBeforeInvalid)

        // Regular file at logsDirURL is rejected with .ioError.
        let fileLogsRoot = try makeIsolatedTempDir(prefix: "diag-filedir")
        defer { try? FileManager.default.removeItem(at: fileLogsRoot) }
        let fileLogsPaths = AppPaths.isolated(root: fileLogsRoot)
        try FileManager.default.createDirectory(
            at: fileLogsPaths.logsDirURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("not-a-dir".utf8).write(to: fileLogsPaths.logsDirURL)
        let badDirLogger = DiagnosticsLogger(processRole: .mcp, paths: fileLogsPaths)
        #expect(throws: RackError.self) {
            try badDirLogger.appendMCPAuditEntry(entry1)
        }
    }

    @Test("mcp.jsonl rotates atomically under flock when exceeding 5 MB and preserves boundary lines")
    func mcpAuditLog5MBRotationAndConcurrentAppends() async throws {
        let root = try makeIsolatedTempDir(prefix: "diag-rotate")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let logger = DiagnosticsLogger(processRole: .mcp, paths: paths)

        try FileManager.default.createDirectory(at: paths.logsDirURL, withIntermediateDirectories: true)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: paths.logsDirURL.path)

        // Build > 5 MB of valid JSONL entries (~2,050 lines * ~2,700 bytes ~= 5.5 MB).
        let encoder = ActionPlan.makeJSONEncoder()
        let padding = String(repeating: "x", count: 2500)
        var bulk = Data()
        bulk.reserveCapacity(5_600_000)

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

        // Concurrent appends + rotation via sidecar flock must not lose entries or corrupt JSONL lines.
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

        // Verify concurrent in-process writers serialize cleanly via sidecar flock.
        let smallRoot = try makeIsolatedTempDir(prefix: "diag-flock")
        defer { try? FileManager.default.removeItem(at: smallRoot) }
        let concurrentLogger = DiagnosticsLogger(
            processRole: .mcp,
            paths: AppPaths.isolated(root: smallRoot),
            maxAuditFileBytes: 8_192
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<12 {
                group.addTask {
                    try concurrentLogger.appendMCPAuditEntry(
                        MCPLogEntry(
                            correlationID: UUID(),
                            tool: "rack_inventory",
                            ok: true,
                            durationMS: idx,
                            summary: "concurrent-\(idx)-\(String(repeating: "z", count: 400))"
                        )
                    )
                }
            }
            try await group.waitForAll()
        }
        let concurrentRaw = try Data(contentsOf: AppPaths.isolated(root: smallRoot).mcpLogFileURL)
        let rawLineCount = concurrentRaw.split(separator: 0x0A, omittingEmptySubsequences: true).count
        let decodedCount = try concurrentLogger.readMCPAuditEntries(limit: 50).count
        #expect(decodedCount == rawLineCount)
        #expect(decodedCount > 0)

        // Helper edge cases for extractTrailingCompleteLines including exact boundary preservation (#19).
        #expect(
            DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abc\n".utf8), maxBytes: 10)
                == Data("abc\n".utf8)
        )
        #expect(DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abcdef".utf8), maxBytes: 0).isEmpty)
        #expect(DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abcdef".utf8), maxBytes: 3).isEmpty)
        #expect(DiagnosticsLogger.extractTrailingCompleteLines(from: Data("abc\n".utf8), maxBytes: 2).isEmpty)
        #expect(
            DiagnosticsLogger.extractTrailingCompleteLines(from: Data("line1\nline2\n".utf8), maxBytes: 6)
                == Data("line2\n".utf8)
        )
    }

    @Test(
        "exportSanitizedDiagnosticArchive redacts keys/values without collision drops and notes unreadable audit logs")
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
                    "HOMEBREW_GITHUB_API_TOKEN=ghp_brewsecret123\nhttp_proxy=http://alice:pw123@127.0.0.1:7890\nhttps_proxy=http://opaque-token@proxy:8080",
                "vfox_doctor": #"{"ok": true, "GITHUB_TOKEN": "gho_vfoxsecret456"}"#,
                "https://alice:keypw1@proxy.local:7890": "first-proxy-summary",
                "https://bob:keypw2@proxy.local:7890": "second-proxy-summary",
            ]
        )

        #expect(writtenURL == exportURL)
        #expect(UnsafeDarwinBridge.inspectPath(exportURL.path).permissions == 0o600)

        let rawExportText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!rawExportText.contains("ghp_oslogsecret777"))
        #expect(!rawExportText.contains("super_secret_bearer_token"))
        #expect(!rawExportText.contains("ghp_brewsecret123"))
        #expect(!rawExportText.contains("pw123"))
        #expect(!rawExportText.contains("opaque-token"))
        #expect(!rawExportText.contains("gho_vfoxsecret456"))
        #expect(!rawExportText.contains("keypw1"))
        #expect(!rawExportText.contains("keypw2"))

        let archive = try ActionPlan.makeJSONDecoder().decode(
            SanitizedDiagnosticArchive.self,
            from: Data(rawExportText.utf8)
        )
        #expect(archive.schemaVersion == SanitizedDiagnosticArchive.currentSchemaVersion)
        #expect(archive.appVersion == RackCoreInfo.version)
        #expect(archive.processRole == .gui)
        #expect(archive.correlationID == cid)
        #expect(archive.mcpAuditTail.count == 1)
        #expect(archive.mcpAuditCollectionNote == nil)
        #expect(archive.mcpAuditTail[0].summary.contains("Authorization: Bearer [REDACTED]"))
        #expect(archive.additionalSummaries["brew_config"]?.contains("http://***:***@127.0.0.1:7890") == true)
        #expect(archive.additionalSummaries["brew_config"]?.contains("http://***@proxy:8080") == true)
        // Colliding redacted summary keys are both preserved with deterministic disambiguation (#17).
        #expect(archive.additionalSummaries["https://***:***@proxy.local:7890"] == "first-proxy-summary")
        #expect(archive.additionalSummaries["https://***:***@proxy.local:7890 (2)"] == "second-proxy-summary")

        // Symlink destination must be rejected.
        let decoy = root.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: decoy)
        let symlinkDest = root.appendingPathComponent("link-dest.json")
        try FileManager.default.createSymbolicLink(at: symlinkDest, withDestinationURL: decoy)

        #expect(throws: RackError.self) {
            _ = try logger.exportSanitizedDiagnosticArchive(to: symlinkDest)
        }

        // Symlink mcp.jsonl must be rejected by read/rotate AND surfaced as mcpAuditCollectionNote on export (#16).
        try FileManager.default.removeItem(at: paths.mcpLogFileURL)
        try FileManager.default.createSymbolicLink(at: paths.mcpLogFileURL, withDestinationURL: decoy)
        #expect(throws: RackError.self) {
            _ = try logger.readMCPAuditEntries()
        }
        #expect(throws: RackError.self) {
            try logger.rotateMCPAuditLogIfNeeded()
        }

        let degradedExportURL = root.appendingPathComponent("exports/diag-degraded.json", isDirectory: false)
        _ = try logger.exportSanitizedDiagnosticArchive(to: degradedExportURL)
        let degradedArchive = try ActionPlan.makeJSONDecoder().decode(
            SanitizedDiagnosticArchive.self,
            from: try Data(contentsOf: degradedExportURL)
        )
        #expect(degradedArchive.mcpAuditTail.isEmpty)
        #expect(degradedArchive.mcpAuditCollectionNote?.contains("MCP audit log unavailable") == true)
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

    @Test("accepts configured non-zero exit codes and redacts ANSI-wrapped stderr and per-argument secrets")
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

        // Exit code 2 rejected: ANSI-prefixed token in stderr AND space-containing env/Bearer args must be fully redacted (#2, #3).
        let ansiStderr = "failed \u{1B}[31mghp_ansiLeaked123\u{1B}[0m proxy http://user:topsecret@127.0.0.1:7890"
        do {
            _ = try await runner.run(
                CommandSpec(
                    executablePath: scriptURL.path,
                    arguments: [
                        "2",
                        ansiStderr,
                        "GITHUB_TOKEN=dummy secret suffix",
                        "Authorization: Bearer bearer secret tail",
                    ]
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
            #expect(!command.contains("ghp_ansiLeaked123"))
            #expect(!command.contains("dummy"))
            #expect(!command.contains("secret suffix"))
            #expect(!command.contains("secret tail"))
            #expect(command.contains("GITHUB_TOKEN=[REDACTED]"))
            #expect(command.contains("Authorization: Bearer [REDACTED]"))
            #expect(!stderrSummary.contains("topsecret"))
            #expect(!stderrSummary.contains("ghp_ansiLeaked123"))
            #expect(stderrSummary.contains("http://***:***@127.0.0.1:7890"))
            #expect(stderrSummary.contains("[REDACTED]"))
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

    @Test("injects Homebrew guard ENV variables, deterministic PATH prefix, working directory, and validates specs")
    func envInjectionAndSpecValidation() async throws {
        let root = try makeIsolatedTempDir(prefix: "pipe-env")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths.isolated(root: root)
        let cid = UUID()
        // Deterministic inheritedEnvironment so PATH ordering never depends on host runner environment (#20).
        let runner = StructuredPipeRunner(
            processRole: .mcp,
            paths: paths,
            correlationID: cid,
            inheritedEnvironment: ["PATH": "/usr/bin:/bin"]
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
        let expectedPath = "\(paths.homebrewPrefixURL.path)/bin:\(paths.homebrewPrefixURL.path)/sbin:/usr/bin:/bin"
        #expect(envLines["PATH"] == expectedPath)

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

    @Test("timeout triggers process-group teardown leaving zero orphan grandchildren even when leader exits on SIGINT")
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

        // 2. Regression for #1 & #26: leader exits immediately on SIGINT while a same-group grandchild
        //    traps SIGINT (reproducing swift-subprocess's early teardown stop); residual group cleanup
        //    must escalate SIGTERM to `-pgid` and terminate the grandchild with zero orphans.
        let pidFile = root.appendingPathComponent("grandchild.pid")
        let grandchildScript = root.appendingPathComponent("grandchild.sh")
        let grandchildBody = """
            #!/bin/sh
            trap '' INT
            exec /bin/sleep 60
            """
        try Data(grandchildBody.utf8).write(to: grandchildScript)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: grandchildScript.path)

        let leaderScript = root.appendingPathComponent("leader_dies_on_int.sh")
        let leaderBody = """
            #!/bin/sh
            "$2" &
            CHILD_PID=$!
            printf '%s' "$CHILD_PID" > "$1.tmp"
            /bin/mv "$1.tmp" "$1"
            trap 'exit 130' INT
            wait "$CHILD_PID"
            """
        try Data(leaderBody.utf8).write(to: leaderScript)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: leaderScript.path)

        let fastTeardownRunner = StructuredPipeRunner(
            processRole: .gui,
            paths: .isolated(root: root),
            interruptGracePeriod: .milliseconds(120),
            terminateGracePeriod: .milliseconds(300)
        )

        var recordedGrandchildPID: pid_t?
        defer {
            if let pid = recordedGrandchildPID {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }

        // Generous timeout (1,200 ms) prevents flakiness under heavy parallel CI load (#26)
        // while still guaranteeing pidFile is written well before timeout fires.
        do {
            _ = try await fastTeardownRunner.run(
                CommandSpec(
                    executablePath: leaderScript.path,
                    arguments: [pidFile.path, grandchildScript.path],
                    timeout: .milliseconds(1_200)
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

        // Poll briefly for kernel process table cleanup.
        var isGone = false
        for _ in 0..<25 {
            if Darwin.kill(grandchildPID, 0) != 0, Darwin.errno == ESRCH {
                isGone = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(isGone, "Grandchild PID \(grandchildPID) survived process-group teardown after leader exited on SIGINT")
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
        let disabledDict = disabledConfig.connectionProxyDictionary
        #expect(disabledDict?[kCFNetworkProxiesHTTPEnable as String] as? Int == 0)
        #expect(disabledDict?[kCFNetworkProxiesHTTPSEnable as String] as? Int == 0)
        #expect(disabledDict?[kCFNetworkProxiesSOCKSEnable as String] as? Int == 0)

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
                "localhost",
                "127.0.0.1",
                ".corp.internal",
            ]
        )

        // `allProxy` fallback with default HTTP port 80; SOCKS5 maps to kCFNetworkProxiesSOCKS* (never silently dropped).
        let fallbackDict = EphemeralHTTPFetcher.buildProxyDictionary(
            from: ProxyConfig(mode: .manual, allProxy: "http://proxy.local")
        )
        #expect(fallbackDict?[kCFNetworkProxiesHTTPPort as String] as? Int == 80)
        #expect(fallbackDict?[kCFNetworkProxiesHTTPSPort as String] as? Int == 80)

        let socksDict = EphemeralHTTPFetcher.buildProxyDictionary(
            from: ProxyConfig(mode: .manual, httpProxy: "socks5://127.0.0.1:1080", httpsProxy: "not a url")
        )
        #expect(socksDict?[kCFNetworkProxiesHTTPEnable as String] == nil)
        #expect(socksDict?[kCFNetworkProxiesHTTPSEnable as String] == nil)
        #expect(socksDict?[kCFNetworkProxiesSOCKSEnable as String] as? Int == 1)
        #expect(socksDict?[kCFNetworkProxiesSOCKSProxy as String] as? String == "127.0.0.1")
        #expect(socksDict?[kCFNetworkProxiesSOCKSPort as String] as? Int == 1080)

        let socks5hDict = EphemeralHTTPFetcher.buildProxyDictionary(
            from: ProxyConfig(mode: .manual, allProxy: "socks5h://socks.local")
        )
        #expect(socks5hDict?[kCFNetworkProxiesSOCKSEnable as String] as? Int == 1)
        #expect(socks5hDict?[kCFNetworkProxiesSOCKSProxy as String] as? String == "socks.local")
        #expect(socks5hDict?[kCFNetworkProxiesSOCKSPort as String] as? Int == 1080)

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
                    return .immediate(response, [])
                }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": "\"v1\"", "X-Custom": "ok"]
                )!
                return .immediate(response, [Data("{\"items\":[1,2,3]}".utf8)])
            case "/rate-429":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 429,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Retry-After": "42"]
                )!
                return .immediate(response, [])
            case "/rate-403":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 403,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["X-RateLimit-Remaining": "0"]
                )!
                return .immediate(response, [])
            case "/server-500":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 500,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return .immediate(response, [])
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

    @Test("streaming download reports progress, avoids same-volume double-count, stages safely, and cancels cleanly")
    func streamingDownloadProgressDiskChecksAndCancellation() async throws {
        let root = try makeIsolatedTempDir(prefix: "http-dl")
        defer { try? FileManager.default.removeItem(at: root) }

        let host = "dl-\(UUID().uuidString.lowercased()).cmdrack.invalid"
        defer { MockHTTPProtocol.unregister(host: host) }

        let chunk1 = Data(repeating: 0x41, count: 16_384)
        let chunk2 = Data(repeating: 0x42, count: 16_384)
        let totalSize = chunk1.count + chunk2.count
        let slowStartedGate = AsyncGate()

        MockHTTPProtocol.register(host: host) { request in
            let url = request.url!
            switch url.path {
            case "/pkg.bin":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Length": "\(totalSize)",
                        "ETag": "\"pkg-etag\"",
                    ]
                )!
                return .immediate(response, [chunk1, chunk2])
            case "/single-chunk.bin":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Length": "\(chunk1.count)",
                        "ETag": "\"single-etag\"",
                    ]
                )!
                return .immediate(response, [chunk1])
            case "/partial-oversized.bin":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Length": "1000000"
                    ]
                )!
                return .holdUntilCancelled(response, [chunk1]) {}
            case "/slow.bin":
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Length": "\(totalSize)"
                    ]
                )!
                return .holdUntilCancelled(response, [chunk1]) {
                    Task { await slowStartedGate.open() }
                }
            default:
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 404,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                )!
                return .immediate(response, [])
            }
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

        // Re-downloading over an existing file atomically replaces it via destination-volume staging (#6).
        let overwriteResult = try await fetcher.download(url: pkgURL, to: destURL)
        #expect(overwriteResult.bytesWritten == Int64(totalSize))
        #expect(UnsafeDarwinBridge.inspectPath(destURL.path).permissions == 0o600)

        // 2. Same-volume download avoids double-counting already-written bytes (#5):
        //    single-chunk 16 KB download has 0 remaining bytes when didWriteData fires -> succeeds even with 1 KB free.
        let tightSameVolFetcher = EphemeralHTTPFetcher(
            configurationMutator: { $0.protocolClasses = [MockHTTPProtocol.self] },
            diskSpaceChecker: { _ in 1_024 }
        )
        let singleChunkURL = try #require(URL(string: "https://\(host)/single-chunk.bin"))
        let tightDest = root.appendingPathComponent("downloads/single-chunk.pkg")
        let tightResult = try await tightSameVolFetcher.download(
            url: singleChunkURL,
            to: tightDest,
            minimumRequiredBytes: nil
        )
        #expect(tightResult.bytesWritten == Int64(chunk1.count))

        // 3. Pre-flight insufficient disk space fails BEFORE hitting network.
        let preflightDest = root.appendingPathComponent("downloads/too-big.pkg")
        await #expect(throws: RackError.self) {
            _ = try await tightSameVolFetcher.download(
                url: pkgURL,
                to: preflightDest,
                minimumRequiredBytes: 100_000
            )
        }
        #expect(!FileManager.default.fileExists(atPath: preflightDest.path))

        // 4. Mid-stream Content-Length disk space check rejects oversized remaining download (983 KB remaining > 1 KB free).
        let partialOversizedURL = try #require(URL(string: "https://\(host)/partial-oversized.bin"))
        await #expect(throws: RackError.self) {
            _ = try await tightSameVolFetcher.download(
                url: partialOversizedURL,
                to: preflightDest,
                minimumRequiredBytes: nil
            )
        }

        // 5. Non-2xx status fails cleanly.
        let missingURL = try #require(URL(string: "https://\(host)/missing"))
        await #expect(throws: RackError.self) {
            _ = try await fetcher.download(url: missingURL, to: root.appendingPathComponent("downloads/missing.pkg"))
        }

        // 6. Symlink destination rejected with configSymlinkDetected.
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

        // 7. Disk space checker error propagates cleanly.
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

        // 8. In-flight download cancellation (#7, #21): hold download open until cancelled,
        //    then assert RackError is thrown AND destination file is NOT created.
        let slowURL = try #require(URL(string: "https://\(host)/slow.bin"))
        let cancelledDest = root.appendingPathComponent("downloads/cancelled.pkg")
        let cancelledTask = Task { () throws -> HTTPDownloadResult in
            try await fetcher.download(url: slowURL, to: cancelledDest)
        }
        await slowStartedGate.wait()
        cancelledTask.cancel()

        await #expect(throws: RackError.self) {
            _ = try await cancelledTask.value
        }
        #expect(!FileManager.default.fileExists(atPath: cancelledDest.path))
    }

    @Test("pooled URLSession reuses connections, evicts stale pools on proxy change, and supports existential POST")
    func sessionPoolingEvictionAndPostBody() async throws {
        let host = "pool-\(UUID().uuidString.lowercased()).cmdrack.invalid"
        defer { MockHTTPProtocol.unregister(host: host) }

        let proxyBox = OSAllocatedUnfairLock(
            initialState: ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890")
        )
        let configBuildCount = OSAllocatedUnfairLock(initialState: 0)
        let capturedBody = OSAllocatedUnfairLock(initialState: Data())
        let capturedBodyDiagnostic = OSAllocatedUnfairLock(initialState: "uncalled")
        let capturedMethod = OSAllocatedUnfairLock(initialState: "")

        MockHTTPProtocol.register(host: host) { request in
            let url = request.url!
            capturedMethod.withLock { $0 = request.httpMethod ?? "" }
            if let body = request.httpBody {
                capturedBody.withLock { $0 = body }
                capturedBodyDiagnostic.withLock { $0 = "httpBody:\(body.count)" }
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                do {
                    let object = try JSONSerialization.jsonObject(with: stream)
                    let normalized = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
                    capturedBody.withLock { $0 = normalized }
                    capturedBodyDiagnostic.withLock { $0 = "stream:\(normalized.count)" }
                } catch {
                    let statusRaw = stream.streamStatus.rawValue
                    let message = "stream-error:\(error.localizedDescription) status:\(statusRaw)"
                    capturedBodyDiagnostic.withLock { $0 = message }
                }
            } else {
                capturedBodyDiagnostic.withLock { $0 = "nil-body-and-stream" }
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return .immediate(response, [Data("{\"ok\":true}".utf8)])
        }

        let fetcher = EphemeralHTTPFetcher(
            defaultProxyProvider: { proxyBox.withLock { $0 } },
            configurationMutator: { config in
                config.protocolClasses = [MockHTTPProtocol.self]
                configBuildCount.withLock { $0 += 1 }
            }
        )
        let existentialFetcher: any HTTPFetching = fetcher
        let proxyA = ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890")
        let proxyB = ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7891")
        let postURL = try #require(URL(string: "https://\(host)/querybatch"))
        let payload = Data("{\"queries\":[{\"version\":\"1.0\"}]}".utf8)

        let resp1 = try await existentialFetcher.fetch(
            url: postURL,
            method: "POST",
            headers: ["Content-Type": "application/json"],
            body: payload,
            timeoutTier: .apiMetadata
        )
        #expect(resp1.statusCode == 200)
        #expect(capturedMethod.withLock { $0 } == "POST")
        #expect(
            capturedBody.withLock { $0 } == payload,
            "body diagnostic: \(capturedBodyDiagnostic.withLock { $0 })"
        )
        let firstDataSessionID = try #require(fetcher.dataSessionID(for: .apiMetadata, proxyConfig: proxyA))

        // Second call with identical (timeoutTier, effectiveProxy) reuses pooled URLSession.
        _ = try await existentialFetcher.fetch(url: postURL, timeoutTier: .apiMetadata)
        #expect(fetcher.dataSessionID(for: .apiMetadata, proxyConfig: proxyA) == firstDataSessionID)
        #expect(configBuildCount.withLock { $0 } == 1)

        // Switching effective proxy evicts stale session and creates a new pooled session.
        proxyBox.withLock { $0 = proxyB }
        _ = try await existentialFetcher.fetch(url: postURL, timeoutTier: .apiMetadata)
        #expect(fetcher.evictedSessionCount == 1)
        #expect(fetcher.dataSessionID(for: .apiMetadata, proxyConfig: proxyA) == nil)
        let secondDataSessionID = try #require(fetcher.dataSessionID(for: .apiMetadata, proxyConfig: proxyB))
        #expect(secondDataSessionID != firstDataSessionID)

        // Switching back creates a brand-new session rather than resurrecting the evicted one.
        proxyBox.withLock { $0 = proxyA }
        _ = try await existentialFetcher.fetch(url: postURL, timeoutTier: .apiMetadata)
        #expect(fetcher.evictedSessionCount == 2)
        #expect(configBuildCount.withLock { $0 } == 3)
        let thirdDataSessionID = try #require(fetcher.dataSessionID(for: .apiMetadata, proxyConfig: proxyA))
        #expect(thirdDataSessionID != firstDataSessionID)
        #expect(thirdDataSessionID != secondDataSessionID)
    }

    @Test("download(etag:) returns 304 without overwrite and performs 1x unconditional retry on transport drop")
    func conditionalDownload304AndTransportRetry() async throws {
        let root = try makeIsolatedTempDir(prefix: "http-cond-dl")
        defer { try? FileManager.default.removeItem(at: root) }

        let host = "cond-\(UUID().uuidString.lowercased()).cmdrack.invalid"
        defer { MockHTTPProtocol.unregister(host: host) }

        let retryHeaders = OSAllocatedUnfairLock(initialState: [String?]())
        let alwaysDropAttempts = OSAllocatedUnfairLock(initialState: 0)
        let timedOutHeaders = OSAllocatedUnfairLock(initialState: [String?]())
        let nonRetryAttempts = OSAllocatedUnfairLock(initialState: 0)

        MockHTTPProtocol.register(host: host) { request in
            let url = request.url!
            let ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            switch url.path {
            case "/cached.json":
                if ifNoneMatch == "\"etag-1\"" {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 304,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["ETag": "\"etag-1\""]
                    )!
                    return .immediate(response, [])
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .immediate(response, [Data("new-body".utf8)])
            case "/drop-once.json":
                let count = retryHeaders.withLock { list -> Int in
                    list.append(ifNoneMatch)
                    return list.count
                }
                if count == 1 {
                    throw URLError(.networkConnectionLost)
                }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["ETag": "\"etag-2\""]
                )!
                return .immediate(response, [Data("recovered".utf8)])
            case "/timeout-once.json":
                let count = timedOutHeaders.withLock { list -> Int in
                    list.append(ifNoneMatch)
                    return list.count
                }
                if count == 1 {
                    throw URLError(.timedOut)
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .immediate(response, [Data("timeout-recovered".utf8)])
            case "/always-drop.json":
                alwaysDropAttempts.withLock { $0 += 1 }
                throw URLError(.networkConnectionLost)
            case "/server-500.json":
                nonRetryAttempts.withLock { $0 += 1 }
                let response = HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .immediate(response, [])
            case "/redirect.json":
                let targetURL = URL(string: "https://disallowed.example/payload")!
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": targetURL.absoluteString]
                )!
                return .redirect(response, to: URLRequest(url: targetURL))
            default:
                throw URLError(.badURL)
            }
        }

        let fetcher = EphemeralHTTPFetcher(configurationMutator: { $0.protocolClasses = [MockHTTPProtocol.self] })
        let existentialFetcher: any HTTPFetching = fetcher

        // 1. HTTP 304 preserves existing file untouched and reuses pooled download session.
        let dest = root.appendingPathComponent("cached.json")
        let original = Data("original-content".utf8)
        try original.write(to: dest)

        let notMod = try await existentialFetcher.download(
            url: try #require(URL(string: "https://\(host)/cached.json")),
            to: dest,
            etag: "\"etag-1\"",
            timeoutTier: .apiMetadata
        )
        #expect(notMod.statusCode == 304)
        #expect(notMod.bytesWritten == 0)
        #expect(notMod.etag == "\"etag-1\"")
        #expect(try Data(contentsOf: dest) == original)
        let firstDownloadSessionID = try #require(fetcher.downloadSessionID(for: .apiMetadata, proxyConfig: nil))

        // 2. Transport drop on conditional download triggers 1x unconditional retry without If-None-Match.
        let retryDest = root.appendingPathComponent("drop-once.json")
        let recovered = try await existentialFetcher.download(
            url: try #require(URL(string: "https://\(host)/drop-once.json")),
            to: retryDest,
            etag: "\"stale-etag\"",
            timeoutTier: .apiMetadata
        )
        #expect(recovered.statusCode == 200)
        #expect(recovered.etag == "\"etag-2\"")
        #expect(try Data(contentsOf: retryDest) == Data("recovered".utf8))
        #expect(retryHeaders.withLock { $0 } == ["\"stale-etag\"", nil])
        #expect(fetcher.downloadSessionID(for: .apiMetadata, proxyConfig: nil) == firstDownloadSessionID)

        // 3. Timed-out conditional download also triggers 1x unconditional retry.
        let timeoutDest = root.appendingPathComponent("timeout-once.json")
        let timeoutRecovered = try await existentialFetcher.download(
            url: try #require(URL(string: "https://\(host)/timeout-once.json")),
            to: timeoutDest,
            etag: "\"stale-timeout\"",
            timeoutTier: .apiMetadata
        )
        #expect(timeoutRecovered.statusCode == 200)
        #expect(timedOutHeaders.withLock { $0 } == ["\"stale-timeout\"", nil])

        // 4. Persistent disconnect stops after exactly 1 retry (2 total attempts).
        await #expect(throws: RackError.self) {
            _ = try await existentialFetcher.download(
                url: try #require(URL(string: "https://\(host)/always-drop.json")),
                to: root.appendingPathComponent("always-drop.json"),
                etag: "\"etag-drop\"",
                timeoutTier: .apiMetadata
            )
        }
        #expect(alwaysDropAttempts.withLock { $0 } == 2)

        // 5. HTTP 500 does not retry.
        await #expect(throws: RackError.self) {
            _ = try await existentialFetcher.download(
                url: try #require(URL(string: "https://\(host)/server-500.json")),
                to: root.appendingPathComponent("server-500.json"),
                etag: "\"etag-500\"",
                timeoutTier: .apiMetadata
            )
        }
        #expect(nonRetryAttempts.withLock { $0 } == 1)

        // 6. Redirect validator rejection still fails immediately on pooled multiplexer (via existential dispatch).
        let validatorInvoked = OSAllocatedUnfairLock(initialState: false)
        await #expect(throws: RackError.self) {
            _ = try await existentialFetcher.download(
                url: try #require(URL(string: "https://\(host)/redirect.json")),
                to: root.appendingPathComponent("redir.json"),
                etag: "\"v-redir\"",
                redirectValidator: { _ throws(RackError) in
                    validatorInvoked.withLock { $0 = true }
                    throw .networkError(detail: "redirect blocked")
                }
            )
        }
        #expect(validatorInvoked.withLock { $0 } == true)
    }

    @Test("rate-limit parser handles integer, HTTP-date Retry-After, and X-RateLimit-Reset")
    func rateLimitHeaderParsing() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

        #expect(EphemeralHTTPFetcher.parseRetryAfterSeconds(headers: ["Retry-After": "42"], now: fixedNow) == 42)
        #expect(EphemeralHTTPFetcher.parseRetryAfterSeconds(headers: ["Retry-After": "0"], now: fixedNow) == 1)
        #expect(
            EphemeralHTTPFetcher.parseRetryAfterSeconds(
                headers: ["Retry-After": "Tue, 14 Nov 2023 22:14:20 GMT"],
                now: fixedNow
            ) == 60
        )
        #expect(
            EphemeralHTTPFetcher.parseRetryAfterSeconds(
                headers: ["Retry-After": "Wed, 21 Oct 2015 07:28:00 GMT"],
                now: fixedNow
            ) == 1
        )
        #expect(
            EphemeralHTTPFetcher.parseRetryAfterSeconds(
                headers: ["X-RateLimit-Reset": "1700000125"],
                now: fixedNow
            ) == 125
        )
        #expect(
            EphemeralHTTPFetcher.parseRetryAfterSeconds(
                headers: ["X-RateLimit-Reset": "1699999900"],
                now: fixedNow
            ) == 1
        )

        let host = "rl-\(UUID().uuidString.lowercased()).cmdrack.invalid"
        defer { MockHTTPProtocol.unregister(host: host) }
        MockHTTPProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/http-date" {
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 429,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Retry-After": "Tue, 14 Nov 2023 22:14:20 GMT"]
                )!
                return .immediate(response, [])
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000090"]
            )!
            return .immediate(response, [])
        }

        let fetcher = EphemeralHTTPFetcher(
            configurationMutator: { $0.protocolClasses = [MockHTTPProtocol.self] },
            nowProvider: { fixedNow }
        )
        let httpDateURL = try #require(URL(string: "https://\(host)/http-date"))
        do {
            _ = try await fetcher.fetch(url: httpDateURL, timeoutTier: .probe)
            Issue.record("Expected rateLimited for HTTP-date Retry-After")
        } catch {
            #expect(error == .rateLimited(source: host, retryAfter: 60))
        }
        let ghResetURL = try #require(URL(string: "https://\(host)/gh-reset"))
        do {
            _ = try await fetcher.fetch(url: ghResetURL, timeoutTier: .probe)
            Issue.record("Expected rateLimited for X-RateLimit-Reset")
        } catch {
            #expect(error == .rateLimited(source: host, retryAfter: 90))
        }
    }

    @Test(
        "P0-5/P0-6/P1-13/P2-12: ref-counted eviction, retry re-acquire, clamped Retry-After, proxy key, and redirect/symlink safety"
    )
    func httpSecurityAndPoolingRegressions() async throws {
        // P0-6: Extreme floating-point deltas clamp to [1, 86_400] without SIGTRAP.
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(
            EphemeralHTTPFetcher.parseRetryAfterSeconds(headers: ["X-RateLimit-Reset": "1e20"], now: fixedNow) == 86_400
        )
        #expect(
            EphemeralHTTPFetcher.parseRetryAfterSeconds(headers: ["X-RateLimit-Reset": "1e308"], now: fixedNow)
                == 86_400
        )
        #expect(
            EphemeralHTTPFetcher.parseRetryAfterSeconds(headers: ["Retry-After": "999999"], now: fixedNow) == 86_400
        )

        // P1-13: Whitespace-only httpProxy/httpsProxy fall through to allProxy; non-manual modes ignore stale URLs.
        let wsDict = EphemeralHTTPFetcher.buildProxyDictionary(
            from: ProxyConfig(
                mode: .manual, httpProxy: "   ", httpsProxy: "\t\n", allProxy: "http://proxy.local:8080"
            )
        )
        #expect(wsDict?[kCFNetworkProxiesHTTPProxy as String] as? String == "proxy.local")
        #expect(wsDict?[kCFNetworkProxiesHTTPPort as String] as? Int == 8080)
        #expect(wsDict?[kCFNetworkProxiesHTTPSProxy as String] as? String == "proxy.local")
        #expect(wsDict?[kCFNetworkProxiesHTTPSPort as String] as? Int == 8080)
        let keyWS = EphemeralHTTPFetcher.NormalizedProxyKey(
            ProxyConfig(mode: .manual, httpProxy: "   ", allProxy: "http://proxy.local:8080")
        )
        let keyClean = EphemeralHTTPFetcher.NormalizedProxyKey(
            ProxyConfig(mode: .manual, httpProxy: nil, allProxy: "http://proxy.local:8080")
        )
        #expect(keyWS == keyClean)
        let keyDisabledA = EphemeralHTTPFetcher.NormalizedProxyKey(
            ProxyConfig(mode: .disabled, httpProxy: "http://stale:1234")
        )
        let keyDisabledB = EphemeralHTTPFetcher.NormalizedProxyKey(ProxyConfig(mode: .disabled))
        #expect(keyDisabledA == keyDisabledB)

        // P2-12: DownloadTransportError surfaces underlyingMessage via LocalizedError.
        let transportError = DownloadTransportError(code: .timedOut, underlyingMessage: "TLS handshake timed out")
        #expect(transportError.errorDescription == "TLS handshake timed out")
        #expect(transportError.localizedDescription == "TLS handshake timed out")

        // P2-12: Missing/cancelled task in willPerformHTTPRedirection calls completionHandler(nil).
        let mux = HTTPDownloadDelegateMultiplexer()
        let dummyConfig = URLSessionConfiguration.ephemeral
        let dummySession = URLSession(configuration: dummyConfig)
        defer { dummySession.finishTasksAndInvalidate() }
        let unregisteredTask = dummySession.downloadTask(with: URL(string: "https://example.invalid/a")!)
        let redirectURL = try #require(URL(string: "https://evil.invalid/b"))
        let redirectResponse = try #require(
            HTTPURLResponse(url: redirectURL, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: nil)
        )
        let allowedRedirect = OSAllocatedUnfairLock(
            initialState: Optional<URLRequest>.some(URLRequest(url: redirectURL)))
        mux.urlSession(
            dummySession, task: unregisteredTask, willPerformHTTPRedirection: redirectResponse,
            newRequest: URLRequest(url: redirectURL)
        ) { request in
            allowedRedirect.withLock { $0 = request }
        }
        #expect(allowedRedirect.withLock { $0 } == nil)

        // P2-12: commitStagedFile rejects symlinked parent directory.
        let root = try makeIsolatedTempDir(prefix: "http-parent-sym")
        defer { try? FileManager.default.removeItem(at: root) }
        let realDir = root.appendingPathComponent("real", isDirectory: true)
        let linkDir = root.appendingPathComponent("link-dir", isDirectory: true)
        let tempFile = root.appendingPathComponent("payload.tmp")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        try Data("ok".utf8).write(to: tempFile)
        let commitResult = EphemeralHTTPFetcher.commitStagedFile(
            from: tempFile, to: linkDir.appendingPathComponent("out.bin"), statusCode: 200, etag: nil, fallbackBytes: 2
        )
        if case let .failure(error) = commitResult, let rackError = error as? RackError,
            case .configSymlinkDetected = rackError
        {
            // Expected.
        } else {
            Issue.record("Expected configSymlinkDetected for symlinked parent dir, got \(commitResult)")
        }

        // P0-5: Active checkout defers invalidation on eviction and Attempt 2 re-acquires fresh session.
        let host = "refcnt-\(UUID().uuidString.lowercased()).cmdrack.invalid"
        defer { MockHTTPProtocol.unregister(host: host) }
        let proxyA = ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7890")
        let proxyB = ProxyConfig(mode: .manual, httpProxy: "http://127.0.0.1:7891")
        let proxyBox = OSAllocatedUnfairLock(initialState: proxyA)
        let holdStarted = AsyncGate()
        let retryAttempt = OSAllocatedUnfairLock(initialState: 0)

        MockHTTPProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/held.bin" {
                let response = HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "1024"]
                )!
                return .holdUntilCancelled(response, [Data(repeating: 0x41, count: 64)]) {
                    Task { await holdStarted.open() }
                }
            }
            if url.path == "/switch-on-drop.bin" {
                let n = retryAttempt.withLock { count -> Int in
                    count += 1
                    return count
                }
                if n == 1 {
                    proxyBox.withLock { $0 = proxyB }
                    throw URLError(.networkConnectionLost)
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return .immediate(response, [Data("switched".utf8)])
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return .immediate(response, [Data("ok".utf8)])
        }

        let fetcher = EphemeralHTTPFetcher(
            defaultProxyProvider: { proxyBox.withLock { $0 } },
            configurationMutator: { $0.protocolClasses = [MockHTTPProtocol.self] }
        )
        let heldTask = Task { () throws -> HTTPDownloadResult in
            try await fetcher.download(
                url: try #require(URL(string: "https://\(host)/held.bin")),
                to: realDir.appendingPathComponent("held.bin")
            )
        }
        await holdStarted.wait()
        proxyBox.withLock { $0 = proxyB }
        _ = try await fetcher.fetch(url: try #require(URL(string: "https://\(host)/ping")), timeoutTier: .probe)
        #expect(fetcher.activeCheckoutCount == 1)
        #expect(fetcher.pendingInvalidationCount == 1)
        heldTask.cancel()
        await #expect(throws: RackError.self) { _ = try await heldTask.value }
        #expect(fetcher.activeCheckoutCount == 0)
        #expect(fetcher.pendingInvalidationCount == 0)

        proxyBox.withLock { $0 = proxyA }
        let switchDest = realDir.appendingPathComponent("switch.bin")
        let switched = try await fetcher.download(
            url: try #require(URL(string: "https://\(host)/switch-on-drop.bin")),
            to: switchDest, etag: "\"old\"", timeoutTier: .apiMetadata
        )
        #expect(switched.statusCode == 200)
        #expect(fetcher.downloadSessionID(for: .apiMetadata, proxyConfig: proxyB) != nil)
        #expect(fetcher.downloadSessionID(for: .apiMetadata, proxyConfig: proxyA) == nil)
        #expect(fetcher.activeCheckoutCount == 0)
    }
}

// MARK: - 5. RackEventBus & EngineCoordinator Tests

@Suite("RackEventBus & EngineCoordinator")
struct EventBusAndCoordinatorTests {
    @Test("RackEventBus broadcasts all events to multiple subscribers and cleans up on exit and cancellation")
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

        // Subscribe synchronously BEFORE spawning readers or publishing so zero events can be missed (#22).
        // Pass streams into isolated reader tasks via moving local bindings out of this function scope.
        let readerBReceivedAll = AsyncGate()

        func spawnAutoExitingReader(stream: AsyncStream<RackDomainEvent>, targetCount: Int)
            -> Task<[RackDomainEvent], Never>
        {
            Task {
                var received: [RackDomainEvent] = []
                for await event in stream {
                    received.append(event)
                    if received.count == targetCount {
                        break
                    }
                }
                return received
            }
        }

        func spawnCancellableReader(stream: AsyncStream<RackDomainEvent>, targetCount: Int, gate: AsyncGate)
            -> Task<[RackDomainEvent], Never>
        {
            Task {
                var received: [RackDomainEvent] = []
                for await event in stream {
                    received.append(event)
                    if received.count == targetCount {
                        await gate.open()
                    }
                }
                return received
            }
        }

        let readerA = spawnAutoExitingReader(stream: await bus.subscribe(), targetCount: expectedEvents.count)
        let readerB = spawnCancellableReader(
            stream: await bus.subscribe(),
            targetCount: expectedEvents.count,
            gate: readerBReceivedAll
        )
        defer {
            readerA.cancel()
            readerB.cancel()
        }

        #expect(await bus.subscriberCount == 2)

        for event in expectedEvents {
            await bus.publish(event)
        }

        let gotA = await readerA.value
        #expect(gotA == expectedEvents)

        // Wait deterministically for subscriber B to receive ALL expected events BEFORE cancelling (#23).
        await readerBReceivedAll.wait()
        readerB.cancel()
        let gotB = await readerB.value
        #expect(gotB == expectedEvents)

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

    @Test(
        "EngineCoordinator enforces per-engine mutex, serializes FIFO broadcasts, and allows cross-engine parallelism")
    func coordinatorMutexLifecycleAndConcurrency() async throws {
        let bus = RackEventBus()
        let coordinator = EngineCoordinator(eventBus: bus)
        let eventStream = await bus.subscribe()

        let collector = Task { () -> [ActiveTaskSnapshot?] in
            var snapshots: [ActiveTaskSnapshot?] = []
            for await event in eventStream {
                if case let .activeTaskChanged(snapshot) = event {
                    snapshots.append(snapshot)
                }
            }
            return snapshots
        }
        defer { collector.cancel() }

        // Gate brewTask on explicit signals instead of wall-clock sleeps so contention never races (#24).
        let brewEnteredGate = AsyncGate()
        let brewReleaseGate = AsyncGate()

        let brewTask = Task { () throws -> String in
            try await coordinator.runExclusive(
                engine: .brew,
                title: "Install ripgrep",
                target: "ripgrep",
                requiresElevation: false
            ) { snapshot in
                #expect(snapshot.engine == .brew)
                await brewEnteredGate.open()
                await brewReleaseGate.wait()
                return "brew-ok"
            }
        }
        defer {
            brewTask.cancel()
            Task { await brewReleaseGate.open() }
        }

        await brewEnteredGate.wait()
        #expect(await coordinator.activeTask(for: .brew)?.title == "Install ripgrep")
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

        await brewReleaseGate.open()
        let brewResult = try await brewTask.value
        #expect(brewResult == "brew-ok")
        #expect(await coordinator.hasAnyActiveTask == false)
        #expect(await coordinator.allActiveTasks().isEmpty)

        // Close bus stream BEFORE awaiting collector so any missing notification fails cleanly instead of hanging (#25).
        await bus.finishAll()
        let lifecycleEvents = await collector.value
        #expect(lifecycleEvents.count == 4)
        #expect(lifecycleEvents.first??.title == "Install ripgrep")
        let finalEvent = try #require(lifecycleEvents.last)
        #expect(finalEvent == nil)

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

    @Test("EngineCoordinator stress test under parallel task contention and FIFO broadcast serialization (TSan)")
    func coordinatorContentionStressTest() async {
        let bus = RackEventBus()
        let coordinator = EngineCoordinator(eventBus: bus)
        let stream = await bus.subscribe(bufferingPolicy: .unbounded)
        let collector = Task { () -> [ActiveTaskSnapshot?] in
            var events: [ActiveTaskSnapshot?] = []
            for await event in stream {
                if case let .activeTaskChanged(snapshot) = event {
                    events.append(snapshot)
                }
            }
            return events
        }
        defer { collector.cancel() }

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
                            try? await Task.sleep(for: .milliseconds(5))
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

        await bus.finishAll()
        let events = await collector.value
        let summary = activeCounter.withLock { $0 }
        #expect(summary.maxObserved == 1)
        #expect(summary.current == 0)
        #expect(summary.successes >= 1)
        #expect(summary.successes + summary.busyCount == 24)
        #expect(await coordinator.hasAnyActiveTask == false)
        // Every succeeded single-engine task must emit a strictly alternating [non-nil, nil] pair (#4).
        #expect(events.count == summary.successes * 2)
        for index in stride(from: 0, to: events.count, by: 2) {
            #expect(events[index] != nil)
            #expect(events[index + 1] == nil)
        }
    }

    @Test("CommandRunner typealias resolves to StructuredPipeRunner")
    func commandRunnerAliasCompatibility() {
        let runner: CommandRunner = StructuredPipeRunner(processRole: .cli)
        #expect(runner.processRole == .cli)
        let handle = PTYSlotHandle(engine: .brew, taskTitle: "brew upgrade")
        #expect(handle.engine == .brew)
        #expect(handle.taskTitle == "brew upgrade")
    }
}
