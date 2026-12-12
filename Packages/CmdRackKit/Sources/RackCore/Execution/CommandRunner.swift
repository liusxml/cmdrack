public import Foundation
import Subprocess
import System

/// Specification for running a non-interactive structured subprocess via `CommandRunning`.
public struct CommandSpec: Sendable, Equatable {
    /// Phase 0 verified default limit (`32 MB`) to avoid truncation on `vfox ... Available` (~138 KB)
    /// and `brew info --installed --json=v2` (~288 KB), both of which exceed `swift-subprocess`'s 128 KB default.
    public static let defaultOutputByteLimit = 32 * 1024 * 1024
    public static let defaultTimeout: Duration = .seconds(30)

    public let executablePath: String
    public let arguments: [String]
    public let environmentAdditions: [String: String]
    public let workingDirectory: String?
    public let timeout: Duration
    public let acceptedExitCodes: Set<Int32>
    public let outputByteLimit: Int

    public init(
        executablePath: String,
        arguments: [String] = [],
        environmentAdditions: [String: String] = [:],
        workingDirectory: String? = nil,
        timeout: Duration = CommandSpec.defaultTimeout,
        acceptedExitCodes: Set<Int32> = [0],
        outputByteLimit: Int = CommandSpec.defaultOutputByteLimit
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environmentAdditions = environmentAdditions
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

    public var stdoutString: String {
        String(decoding: stdout, as: UTF8.self)
    }

    public var stderrString: String {
        String(decoding: stderr, as: UTF8.self)
    }
}

/// Headless protocol for non-interactive structured pipe command execution.
public protocol CommandRunning: Sendable {
    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput
}

// MARK: - Interactive PTY Dependency Inversion Contract (Implemented by L4 SwiftTermProcessRunner)

public struct InteractiveCommandSpec: Sendable, Equatable {
    public let engine: EngineKind
    public let taskTitle: String
    public let executablePath: String
    public let arguments: [String]
    public let environmentAdditions: [String: String]
    public let workingDirectory: String?
    public let requiresElevationHint: Bool

    public init(
        engine: EngineKind,
        taskTitle: String,
        executablePath: String,
        arguments: [String] = [],
        environmentAdditions: [String: String] = [:],
        workingDirectory: String? = nil,
        requiresElevationHint: Bool = false
    ) {
        self.engine = engine
        self.taskTitle = taskTitle
        self.executablePath = executablePath
        self.arguments = arguments
        self.environmentAdditions = environmentAdditions
        self.workingDirectory = workingDirectory
        self.requiresElevationHint = requiresElevationHint
    }
}

/// Lifecycle events emitted by an interactive PTY runner (intentionally excludes raw PTY bytes).
public enum InteractiveCommandEvent: Sendable, Equatable {
    case started(pid: Int32?)
    case elevationPromptDetected
    case cancellationRequested
    case waitingForElevatedProcessExit
    case exited(exitCode: Int32, durationMS: Int)
}

public struct InteractiveCommandResult: Sendable, Equatable {
    public let exitCode: Int32
    public let wasCancelled: Bool
    public let durationMS: Int

    public init(exitCode: Int32, wasCancelled: Bool, durationMS: Int) {
        self.exitCode = exitCode
        self.wasCancelled = wasCancelled
        self.durationMS = durationMS
    }
}

/// Headless protocol implemented in L4 (`CmdRack.app`) using `SwiftTerm` `LocalProcess`.
public protocol InteractiveCommandRunning: Sendable {
    func run(
        _ spec: InteractiveCommandSpec,
        onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
    ) async throws(RackError) -> InteractiveCommandResult

    func cancelActiveProcess() async
}

extension InteractiveCommandRunning {
    public func run(_ spec: InteractiveCommandSpec) async throws(RackError) -> InteractiveCommandResult {
        try await run(spec, onEvent: nil)
    }
}

// MARK: - StructuredPipeRunner (swift-subprocess 1.0.3)

/// Non-interactive subprocess runner backed by `swift-subprocess 1.0.3` with strict stdout/stderr separation,
/// `32 MB` default capture limit, process-group session teardown, and Homebrew safety environment injection.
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

    /// Constructs the deterministic environment map passed to the subprocess, prepending
    /// Homebrew bin/sbin to `PATH` and injecting `HOMEBREW_NO_SUDO`, `HOMEBREW_NO_AUTO_UPDATE`,
    /// and `HOMEBREW_LOCK_CONTEXT`.
    public func buildEnvironmentDictionary(for spec: CommandSpec) -> [String: String] {
        var env = inheritedEnvironment
        for (key, value) in paths.environment {
            env[key] = value
        }

        let homebrewBin = paths.homebrewPrefixURL.appendingPathComponent("bin", isDirectory: true).path
        let homebrewSbin = paths.homebrewPrefixURL.appendingPathComponent("sbin", isDirectory: true).path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let existingParts = existingPath.split(separator: ":").map(String.init)
        var orderedParts = [homebrewBin, homebrewSbin]
        for part in existingParts where !orderedParts.contains(part) {
            orderedParts.append(part)
        }
        env["PATH"] = orderedParts.joined(separator: ":")

        let pid = ProcessInfo.processInfo.processIdentifier
        env["HOMEBREW_LOCK_CONTEXT"] =
            "CmdRack(\(processRole.rawValue), pid=\(pid), req=\(correlationID.uuidString.lowercased()))"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        env["HOMEBREW_NO_SUDO"] = "1"

        for (key, value) in spec.environmentAdditions {
            env[key] = value
        }

        // Enforce non-interactive guardrails for CLI/MCP and default pipe executions.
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
                command: commandSummary,
                exitCode: -1,
                stderrSummary: "Executable path must be an absolute path."
            )
        }
        guard spec.outputByteLimit > 0 else {
            throw .commandFailed(
                command: commandSummary,
                exitCode: -1,
                stderrSummary: "Output byte limit must be positive."
            )
        }
        guard spec.timeout > .zero else {
            throw .commandFailed(
                command: commandSummary,
                exitCode: Self.timeoutExitCode,
                stderrSummary: "Command timeout must be greater than zero."
            )
        }

        let envDict = buildEnvironmentDictionary(for: spec)
        var subprocessEnv: [Subprocess.Environment.Key: String] = [:]
        subprocessEnv.reserveCapacity(envDict.count)
        for (key, value) in envDict {
            if let envKey = Subprocess.Environment.Key(rawValue: key) {
                subprocessEnv[envKey] = value
            }
        }

        var platformOptions = PlatformOptions()
        platformOptions.createSession = true
        platformOptions.teardownSequence = [
            .send(
                signal: .interrupt,
                toProcessGroup: true,
                allowedDurationToNextStep: interruptGracePeriod
            ),
            .gracefulShutDown(
                toProcessGroup: true,
                allowedDurationToNextStep: terminateGracePeriod
            ),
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

        enum RaceOutcome: Sendable {
            case finished(exitCode: Int32, signal: Int32?, stdout: Data, stderr: Data)
            case timedOut
        }

        let outcome: RaceOutcome
        do {
            outcome = try await withThrowingTaskGroup(of: RaceOutcome.self) { group in
                group.addTask {
                    let result = try await Subprocess.run(
                        executable,
                        arguments: arguments,
                        environment: environment,
                        workingDirectory: workingDirectory,
                        platformOptions: capturedPlatformOptions,
                        output: .data(limit: outputLimit),
                        error: .data(limit: outputLimit)
                    )
                    switch result.terminationStatus {
                    case let .exited(code):
                        return .finished(
                            exitCode: code,
                            signal: nil,
                            stdout: result.standardOutput,
                            stderr: result.standardError
                        )
                    case let .signaled(sig):
                        return .finished(
                            exitCode: 128 + sig,
                            signal: sig,
                            stdout: result.standardOutput,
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
                        command: commandSummary,
                        exitCode: -1,
                        stderrSummary: "Subprocess finished without producing a result."
                    )
                }

                // Cancel the losing task; Swift's task group awaits full process-group teardown
                // and process reaping before exiting this scope.
                group.cancelAll()
                return first
            }
        } catch let rackError as RackError {
            throw rackError
        } catch is CancellationError {
            throw .commandFailed(
                command: commandSummary,
                exitCode: -1,
                stderrSummary: "Command execution was cancelled."
            )
        } catch {
            let redactedDetail = CredentialRedactor.sanitizeUntrustedText(
                CredentialRedactor.redact(String(describing: error)),
                maxLength: 500
            )
            throw .commandFailed(
                command: commandSummary,
                exitCode: -1,
                stderrSummary: redactedDetail
            )
        }

        let elapsed = startedAt.duration(to: clock.now)
        let durationMS = Self.milliseconds(from: elapsed)

        switch outcome {
        case .timedOut:
            throw .commandFailed(
                command: commandSummary,
                exitCode: Self.timeoutExitCode,
                stderrSummary: "Command timed out after \(timeout)."
            )
        case let .finished(exitCode, signal, stdout, stderr):
            guard spec.acceptedExitCodes.contains(exitCode) else {
                let rawStderr = String(decoding: stderr, as: UTF8.self)
                let cleanedStderr = CredentialRedactor.sanitizeUntrustedText(
                    CredentialRedactor.redact(rawStderr),
                    maxLength: 500
                )
                let summary: String
                if !cleanedStderr.isEmpty {
                    summary = cleanedStderr
                } else if let signal {
                    summary = "Process terminated by signal \(signal)."
                } else {
                    summary = "Process exited with status \(exitCode)."
                }
                throw .commandFailed(
                    command: commandSummary,
                    exitCode: exitCode,
                    stderrSummary: summary
                )
            }

            return CommandOutput(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                durationMS: durationMS
            )
        }
    }

    // MARK: - Private Helpers

    private static func redactedCommandDescription(for spec: CommandSpec) -> String {
        let parts = [spec.executablePath] + spec.arguments
        return CredentialRedactor.sanitizeUntrustedText(
            CredentialRedactor.redact(parts.joined(separator: " ")),
            maxLength: 300
        )
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let millis = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        return max(0, Int(millis))
    }
}
