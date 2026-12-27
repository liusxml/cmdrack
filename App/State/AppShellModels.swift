import Foundation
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

    var subtitle: String {
        switch self {
        case .overview:
            String(
                localized: "section.placeholder.overview",
                defaultValue: "System health, installed counts, Homebrew vulnerability summary, and doctor diagnostics."
            )
        case .brew:
            String(
                localized: "section.placeholder.brew",
                defaultValue:
                    "Local FTS5 Homebrew search, dry-run plans, runtime guardrails, and Formula/Cask lifecycle."
            )
        case .vfox:
            String(
                localized: "section.placeholder.vfox",
                defaultValue:
                    "vfox plugin registry, 12-hour cached remote versions, global defaults, and project .vfox.toml bindings."
            )
        case .quickLaunch:
            String(
                localized: "section.placeholder.quick_launch",
                defaultValue:
                    "Short-alias registry for installed applications synced with Quick Launcher and Zsh functions."
            )
        case .terminal:
            String(
                localized: "section.placeholder.terminal",
                defaultValue:
                    "Zsh startup-chain inspection, modern CLI presets, managed environment variables, and aliases."
            )
        case .aiMCP:
            String(
                localized: "section.placeholder.ai_mcp",
                defaultValue:
                    "Read-only cmdrack CLI symlink, Coding Agent SKILL.md export, Claude Desktop MCP setup, and audit log."
            )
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

    var sectionAccessibilityID: String {
        switch self {
        case .overview: "cmdrack.section.overview"
        case .brew: "cmdrack.section.brew"
        case .vfox: "cmdrack.section.vfox"
        case .quickLaunch: "cmdrack.section.quicklaunch"
        case .terminal: "cmdrack.section.terminal"
        case .aiMCP: "cmdrack.section.mcp"
        }
    }
}

struct PresentedActionPlan: Identifiable, Sendable, Equatable {
    var id: UUID { plan.planID }
    let plan: ActionPlan
    var completedOperationIndices: Set<Int>

    init(plan: ActionPlan, completedOperationIndices: Set<Int> = []) {
        self.plan = plan
        self.completedOperationIndices = completedOperationIndices
    }
}

struct ApprovedPlanOperation: Sendable {
    let index: Int
    let operation: PlanOperation
    let brewPlan: BrewMutationPlan?
}

struct ActivePlanExecutionStatus: Sendable, Equatable {
    let planID: UUID
    let completedCount: Int
    let totalCount: Int
    let currentStepDescription: String
}
