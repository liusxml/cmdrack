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

/// Filesystem and lifecycle reconciliation events broadcast through `RackEventBus`.
public enum RackEvent: Sendable, Equatable {
    case brewInventoryChanged(paths: [String], timestamp: Date)
    case vfoxInventoryChanged(plugin: String?, paths: [String], timestamp: Date)
    case configChanged(paths: [String], timestamp: Date)
    case wakeOrMountReconcile(reason: String, timestamp: Date)
    case volumeDisconnected(paths: [String], timestamp: Date)
}

/// Multi-subscriber typed async event bus for L2 -> L4 reactive state updates.
public actor RackEventBus {
    private var continuations: [UUID: AsyncStream<RackDomainEvent>.Continuation] = [:]
    private var rackEventContinuations: [UUID: AsyncStream<RackEvent>.Continuation] = [:]

    public init() {}

    /// Registers a new `RackDomainEvent` subscriber; automatically unsubscribes on termination or cancellation.
    public func subscribe(
        bufferingPolicy: AsyncStream<RackDomainEvent>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) -> AsyncStream<RackDomainEvent> {
        let subscriberID = UUID()
        return AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            self.continuations[subscriberID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeDomainSubscriber(id: subscriberID) }
            }
        }
    }

    /// Registers a new `RackEvent` subscriber; automatically unsubscribes on termination or cancellation.
    public func subscribeRackEvents(
        bufferingPolicy: AsyncStream<RackEvent>.Continuation.BufferingPolicy = .bufferingNewest(64)
    ) -> AsyncStream<RackEvent> {
        let subscriberID = UUID()
        return AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
            self.rackEventContinuations[subscriberID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeRackEventSubscriber(id: subscriberID) }
            }
        }
    }

    /// Broadcasts a `RackDomainEvent` to all currently registered domain subscribers.
    public func publish(_ event: RackDomainEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    /// Broadcasts a `RackEvent` to all currently registered filesystem/lifecycle subscribers.
    public func publish(_ event: RackEvent) {
        for continuation in rackEventContinuations.values {
            continuation.yield(event)
        }
    }

    /// Number of active `RackDomainEvent` subscribers registered on this bus.
    public var subscriberCount: Int {
        continuations.count
    }

    /// Number of active `RackEvent` subscribers registered on this bus.
    public var rackEventSubscriberCount: Int {
        rackEventContinuations.count
    }

    /// Completes all active subscriber streams and clears both registries.
    public func finishAll() {
        let domainActive = Array(continuations.values)
        continuations.removeAll()
        for continuation in domainActive {
            continuation.finish()
        }
        let rackActive = Array(rackEventContinuations.values)
        rackEventContinuations.removeAll()
        for continuation in rackActive {
            continuation.finish()
        }
    }

    private func removeDomainSubscriber(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func removeRackEventSubscriber(id: UUID) {
        rackEventContinuations.removeValue(forKey: id)
    }
}
