import Darwin
public import Foundation
import Subprocess
import System
import os

/// Backward-compatible alias for `StructuredPipeRunner`.
public typealias CommandRunner = StructuredPipeRunner

/// Specification for running a non-interactive structured subprocess via `CommandRunning`.
public struct CommandSpec: Sendable, Equatable {
    /// Phase 0 verified default limit (`32 MB`) to avoid truncation on `vfox ... Available` (~138 KB)
    /// and `brew info --installed --json=v2` (~288 KB), both exceeding `swift-subprocess`'s 128 KB default.
    public static let defaultOutputByteLimit = 32 * 1024 * 1024
    public static let defaultTimeout: Duration = .seconds(30)

    public let executablePath: String
    public let arguments: [String]
    public let environmentAdditions: [String: String]
    public let environmentRemovals: Set<String>
    public let workingDirectory: String?
    public let timeout: Duration
    public let acceptedExitCodes: Set<Int32>
    public let outputByteLimit: Int

    public init(
        executablePath: String,
        arguments: [String] = [],
        environmentAdditions: [String: String] = [:],
        environmentRemovals: Set<String> = [],
        workingDirectory: String? = nil,
        timeout: Duration = CommandSpec.defaultTimeout,
        acceptedExitCodes: Set<Int32> = [0],
        outputByteLimit: Int = CommandSpec.defaultOutputByteLimit
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environmentAdditions = environmentAdditions
        self.environmentRemovals = environmentRemovals
        self.workingDirectory = workingDirectory
        self.timeout = timeout
        self.acceptedExitCodes = acceptedExitCodes
        self.outputByteLimit = outputByteLimit
    }
}

/// Captured stdout, stderr, exit status, and wall-clock duration from a structured subprocess execution.
public struct CommandOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
    public let durationMS: Int

    public init(exitCode: Int32, stdout: Data, stderr: Data, durationMS: Int) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.durationMS = durationMS
    }

    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
}

/// Headless protocol for non-interactive structured pipe command execution.
public protocol CommandRunning: Sendable {
    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput
}

/// Non-interactive subprocess runner backed by `swift-subprocess 1.0.3` with strict stdout/stderr
/// separation, `32 MB` default capture limit, leader-exit `-pgid` `SIGINT -> SIGTERM -> SIGKILL`
/// residual descendant teardown (ISSUE-021), and Homebrew safety environment injection.
/// Sole file in `RackCore` calling `Subprocess.run(`.
public struct StructuredPipeRunner: CommandRunning, Sendable {
    public static let defaultInterruptGracePeriod: Duration = .seconds(2)
    public static let defaultTerminateGracePeriod: Duration = .seconds(3)
    public static let timeoutExitCode: Int32 = 124

    public let processRole: ProcessRole
    public let paths: AppPaths
    public let correlationID: UUID
    public let allowInteractiveSudo: Bool
    public let interruptGracePeriod: Duration
    public let terminateGracePeriod: Duration
    private let inheritedEnvironment: [String: String]

    public init(
        processRole: ProcessRole = .gui,
        paths: AppPaths = .live(),
        correlationID: UUID = UUID(),
        allowInteractiveSudo: Bool = false,
        interruptGracePeriod: Duration = StructuredPipeRunner.defaultInterruptGracePeriod,
        terminateGracePeriod: Duration = StructuredPipeRunner.defaultTerminateGracePeriod,
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.processRole = processRole
        self.paths = paths
        self.correlationID = correlationID
        self.allowInteractiveSudo = allowInteractiveSudo
        self.interruptGracePeriod = interruptGracePeriod
        self.terminateGracePeriod = terminateGracePeriod
        self.inheritedEnvironment = inheritedEnvironment
    }

    public func buildEnvironmentDictionary(for spec: CommandSpec) -> [String: String] {
        var env = inheritedEnvironment
        for (key, value) in paths.environment { env[key] = value }

        let homebrewBin = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true).path
        let homebrewSbin = paths.homebrewPrefixURL.appendingPathComponent("sbin", isDirectory: true).path
        let existingParts = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        var orderedParts = [homebrewBin, homebrewSbin]
        for part in existingParts where !orderedParts.contains(part) { orderedParts.append(part) }
        env["PATH"] = orderedParts.joined(separator: ":")

        let pid = ProcessInfo.processInfo.processIdentifier
        env["HOMEBREW_LOCK_CONTEXT"] =
            "CmdRack(\(processRole.rawValue), pid=\(pid), req=\(correlationID.uuidString.lowercased()))"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_SUDO"] = "1"

        for key in spec.environmentRemovals { env.removeValue(forKey: key) }
        for (key, value) in spec.environmentAdditions { env[key] = value }
        if !allowInteractiveSudo || processRole != .gui {
            env["HOMEBREW_NO_SUDO"] = "1"
            env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        }
        return env
    }

    public func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        let commandSummary = Self.redactedCommandDescription(for: spec)
        guard spec.executablePath.hasPrefix("/") else {
            throw .commandFailed(
                command: commandSummary, exitCode: -1, stderrSummary: "Executable path must be an absolute path."
            )
        }
        guard spec.outputByteLimit > 0 else {
            throw .commandFailed(
                command: commandSummary, exitCode: -1, stderrSummary: "Output byte limit must be positive."
            )
        }
        guard spec.timeout > .zero else {
            throw .commandFailed(
                command: commandSummary, exitCode: Self.timeoutExitCode,
                stderrSummary: "Command timeout must be greater than zero."
            )
        }

        let envDict = buildEnvironmentDictionary(for: spec)
        var subprocessEnv: [Subprocess.Environment.Key: String] = [:]
        subprocessEnv.reserveCapacity(envDict.count)
        for (key, value) in envDict {
            if let envKey = Subprocess.Environment.Key(rawValue: key) { subprocessEnv[envKey] = value }
        }

        var platformOptions = PlatformOptions()
        platformOptions.createSession = true
        platformOptions.teardownSequence = [
            .send(signal: .interrupt, toProcessGroup: true, allowedDurationToNextStep: interruptGracePeriod),
            .gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: terminateGracePeriod),
        ]

        let clock = ContinuousClock()
        let startedAt = clock.now
        let executable = Executable.path(FilePath(spec.executablePath))
        let arguments = Arguments(spec.arguments)
        let workingDirectory = spec.workingDirectory.map { FilePath($0) }
        let environment = Subprocess.Environment.custom(subprocessEnv)
        let outputLimit = spec.outputByteLimit
        let timeout = spec.timeout
        let capturedPlatformOptions = platformOptions
        let capturedPGID = OSAllocatedUnfairLock<pid_t?>(initialState: nil)

        enum RaceOutcome: Sendable {
            case finished(exitCode: Int32, signal: Int32?, stdout: Data, stderr: Data)
            case timedOut
        }

        let outcome: RaceOutcome
        do {
            outcome = try await withThrowingTaskGroup(of: RaceOutcome.self) { group in
                group.addTask {
                    let result = try await Subprocess.run(
                        executable, arguments: arguments, environment: environment,
                        workingDirectory: workingDirectory, platformOptions: capturedPlatformOptions,
                        input: .none, output: .data(limit: outputLimit), error: .data(limit: outputLimit)
                    ) { execution in
                        capturedPGID.withLock { $0 = execution.processIdentifier.value }
                    }
                    switch result.terminationStatus {
                    case let .exited(code):
                        return .finished(
                            exitCode: code, signal: nil, stdout: result.standardOutput, stderr: result.standardError
                        )
                    case let .signaled(sig):
                        return .finished(
                            exitCode: 128 + sig, signal: sig, stdout: result.standardOutput,
                            stderr: result.standardError
                        )
                    }
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return .timedOut
                }
                guard let first = try await group.next() else {
                    throw RackError.commandFailed(
                        command: commandSummary, exitCode: -1,
                        stderrSummary: "Subprocess finished without producing a result."
                    )
                }
                group.cancelAll()
                return first
            }
        } catch let rackError as RackError {
            await Self.cleanupResidualGroupIfNeeded(
                pgid: capturedPGID.withLock { $0 }, interruptGrace: interruptGracePeriod,
                terminateGrace: terminateGracePeriod
            )
            throw rackError
        } catch is CancellationError {
            await Self.cleanupResidualGroupIfNeeded(
                pgid: capturedPGID.withLock { $0 }, interruptGrace: interruptGracePeriod,
                terminateGrace: terminateGracePeriod
            )
            throw .commandFailed(
                command: commandSummary, exitCode: -1, stderrSummary: "Command execution was cancelled."
            )
        } catch {
            await Self.cleanupResidualGroupIfNeeded(
                pgid: capturedPGID.withLock { $0 }, interruptGrace: interruptGracePeriod,
                terminateGrace: terminateGracePeriod
            )
            let redactedDetail = CredentialRedactor.sanitizeAndRedact(String(describing: error), maxLength: 500)
            throw .commandFailed(command: commandSummary, exitCode: -1, stderrSummary: redactedDetail)
        }

        let durationMS = Self.milliseconds(from: startedAt.duration(to: clock.now))
        switch outcome {
        case .timedOut:
            await Self.cleanupResidualGroupIfNeeded(
                pgid: capturedPGID.withLock { $0 }, interruptGrace: interruptGracePeriod,
                terminateGrace: terminateGracePeriod
            )
            throw .commandFailed(
                command: commandSummary, exitCode: Self.timeoutExitCode,
                stderrSummary: "Command timed out after \(timeout)."
            )
        case let .finished(exitCode, signal, stdout, stderr):
            guard spec.acceptedExitCodes.contains(exitCode) else {
                let cleanedStderr = CredentialRedactor.sanitizeAndRedact(
                    String(decoding: stderr, as: UTF8.self), maxLength: 500
                )
                let summary: String =
                    if !cleanedStderr.isEmpty {
                        cleanedStderr
                    } else if let signal {
                        "Process terminated by signal \(signal)."
                    } else {
                        "Process exited with status \(exitCode)."
                    }
                throw .commandFailed(command: commandSummary, exitCode: exitCode, stderrSummary: summary)
            }
            return CommandOutput(exitCode: exitCode, stdout: stdout, stderr: stderr, durationMS: durationMS)
        }
    }

    // MARK: - Residual Process-Group Teardown (ISSUE-021)

    private static func cleanupResidualGroupIfNeeded(
        pgid: pid_t?, interruptGrace: Duration, terminateGrace: Duration
    ) async {
        guard let pgid, pgid > 0, pgid != Darwin.getpgrp() else { return }
        await Task {
            await teardownResidualProcessGroup(
                pgid: pgid, interruptGrace: interruptGrace, terminateGrace: terminateGrace
            )
        }.value
    }

    private static func teardownResidualProcessGroup(
        pgid: pid_t, interruptGrace: Duration, terminateGrace: Duration
    ) async {
        guard isProcessGroupAlive(pgid) else { return }
        _ = Darwin.kill(-pgid, Darwin.SIGINT)
        if await waitForProcessGroupExit(pgid: pgid, maxWait: interruptGrace) { return }
        _ = Darwin.kill(-pgid, Darwin.SIGTERM)
        if await waitForProcessGroupExit(pgid: pgid, maxWait: terminateGrace) { return }
        _ = Darwin.kill(-pgid, Darwin.SIGKILL)
        _ = await waitForProcessGroupExit(pgid: pgid, maxWait: .milliseconds(500))
    }

    private static func isProcessGroupAlive(_ pgid: pid_t) -> Bool {
        if Darwin.kill(-pgid, 0) == 0 { return true }
        return Darwin.errno != Darwin.ESRCH
    }

    private static func waitForProcessGroupExit(pgid: pid_t, maxWait: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: maxWait)
        while isProcessGroupAlive(pgid) {
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    internal static func redactedCommandDescription(for spec: CommandSpec) -> String {
        let redactedParts = ([spec.executablePath] + spec.arguments).map { redactSingleArgument($0) }
        return CredentialRedactor.sanitizeAndRedact(redactedParts.joined(separator: " "), maxLength: 300)
    }

    private static func redactSingleArgument(_ arg: String) -> String {
        let stripped = CredentialRedactor.stripANSIAndNonNewlineControls(arg)
        let envMasked = stripped.replacing(
            #/^((?:["'])?(?:HOMEBREW_GITHUB_API_TOKEN|HOMEBREW_DOCKER_REGISTRY_TOKEN|HOMEBREW_GITHUB_PACKAGES_TOKEN|GITHUB_TOKEN)(?:["'])?[ \t]*[=:][ \t]*).+$/#
        ) { match in "\(match.output.1)[REDACTED]" }
        let bearerMasked = envMasked.replacing(
            #/(?i)^((?:["'])?Authorization(?:["'])?[ \t]*:[ \t]*(?:["'])?Bearer[ \t]+).+$/#
        ) { match in "\(match.output.1)[REDACTED]" }
        return CredentialRedactor.redact(bearerMasked)
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return max(0, Int(seconds * 1_000 + attoseconds / 1_000_000_000_000_000))
    }
}
