public import Foundation

public struct ActionPlanStepResult: Sendable, Equatable {
    public let index: Int
    public let operation: PlanOperation
    public let succeeded: Bool
    public let summary: String
    public let error: RackError?

    public init(index: Int, operation: PlanOperation, succeeded: Bool, summary: String, error: RackError? = nil) {
        self.index = index
        self.operation = operation
        self.succeeded = succeeded
        self.summary = summary
        self.error = error
    }
}

public struct ActionPlanWorkflowResult: Sendable, Equatable {
    public let planID: UUID
    public let steps: [ActionPlanStepResult]
    public let completedCount: Int
    public let aborted: Bool

    public init(planID: UUID, steps: [ActionPlanStepResult], completedCount: Int, aborted: Bool) {
        self.planID = planID
        self.steps = steps
        self.completedCount = completedCount
        self.aborted = aborted
    }
}

/// Centralizes pure-intent `ActionPlan` validation and sequential Brew/Vfox execution
/// so thin L4 stores delegate plan orchestration directly to `RackCore`.
public struct ActionPlanWorkflowUseCase: Sendable {
    public typealias OperationExecutor = @Sendable (PlanOperation) async throws(RackError) -> String

    private let nowProvider: @Sendable () -> Date

    public init(nowProvider: @escaping @Sendable () -> Date = Date.init) {
        self.nowProvider = nowProvider
    }

    /// Validates expiry, pure-intent target syntax, and ADR-5 Option 1 self-upgrade rules.
    public func validate(_ plan: ActionPlan, at referenceDate: Date? = nil) throws(RackError) {
        let now = referenceDate ?? nowProvider()
        guard !plan.isExpired(at: now) else {
            throw .planNotFoundOrExpired(planID: plan.planID.uuidString.lowercased())
        }
        guard !plan.operations.isEmpty else {
            throw .invalidPlanID(raw: "empty-operations")
        }
        for op in plan.operations {
            guard op.hasValidTarget else {
                throw .commandFailed(
                    command: "action-plan", exitCode: 2, stderrSummary: "Invalid ActionPlan target '\(op.target)'."
                )
            }
            if op.engine == .brew, op.packageKind == .cask, op.action == .upgrade || op.action == .install {
                let brewAction: BrewMutationAction = op.action == .install ? .install : .upgrade
                if BrewService.isSelfUpgradeTarget(action: brewAction, kind: .cask, target: op.target) {
                    throw .commandFailed(
                        command: BrewService.selfUpgradeTerminalCommand,
                        exitCode: 2,
                        stderrSummary: "In-place CmdRack cask self-upgrade is blocked; use the terminal command."
                    )
                }
            }
            if op.engine == .vfox, op.action == .uninstall,
                let version = op.version?.trimmingCharacters(in: .whitespacesAndNewlines),
                version.isEmpty || version.lowercased() == "latest"
            {
                throw .commandFailed(
                    command: "vfox uninstall", exitCode: 2, stderrSummary: "vfox uninstall requires a concrete version."
                )
            }
        }
    }

    /// Executes validated operations sequentially, stopping on the first failure and emitting
    /// `RackEvent` invalidation hints for completed engines.
    public func execute(
        _ plan: ActionPlan,
        brewExecutor: OperationExecutor,
        vfoxExecutor: OperationExecutor,
        eventBus: RackEventBus? = nil,
        referenceDate: Date? = nil
    ) async throws(RackError) -> ActionPlanWorkflowResult {
        try validate(plan, at: referenceDate)
        var results: [ActionPlanStepResult] = []
        var completed = 0
        var aborted = false
        var touchedBrew = false
        var touchedVfox = false

        for (idx, op) in plan.operations.enumerated() {
            do {
                let summary: String =
                    switch op.engine {
                    case .brew:
                        try await brewExecutor(op)
                    case .vfox:
                        try await vfoxExecutor(op)
                    }
                if op.engine == .brew { touchedBrew = true }
                if op.engine == .vfox { touchedVfox = true }
                completed += 1
                results.append(ActionPlanStepResult(index: idx, operation: op, succeeded: true, summary: summary))
            } catch {
                results.append(
                    ActionPlanStepResult(
                        index: idx, operation: op, succeeded: false,
                        summary: error.errorDescription ?? "Operation failed.", error: error
                    )
                )
                aborted = true
                break
            }
        }

        if let eventBus {
            let now = nowProvider()
            if touchedBrew { await eventBus.publish(.brewInventoryChanged(paths: [], timestamp: now)) }
            if touchedVfox { await eventBus.publish(.vfoxInventoryChanged(plugin: nil, paths: [], timestamp: now)) }
        }
        return ActionPlanWorkflowResult(
            planID: plan.planID, steps: results, completedCount: completed, aborted: aborted)
    }

    /// Convenience wrapper delegating directly to `BrewService` and `VfoxService`.
    public func execute(
        _ plan: ActionPlan,
        brewService: BrewService,
        vfoxService: VfoxService,
        eventBus: RackEventBus? = nil
    ) async throws(RackError) -> ActionPlanWorkflowResult {
        try await execute(
            plan,
            brewExecutor: { op async throws(RackError) -> String in
                let kind = op.packageKind ?? .formula
                let action: BrewMutationAction =
                    switch op.action {
                    case .install: .install
                    case .upgrade: .upgrade
                    case .uninstall: .uninstall
                    case .switchSDK:
                        throw .commandFailed(
                            command: "brew", exitCode: 2, stderrSummary: "Homebrew does not support switch_sdk."
                        )
                    }
                let mutationPlan = try await brewService.plan(action: action, kind: kind, target: op.target)
                let outcome = try await brewService.execute(plan: mutationPlan, interactiveRunner: nil)
                return "brew \(action.rawValue) \(op.target) (exit \(outcome.exitCode))"
            },
            vfoxExecutor: { op async throws(RackError) -> String in
                switch op.action {
                case .install:
                    guard let version = op.version else {
                        throw .commandFailed(
                            command: "vfox install", exitCode: 2, stderrSummary: "vfox install requires a version."
                        )
                    }
                    _ = try await vfoxService.installVersion(plugin: op.target, version: version)
                    return "vfox install \(op.target)@\(version)"
                case .switchSDK:
                    guard let version = op.version else {
                        throw .commandFailed(
                            command: "vfox use", exitCode: 2, stderrSummary: "vfox switch_sdk requires a version."
                        )
                    }
                    if let projectPath = op.projectPath {
                        try await vfoxService.useProjectVersion(
                            plugin: op.target, version: version,
                            projectDirectory: URL(fileURLWithPath: projectPath, isDirectory: true)
                        )
                    } else {
                        try await vfoxService.useGlobalVersion(plugin: op.target, version: version)
                    }
                    return "vfox use \(op.target)@\(version)"
                case .uninstall:
                    guard let version = op.version else {
                        throw .commandFailed(
                            command: "vfox uninstall", exitCode: 2, stderrSummary: "vfox uninstall requires a version."
                        )
                    }
                    try await vfoxService.uninstallVersion(plugin: op.target, version: version)
                    return "vfox uninstall \(op.target)@\(version)"
                case .upgrade:
                    try await vfoxService.updatePlugin(op.target)
                    return "vfox update \(op.target)"
                }
            },
            eventBus: eventBus
        )
    }
}
