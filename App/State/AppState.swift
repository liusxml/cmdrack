import Foundation
import Observation
import RackCore

enum SidebarSection: String, CaseIterable, Identifiable, Sendable {
    case overview
    case brew
    case vfox
    case quickLaunch
    case terminal
    case aiMCP

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview:
            String(localized: "nav.overview", defaultValue: "Overview")
        case .brew:
            String(localized: "nav.brew", defaultValue: "Apps · brew")
        case .vfox:
            String(localized: "nav.vfox", defaultValue: "SDKs · vfox")
        case .quickLaunch:
            String(localized: "nav.quick_launch", defaultValue: "Quick Launch")
        case .terminal:
            String(localized: "nav.terminal", defaultValue: "Terminal Tools")
        case .aiMCP:
            String(localized: "nav.ai_mcp", defaultValue: "AI · MCP")
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "gauge.with.dots.needle.33percent"
        case .brew: "shippingbox"
        case .vfox: "wrench.and.screwdriver"
        case .quickLaunch: "bolt.circle"
        case .terminal: "terminal"
        case .aiMCP: "sparkles"
        }
    }

    var accessibilityID: String {
        switch self {
        case .overview: "cmdrack.nav.overview"
        case .brew: "cmdrack.nav.brew"
        case .vfox: "cmdrack.nav.vfox"
        case .quickLaunch: "cmdrack.nav.quicklaunch"
        case .terminal: "cmdrack.nav.terminal"
        case .aiMCP: "cmdrack.nav.mcp"
        }
    }
}

enum ViewMode: String, CaseIterable, Sendable {
    case recommended
    case advanced
}

@Observable
@MainActor
final class AppState {
    var selectedSection: SidebarSection = .overview
    var viewMode: ViewMode = .recommended
    var pendingPlanID: UUID?
    var lastDeepLinkError: String?

    func handleIncomingURL(_ url: URL) {
        guard url.scheme == RackCoreInfo.urlScheme,
            url.host == "review-plan"
        else {
            return
        }
        let candidate = url.pathComponents.dropFirst().first ?? ""
        guard let uuid = UUID(uuidString: candidate) else {
            lastDeepLinkError = RackError.invalidPlanID(raw: candidate).errorDescription
            return
        }
        pendingPlanID = uuid
    }
}
