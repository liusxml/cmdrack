import SwiftUI

/// Isolates pure side-effect `.onChange` subscriptions to `AppShellState` trigger counters
/// so incrementing a trigger invalidates only this lightweight modifier rather than
/// re-evaluating a large section root view body.
struct RackSectionTriggersModifier: ViewModifier {
    let appState: AppShellState
    let section: SidebarSection
    let onRefresh: (@MainActor () async -> Void)?
    let onSearchFocus: (@MainActor () -> Void)?
    let onForegroundRefresh: (@MainActor () async -> Void)?

    func body(content: Content) -> some View {
        content
            .onChange(of: appState.refreshTrigger) { _, _ in
                guard appState.selectedSection == section, let onRefresh else { return }
                Task { @MainActor in
                    await onRefresh()
                }
            }
            .onChange(of: appState.searchFocusTrigger) { _, _ in
                guard appState.selectedSection == section else { return }
                onSearchFocus?()
            }
            .onChange(of: appState.foregroundRefreshToken) { _, _ in
                guard appState.selectedSection == section, let onForegroundRefresh else { return }
                Task { @MainActor in
                    await onForegroundRefresh()
                }
            }
    }
}

extension View {
    func rackSectionTriggers(
        appState: AppShellState,
        section: SidebarSection,
        onRefresh: (@MainActor () async -> Void)? = nil,
        onSearchFocus: (@MainActor () -> Void)? = nil,
        onForegroundRefresh: (@MainActor () async -> Void)? = nil
    ) -> some View {
        modifier(
            RackSectionTriggersModifier(
                appState: appState,
                section: section,
                onRefresh: onRefresh,
                onSearchFocus: onSearchFocus,
                onForegroundRefresh: onForegroundRefresh
            )
        )
    }
}
