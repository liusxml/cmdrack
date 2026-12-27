import Foundation
import Observation

/// Lightweight Tier 3 store holding interactive terminal drawer presentation state.
@Observable
@MainActor
final class TerminalDrawerStore {
    var isExpanded = false
    var height: Double = AppShellState.defaultTerminalDrawerHeight
    var activeTabID: UUID?

    func toggle() {
        isExpanded.toggle()
    }

    func expand() {
        isExpanded = true
    }

    func clampHeight(_ proposed: Double) -> Double {
        min(max(proposed, AppShellState.minTerminalDrawerHeight), AppShellState.maxTerminalDrawerHeight)
    }
}
