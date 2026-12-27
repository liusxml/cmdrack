import Foundation
import Observation
import RackCore

/// Focus targets inside `TerminalToolsView` for typed cross-module navigation.
enum TerminalFocusSection: String, Sendable, Equatable {
    case startupChain
    case environmentVariables
    case aliases
    case presets
}

/// Typed cross-module navigation intent routed through `AppShellState.navigate(to:)`.
///
/// Replaces ad-hoc `selectedSection = ...` assignments and static global handoffs
/// (such as the legacy `VfoxStore.pendingPluginSelection`) so filter/search/selection
/// context survives across module transitions.
enum AppNavigationIntent: Sendable, Equatable {
    case overview
    case brew(filter: BrewFilterCategory? = nil, query: String? = nil, selectToken: String? = nil)
    case vfox(selectPlugin: String? = nil)
    case quickLaunch(filter: QuickLaunchOriginFilter? = nil)
    case terminal(focusSection: TerminalFocusSection? = nil)
    case aiMCP

    var section: SidebarSection {
        switch self {
        case .overview:
            .overview
        case .brew:
            .brew
        case .vfox:
            .vfox
        case .quickLaunch:
            .quickLaunch
        case .terminal:
            .terminal
        case .aiMCP:
            .aiMCP
        }
    }
}

/// Lightweight value snapshot driving live Sidebar badges without eagerly activating
/// every module store at launch.
struct SidebarBadgesSnapshot: Sendable, Equatable {
    var outdatedBrewCount: Int = 0
    var hasOverviewWarning: Bool = false
    var hasPendingShellSync: Bool = false
    var hasMCPAttention: Bool = false
}

/// Persistent shell-owned container hoisting all 6 per-module `@Observable @MainActor` stores.
///
/// Stores are created lazily on first access and retained across sidebar switches so
/// search queries, filters, selection IDs, and unsaved drafts are preserved. Inactive stores
/// only set a dirty flag (`needsRefresh`) on background `RackEventBus` updates and refresh
/// incrementally when their section becomes active again.
@Observable
@MainActor
final class WorkspaceStores {
    @ObservationIgnored private weak var appState: AppShellState?
    @ObservationIgnored private var overviewStore: OverviewStore?
    @ObservationIgnored private var brewStore: BrewStore?
    @ObservationIgnored private var vfoxStore: VfoxStore?
    @ObservationIgnored private var quickLaunchStore: QuickLaunchStore?
    @ObservationIgnored private var terminalStore: TerminalStore?
    @ObservationIgnored private var aiMCPStore: AIMCPStore?

    init() {}

    func attach(to appState: AppShellState) {
        self.appState = appState
    }

    // MARK: - Lazy Module Store Accessors

    var overview: OverviewStore {
        if let existing = overviewStore {
            return existing
        }
        let created = OverviewStore()
        overviewStore = created
        return created
    }

    var brew: BrewStore {
        if let existing = brewStore {
            return existing
        }
        let created = BrewStore()
        if let appState {
            created.bindAppStateIfNeeded(appState)
            created.isInspectorPresented = appState.isBrewInspectorPresented
        }
        brewStore = created
        return created
    }

    var vfox: VfoxStore {
        if let existing = vfoxStore {
            return existing
        }
        let created = VfoxStore()
        vfoxStore = created
        return created
    }

    var quickLaunch: QuickLaunchStore {
        if let existing = quickLaunchStore {
            return existing
        }
        let created = QuickLaunchStore()
        quickLaunchStore = created
        return created
    }

    var terminal: TerminalStore {
        if let existing = terminalStore {
            return existing
        }
        let created = TerminalStore()
        terminalStore = created
        return created
    }

    var aiMCP: AIMCPStore {
        if let existing = aiMCPStore {
            return existing
        }
        let created = AIMCPStore()
        aiMCPStore = created
        return created
    }

    // MARK: - KeyPath-Compatible Active Search Projection

    /// KeyPath-compatible search projection for the currently active searchable section.
    ///
    /// Enables `@Bindable` `$workspaceStores.activeSearchQuery` without allocating
    /// closure-based `Binding(get:set:)` wrappers.
    var activeSearchQuery: String {
        get {
            guard let section = appState?.selectedSection else { return "" }
            switch section {
            case .brew:
                return brew.searchQuery
            case .vfox:
                return vfox.pluginSearchQuery
            case .quickLaunch:
                return quickLaunch.searchQuery
            case .overview, .terminal, .aiMCP:
                return ""
            }
        }
        set {
            guard let section = appState?.selectedSection else { return }
            switch section {
            case .brew:
                brew.searchQuery = newValue
            case .vfox:
                vfox.pluginSearchQuery = newValue
            case .quickLaunch:
                quickLaunch.searchQuery = newValue
            case .overview, .terminal, .aiMCP:
                break
            }
        }
    }

    /// Reports whether the overview store (if already instantiated) currently has active warnings.
    var loadedOverviewHasWarning: Bool {
        overviewStore?.hasAnyDiagnosticWarning ?? false
    }

    // MARK: - Lifecycle Coordination

    /// Marks every instantiated store outside `activeSection` dirty so it performs an
    /// incremental refresh the next time its section becomes visible.
    func markInactiveStoresDirty(activeSection: SidebarSection) {
        if activeSection != .overview { overviewStore?.markDirty() }
        if activeSection != .brew { brewStore?.markDirty() }
        if activeSection != .vfox { vfoxStore?.markDirty() }
        if activeSection != .quickLaunch { quickLaunchStore?.markDirty() }
        if activeSection != .terminal { terminalStore?.markDirty() }
        if activeSection != .aiMCP { aiMCPStore?.markDirty() }
    }

    /// Cancels all background event-bus listeners owned by instantiated stores.
    func stopAll() {
        overviewStore?.stop()
        brewStore?.stop()
        vfoxStore?.stop()
        quickLaunchStore?.stopListening()
        terminalStore?.stopListening()
        aiMCPStore?.stopListening()
    }

    /// Resets cached state and rebinds every instantiated store to a freshly rebuilt
    /// `AppShellState` service container (for example, after `Clean Managed Data`).
    ///
    /// Only the currently active section reloads immediately; inactive stores are cleared,
    /// rebound to the new `RackEventBus`, and marked dirty until next visited.
    func resetAndRebind(to appState: AppShellState) async {
        self.appState = appState
        let activeSection = appState.selectedSection

        overviewStore?.resetForCleanup(rebindTo: appState)
        brewStore?.resetForCleanup(rebindTo: appState)
        vfoxStore?.resetForCleanup(rebindTo: appState)
        quickLaunchStore?.resetForCleanup(rebindTo: appState)
        terminalStore?.resetForCleanup(rebindTo: appState)
        aiMCPStore?.resetForCleanup(rebindTo: appState)

        switch activeSection {
        case .overview:
            if let store = overviewStore {
                await store.activate(with: appState)
            }
        case .brew:
            if let store = brewStore {
                await store.activate(with: appState)
            }
        case .vfox:
            if let store = vfoxStore {
                await store.activate(with: appState)
            }
        case .quickLaunch:
            if let store = quickLaunchStore {
                await store.activate(with: appState)
            }
        case .terminal:
            if let store = terminalStore {
                await store.activate(with: appState)
            }
        case .aiMCP:
            if let store = aiMCPStore {
                await store.activate(with: appState)
            }
        }
    }
}
