public import Foundation

// MARK: - Interactive PTY Dependency Inversion Contract (Implemented by L4 SwiftTermProcessRunner)

public struct InteractiveCommandSpec: Sendable, Equatable {
    public let engine: EngineKind
    public let taskTitle: String
    public let executablePath: String
    public let arguments: [String]
    public let environmentAdditions: [String: String]
    public let environmentRemovals: Set<String>
    public let workingDirectory: String?
    public let requiresElevationHint: Bool

    public init(
        engine: EngineKind,
        taskTitle: String,
        executablePath: String,
        arguments: [String] = [],
        environmentAdditions: [String: String] = [:],
        environmentRemovals: Set<String> = [],
        workingDirectory: String? = nil,
        requiresElevationHint: Bool = false
    ) {
        self.engine = engine
        self.taskTitle = taskTitle
        self.executablePath = executablePath
        self.arguments = arguments
        self.environmentAdditions = environmentAdditions
        self.environmentRemovals = environmentRemovals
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

/// Exclusive Tab 0 interactive PTY session lease decoupled from non-interactive engine write locks.
public struct PTYSlotHandle: Sendable, Equatable {
    public let slotID: UUID
    public let engine: EngineKind
    public let taskTitle: String
    public let acquiredAt: Date

    public init(
        slotID: UUID = UUID(),
        engine: EngineKind,
        taskTitle: String,
        acquiredAt: Date = Date()
    ) {
        self.slotID = slotID
        self.engine = engine
        self.taskTitle = taskTitle
        self.acquiredAt = acquiredAt
    }
}

/// Contract representing Tab 0 interactive PTY slot ownership checks and operations.
public protocol PTYSlotContract: Sendable {
    func currentPTYSlot() async -> PTYSlotHandle?
    func acquirePTYSlot(engine: EngineKind, taskTitle: String) async throws(RackError) -> PTYSlotHandle
    func releasePTYSlot(_ handle: PTYSlotHandle) async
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
