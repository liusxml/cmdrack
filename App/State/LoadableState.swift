import Foundation

/// Preserves the last known value during refreshes or transient failures to prevent flash-to-blank.
enum LoadableState<Value> {
    case idle
    case loading(previous: Value?)
    case loaded(Value)
    case failed(message: String, previous: Value?)

    var value: Value? {
        switch self {
        case .idle:
            nil
        case let .loading(previous):
            previous
        case let .loaded(current):
            current
        case let .failed(_, previous):
            previous
        }
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var errorMessage: String? {
        if case let .failed(message, _) = self { return message }
        return nil
    }

    mutating func beginLoading() {
        self = .loading(previous: value)
    }

    mutating func succeed(_ newValue: Value) {
        self = .loaded(newValue)
    }

    mutating func fail(message: String) {
        self = .failed(message: message, previous: value)
    }
}

extension LoadableState: Equatable where Value: Equatable {}
extension LoadableState: Sendable where Value: Sendable {}
