import Foundation

/// Coordinates debounced, auto-cancelling async operations with a monotonic generation token
/// so stale completions never overwrite newer UI state.
@MainActor
final class LatestTaskGate {
    private var activeTask: Task<Void, Never>?
    private(set) var generation: UInt64 = 0

    @discardableResult
    func schedule(
        debounce: Duration,
        operation: @escaping @MainActor (_ generation: UInt64, _ gate: LatestTaskGate) async -> Void
    ) -> UInt64 {
        activeTask?.cancel()
        generation &+= 1
        let capturedGeneration = generation
        activeTask = Task { @MainActor [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled, let self, self.isCurrent(capturedGeneration) else { return }
            await operation(capturedGeneration, self)
        }
        return capturedGeneration
    }

    @discardableResult
    func runImmediately(
        operation: @escaping @MainActor (_ generation: UInt64, _ gate: LatestTaskGate) async -> Void
    ) -> UInt64 {
        schedule(debounce: .zero, operation: operation)
    }

    func isCurrent(_ token: UInt64) -> Bool {
        generation == token && !Task.isCancelled
    }

    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
    }
}
