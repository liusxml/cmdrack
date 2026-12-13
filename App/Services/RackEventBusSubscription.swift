import Foundation
import RackCore

/// Manages a single cancellable `RackEventBus` subscription on the main actor for module stores.
@MainActor
final class RackEventBusSubscription {
    private var task: Task<Void, Never>?

    deinit {
        task?.cancel()
    }

    var isActive: Bool {
        task != nil
    }

    func ensureStarted(
        on eventBus: RackEventBus,
        force: Bool,
        handler: @escaping @MainActor (RackDomainEvent) async -> Void
    ) {
        guard force || task == nil else { return }
        start(on: eventBus, handler: handler)
    }

    func start(
        on eventBus: RackEventBus,
        handler: @escaping @MainActor (RackDomainEvent) async -> Void
    ) {
        task?.cancel()
        task = Task { @MainActor in
            let stream = await eventBus.subscribe()
            for await event in stream {
                guard !Task.isCancelled else { break }
                await handler(event)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
