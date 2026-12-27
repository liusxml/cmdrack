import Foundation
import Synchronization

/// Single step in a `CommandSaga` transactional workflow with an optional rollback hook.
public struct SagaStep: Sendable {
    public let name: String
    public let execute: @Sendable () async throws(RackError) -> Void
    public let rollback: (@Sendable () async -> Void)?

    public init(
        name: String,
        execute: @escaping @Sendable () async throws(RackError) -> Void,
        rollback: (@Sendable () async -> Void)? = nil
    ) {
        self.name = name
        self.execute = execute
        self.rollback = rollback
    }
}

/// Multi-step transactional orchestrator. Aborts remaining steps on the first failure
/// and executes completed steps' rollback hooks in reverse (LIFO) order.
public enum CommandSaga: Sendable {
    public static func run(steps: [SagaStep]) async throws(RackError) {
        var completedRollbacks: [@Sendable () async -> Void] = []
        for step in steps {
            do {
                try Task.checkCancellation()
            } catch {
                await runRollbacks(completedRollbacks)
                throw .commandFailed(
                    command: step.name, exitCode: -1, stderrSummary: "Saga cancelled before step '\(step.name)'."
                )
            }
            do {
                try await step.execute()
                if let rollback = step.rollback { completedRollbacks.append(rollback) }
            } catch {
                await runRollbacks(completedRollbacks)
                throw error
            }
        }
    }

    private static func runRollbacks(_ rollbacks: [@Sendable () async -> Void]) async {
        guard !rollbacks.isEmpty else { return }
        let snapshot = rollbacks
        // Unstructured Task avoids inheriting caller cancellation so LIFO rollbacks always finish.
        await Task {
            for rollback in snapshot.reversed() {
                await rollback()
            }
        }.value
    }
}

/// In-process coordinator isolating per-engine write locks (`.brew` / `.vfox`), the single Tab 0
/// PTY execution slot, a bounded 16-slot cancellable FIFO write queue, and serialized lifecycle
/// broadcasts onto `RackEventBus`.
public actor EngineCoordinator: PTYSlotContract {
    public static let maxQueuedWrites = 16

    public let eventBus: RackEventBus
    private var activeTasks: [EngineKind: ActiveTaskSnapshot] = [:]
    private var activePTYSlot: PTYSlotHandle?
    private var writeQueues: [EngineKind: [QueuedWrite]] = [:]
    private var pendingBroadcasts: [(seq: UInt64, snapshot: ActiveTaskSnapshot?)] = []
    private var broadcastWaiters: [(targetSeq: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
    private var nextBroadcastSeq: UInt64 = 0
    private var publishedBroadcastSeq: UInt64 = 0
    private var isDrainingBroadcasts = false

    private struct QueuedWrite {
        let id: UUID
        let snapshot: ActiveTaskSnapshot
        let continuation: CheckedContinuation<Bool, Never>
    }

    public init(eventBus: RackEventBus = RackEventBus()) {
        self.eventBus = eventBus
    }

    public func activeTask(for engine: EngineKind) -> ActiveTaskSnapshot? {
        activeTasks[engine]
    }

    public func allActiveTasks() -> [ActiveTaskSnapshot] {
        activeTasks.values.sorted { $0.startedAt < $1.startedAt }
    }

    public var hasAnyActiveTask: Bool { !activeTasks.isEmpty }

    public func queuedWriteCount(for engine: EngineKind? = nil) -> Int {
        if let engine { return writeQueues[engine]?.count ?? 0 }
        return writeQueues.values.reduce(0) { $0 + $1.count }
    }

    // MARK: - Decoupled Tab 0 PTY Slot

    public func currentPTYSlot() -> PTYSlotHandle? { activePTYSlot }
    public var isPTYSlotBusy: Bool { activePTYSlot != nil }

    public func acquirePTYSlot(engine: EngineKind, taskTitle: String) throws(RackError) -> PTYSlotHandle {
        if let existing = activePTYSlot {
            throw .engineBusy(engine: "pty", activeTask: existing.taskTitle)
        }
        let handle = PTYSlotHandle(engine: engine, taskTitle: taskTitle)
        activePTYSlot = handle
        return handle
    }

    public func releasePTYSlot(_ handle: PTYSlotHandle) {
        guard activePTYSlot?.slotID == handle.slotID else { return }
        activePTYSlot = nil
    }

    public func runOnPTYSlot<T: Sendable>(
        engine: EngineKind,
        taskTitle: String,
        operation: @Sendable (PTYSlotHandle) async throws(RackError) -> T
    ) async throws(RackError) -> T {
        let handle = try acquirePTYSlot(engine: engine, taskTitle: taskTitle)
        do {
            let value = try await operation(handle)
            releasePTYSlot(handle)
            return value
        } catch {
            releasePTYSlot(handle)
            throw error
        }
    }

    // MARK: - Per-Engine Exclusive Write Lock

    /// Acquires the exclusive write slot for `engine` immediately, throwing `RackError.engineBusy`
    /// if another write task is already active on that engine.
    public func beginTask(
        engine: EngineKind,
        title: String,
        target: String? = nil,
        requiresElevation: Bool = false
    ) async throws(RackError) -> ActiveTaskSnapshot {
        if let existing = activeTasks[engine] {
            throw .engineBusy(engine: engine.rawValue, activeTask: existing.title)
        }
        let snapshot = ActiveTaskSnapshot(
            engine: engine, title: title, target: target, requiresElevation: requiresElevation
        )
        activeTasks[engine] = snapshot
        await enqueueBroadcast(snapshot)
        return snapshot
    }

    /// Releases `snapshot` (matched by `taskID`). If FIFO write waiters are queued for that engine,
    /// hands ownership directly to the head waiter without opening a barge-in window.
    public func endTask(_ snapshot: ActiveTaskSnapshot) async {
        guard activeTasks[snapshot.engine]?.taskID == snapshot.taskID else { return }
        if var queue = writeQueues[snapshot.engine], !queue.isEmpty {
            let next = queue.removeFirst()
            writeQueues[snapshot.engine] = queue.isEmpty ? nil : queue
            activeTasks[snapshot.engine] = next.snapshot
            await enqueueBroadcast(next.snapshot)
            next.continuation.resume(returning: true)
            return
        }
        activeTasks.removeValue(forKey: snapshot.engine)
        let remaining = activeTasks.values.sorted { $0.startedAt < $1.startedAt }.first
        await enqueueBroadcast(remaining)
    }

    public func runExclusive<T: Sendable>(
        engine: EngineKind,
        title: String,
        target: String? = nil,
        requiresElevation: Bool = false,
        operation: @Sendable (ActiveTaskSnapshot) async throws(RackError) -> T
    ) async throws(RackError) -> T {
        let snapshot = try await beginTask(
            engine: engine, title: title, target: target, requiresElevation: requiresElevation
        )
        do {
            let result = try await operation(snapshot)
            await endTask(snapshot)
            return result
        } catch {
            await endTask(snapshot)
            throw error
        }
    }

    // MARK: - Bounded 16-Slot Cancellable FIFO Write Queue

    /// Acquires the engine write lock in strict FIFO order (up to `maxQueuedWrites = 16` pending slots).
    /// Rejects immediately with `RackError.engineBusy` when the queue is full and removes cancelled
    /// waiters without leaking slots.
    public nonisolated func enqueueWrite<T: Sendable>(
        engine: EngineKind,
        title: String,
        target: String? = nil,
        requiresElevation: Bool = false,
        operation: @Sendable (ActiveTaskSnapshot) async throws(RackError) -> T
    ) async throws(RackError) -> T {
        let snapshot = try await acquireQueuedSlot(
            engine: engine, title: title, target: target, requiresElevation: requiresElevation
        )
        if Task.isCancelled {
            await endTask(snapshot)
            throw .commandFailed(command: title, exitCode: -1, stderrSummary: "Queued write was cancelled.")
        }
        do {
            let result = try await operation(snapshot)
            await endTask(snapshot)
            return result
        } catch {
            await endTask(snapshot)
            throw error
        }
    }

    private func acquireQueuedSlot(
        engine: EngineKind,
        title: String,
        target: String?,
        requiresElevation: Bool
    ) async throws(RackError) -> ActiveTaskSnapshot {
        if Task.isCancelled {
            throw .commandFailed(command: title, exitCode: -1, stderrSummary: "Queued write was cancelled.")
        }
        let snapshot = ActiveTaskSnapshot(
            engine: engine, title: title, target: target, requiresElevation: requiresElevation
        )
        if activeTasks[engine] == nil && (writeQueues[engine]?.isEmpty ?? true) {
            activeTasks[engine] = snapshot
            await enqueueBroadcast(snapshot)
            return snapshot
        }
        let currentCount = writeQueues[engine]?.count ?? 0
        guard currentCount < Self.maxQueuedWrites else {
            throw .engineBusy(engine: engine.rawValue, activeTask: "Write queue full (\(Self.maxQueuedWrites))")
        }
        let waiterID = UUID()
        let acquired = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                var queue = writeQueues[engine] ?? []
                queue.append(QueuedWrite(id: waiterID, snapshot: snapshot, continuation: continuation))
                writeQueues[engine] = queue
            }
        } onCancel: {
            Task { await self.cancelQueuedWrite(engine: engine, waiterID: waiterID) }
        }
        guard acquired else {
            throw .commandFailed(command: title, exitCode: -1, stderrSummary: "Queued write was cancelled.")
        }
        return snapshot
    }

    private func cancelQueuedWrite(engine: EngineKind, waiterID: UUID) {
        guard var queue = writeQueues[engine], let idx = queue.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let removed = queue.remove(at: idx)
        writeQueues[engine] = queue.isEmpty ? nil : queue
        removed.continuation.resume(returning: false)
    }

    // MARK: - Serialized FIFO Lifecycle Broadcast Queue

    private func enqueueBroadcast(_ snapshot: ActiveTaskSnapshot?) async {
        nextBroadcastSeq += 1
        let targetSeq = nextBroadcastSeq
        pendingBroadcasts.append((seq: targetSeq, snapshot: snapshot))

        if !isDrainingBroadcasts {
            isDrainingBroadcasts = true
            while !pendingBroadcasts.isEmpty {
                let item = pendingBroadcasts.removeFirst()
                await eventBus.publish(.activeTaskChanged(item.snapshot))
                publishedBroadcastSeq = item.seq
                resumeCompletedWaiters()
            }
            isDrainingBroadcasts = false
            resumeCompletedWaiters()
            return
        }
        guard publishedBroadcastSeq < targetSeq else { return }
        await withCheckedContinuation { continuation in
            broadcastWaiters.append((targetSeq: targetSeq, continuation: continuation))
        }
    }

    private func resumeCompletedWaiters() {
        var remaining: [(targetSeq: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in broadcastWaiters {
            if waiter.targetSeq <= publishedBroadcastSeq {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        broadcastWaiters = remaining
    }
}

/// Coalesces concurrent identical read-only executions while allowing individual waiters
/// to cancel immediately without aborting other active waiters.
internal final class SingleFlightBox: @unchecked Sendable {
    private struct State {
        var activeWaiters: Set<UUID> = []
        var continuations: [UUID: CheckedContinuation<Result<CommandOutput, any Error>, Never>] = [:]
        var cancelledWaiters: Set<UUID> = []
        var closedForJoin = false
        var result: Result<CommandOutput, any Error>?
    }

    let id = UUID()
    private let state: Mutex<State>
    private let taskBox = Mutex<Task<CommandOutput, any Error>?>(nil)

    init(initialWaiter: UUID) {
        self.state = Mutex(State(activeWaiters: [initialWaiter]))
    }

    func setTask(_ task: Task<CommandOutput, any Error>) {
        taskBox.withLock { $0 = task }
    }

    func cancelIfClosed() {
        if state.withLock({ $0.closedForJoin }) {
            taskBox.withLock { $0 }?.cancel()
        }
    }

    func addWaiter(_ waiterID: UUID) -> Bool {
        state.withLock { box in
            guard box.result == nil, !box.closedForJoin else { return false }
            box.activeWaiters.insert(waiterID)
            return true
        }
    }

    func awaitResult(
        waiterID: UUID,
        cancelledError: RackError,
        onEmpty: @escaping @Sendable () -> Void
    ) async -> Result<CommandOutput, any Error> {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Result<CommandOutput, any Error>? = state.withLock { box in
                    if box.cancelledWaiters.remove(waiterID) != nil {
                        return .failure(cancelledError)
                    }
                    if let completed = box.result {
                        box.activeWaiters.remove(waiterID)
                        return completed
                    }
                    box.continuations[waiterID] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: {
            let outcome = self.state.withLock {
                box -> (CheckedContinuation<Result<CommandOutput, any Error>, Never>?, Bool) in
                guard box.result == nil else { return (nil, false) }
                box.activeWaiters.remove(waiterID)
                let continuation = box.continuations.removeValue(forKey: waiterID)
                if continuation == nil {
                    box.cancelledWaiters.insert(waiterID)
                }
                let shouldClose = box.activeWaiters.isEmpty
                if shouldClose {
                    box.closedForJoin = true
                }
                return (continuation, shouldClose)
            }
            outcome.0?.resume(returning: .failure(cancelledError))
            if outcome.1 {
                onEmpty()
            }
        }
    }

    func complete(with result: Result<CommandOutput, any Error>) {
        let pending = state.withLock { box -> [CheckedContinuation<Result<CommandOutput, any Error>, Never>] in
            guard box.result == nil else { return [] }
            box.result = result
            let list = Array(box.continuations.values)
            box.continuations.removeAll()
            box.activeWaiters.removeAll()
            box.cancelledWaiters.removeAll()
            return list
        }
        for continuation in pending {
            continuation.resume(returning: result)
        }
    }
}
