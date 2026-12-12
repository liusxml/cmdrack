public import Foundation

/// Typed L2 -> L4 domain events broadcast through `RackEventBus`.
public enum RackDomainEvent: Sendable, Equatable {
    case caskInventoryChanged(CaskInventoryChanged)
    case brewInventoryChanged(timestamp: Date)
    case vfoxInventoryChanged(plugin: String?, timestamp: Date)
    case catalogUpdated(source: SyncSource, recordCount: Int, timestamp: Date)
    case diagnosticsUpdated(source: DiagnosticSource, ok: Bool, timestamp: Date)
    case proxyConfigChanged(mode: ProxyMode, timestamp: Date)
    case shellConfigChanged(timestamp: Date)
    case preferencesChanged(viewMode: UIViewMode, timestamp: Date)
    case activeTaskChanged(ActiveTaskSnapshot?)
    case networkStatusChanged(isOnline: Bool, timestamp: Date)
}

/// Multi-subscriber typed async event bus for L2 -> L4 reactive state updates.
public actor RackEventBus {
    private var continuations: [UUID: AsyncStream<RackDomainEvent>.Continuation] = [:]

    public init() {}

    /// Registers a new subscriber stream; automatically removes the subscriber on stream termination or cancellation.
    public func subscribe(
        bufferingPolicy: AsyncStream<RackDomainEvent>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) -> AsyncStream<RackDomainEvent> {
        let subscriberID = UUID()
        return AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            self.continuations[subscriberID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeSubscriber(id: subscriberID)
                }
            }
        }
    }

    /// Broadcasts `event` to all currently registered subscribers.
    public func publish(_ event: RackDomainEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    /// Number of active subscribers currently registered on this bus.
    public var subscriberCount: Int {
        continuations.count
    }

    /// Completes all active subscriber streams and clears the registry.
    public func finishAll() {
        let active = Array(continuations.values)
        continuations.removeAll()
        for continuation in active {
            continuation.finish()
        }
    }

    private func removeSubscriber(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}

/// In-process single-writer coordinator per `EngineKind` (`brew` / `vfox`).
/// Prevents concurrent mutating operations on the same engine and broadcasts task lifecycle events
/// strictly in state-transition order via a serialized FIFO drain queue on `RackEventBus`.
public actor EngineCoordinator {
    public let eventBus: RackEventBus
    private var activeTasks: [EngineKind: ActiveTaskSnapshot] = [:]
    private var pendingBroadcasts: [(seq: UInt64, snapshot: ActiveTaskSnapshot?)] = []
    private var broadcastWaiters: [(targetSeq: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
    private var nextBroadcastSeq: UInt64 = 0
    private var publishedBroadcastSeq: UInt64 = 0
    private var isDrainingBroadcasts = false

    public init(eventBus: RackEventBus = RackEventBus()) {
        self.eventBus = eventBus
    }

    public func activeTask(for engine: EngineKind) -> ActiveTaskSnapshot? {
        activeTasks[engine]
    }

    public func allActiveTasks() -> [ActiveTaskSnapshot] {
        activeTasks.values.sorted { $0.startedAt < $1.startedAt }
    }

    public var hasAnyActiveTask: Bool {
        !activeTasks.isEmpty
    }

    /// Acquires the exclusive write slot for `engine` before any suspension point,
    /// throwing `RackError.engineBusy` if another write task is already active on that engine.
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
            engine: engine,
            title: title,
            target: target,
            requiresElevation: requiresElevation
        )
        // Store synchronously before awaiting broadcast to remain actor-reentrancy safe.
        activeTasks[engine] = snapshot
        await enqueueBroadcast(snapshot)
        return snapshot
    }

    /// Releases the exclusive write slot for `snapshot` (matched by `taskID`) and broadcasts the updated active task.
    public func endTask(_ snapshot: ActiveTaskSnapshot) async {
        guard activeTasks[snapshot.engine]?.taskID == snapshot.taskID else {
            return
        }
        activeTasks.removeValue(forKey: snapshot.engine)
        let remaining = activeTasks.values.sorted { $0.startedAt < $1.startedAt }.first
        await enqueueBroadcast(remaining)
    }

    /// Runs `operation` exclusively for `engine`, automatically releasing the write slot and broadcasting
    /// start/finish events on both success and thrown error paths.
    public func runExclusive<T: Sendable>(
        engine: EngineKind,
        title: String,
        target: String? = nil,
        requiresElevation: Bool = false,
        operation: @Sendable (ActiveTaskSnapshot) async throws(RackError) -> T
    ) async throws(RackError) -> T {
        let snapshot = try await beginTask(
            engine: engine,
            title: title,
            target: target,
            requiresElevation: requiresElevation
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
