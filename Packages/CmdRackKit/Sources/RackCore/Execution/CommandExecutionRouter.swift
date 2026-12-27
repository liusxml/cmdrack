public import Foundation

public struct RoutedCommandResult: Sendable, Equatable {
    public let lane: ExecutionLane
    public let pipeOutput: CommandOutput?
    public let interactiveResult: InteractiveCommandResult?
    public let brewEnvWarnings: [BrewEnvOverrideFinding]
    public let deduplicatedSingleFlight: Bool

    public init(
        lane: ExecutionLane,
        pipeOutput: CommandOutput? = nil,
        interactiveResult: InteractiveCommandResult? = nil,
        brewEnvWarnings: [BrewEnvOverrideFinding] = [],
        deduplicatedSingleFlight: Bool = false
    ) {
        self.lane = lane
        self.pipeOutput = pipeOutput
        self.interactiveResult = interactiveResult
        self.brewEnvWarnings = brewEnvWarnings
        self.deduplicatedSingleFlight = deduplicatedSingleFlight
    }
}

/// Routes `TypedCommandDescriptor` across three lanes:
/// - `.laneARead` (read-only / `--dry-run`): bypasses write queue & PTY slot with Single-Flight dedup.
/// - `.laneAWrite`: acquires only the per-engine write queue lock (never grabs Tab 0 PTY slot).
/// - `.laneBPTY`: acquires both the per-engine write lock and the Tab 0 PTY slot.
/// Runs external advisory lock probes (`AdvisoryFileLock.probeExternalLock`) and `brew.env` audit
/// preflights before mutations, and emits coalesced reconcile hints onto `RackEventBus` on exit.
public actor CommandExecutionRouter {
    public let paths: AppPaths
    private let pipeRunner: any CommandRunning
    private let interactiveRunner: (any InteractiveCommandRunning)?
    private let coordinator: EngineCoordinator
    private let eventBus: RackEventBus
    private let processRole: ProcessRole
    private let proxyConfigProvider: (@Sendable () -> ProxyConfig?)?
    private let nowProvider: @Sendable () -> Date

    private var inFlightReads: [String: Task<CommandOutput, any Error>] = [:]

    public init(
        paths: AppPaths,
        pipeRunner: any CommandRunning,
        interactiveRunner: (any InteractiveCommandRunning)? = nil,
        coordinator: EngineCoordinator,
        eventBus: RackEventBus? = nil,
        processRole: ProcessRole = .gui,
        proxyConfigProvider: (@Sendable () -> ProxyConfig?)? = nil,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.pipeRunner = pipeRunner
        self.interactiveRunner = interactiveRunner
        self.coordinator = coordinator
        self.eventBus = eventBus ?? coordinator.eventBus
        self.processRole = processRole
        self.proxyConfigProvider = proxyConfigProvider
        self.nowProvider = nowProvider
    }

    public func execute(
        _ descriptor: TypedCommandDescriptor,
        taskTitle: String? = nil,
        configuredSDKPath: String? = nil,
        extraEnvironment: [String: String] = [:],
        onPTYEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> RoutedCommandResult {
        if descriptor.lane == .laneARead || descriptor.intentKind != .mutation {
            return try await executeReadFastLane(descriptor, extraEnvironment: extraEnvironment)
        }
        try probeExternalLocks(for: descriptor, configuredSDKPath: configuredSDKPath)
        let title = taskTitle ?? Self.defaultTaskTitle(for: descriptor)
        let proxyConfig = proxyConfigProvider?()

        switch descriptor.lane {
        case .laneARead:
            return try await executeReadFastLane(descriptor, extraEnvironment: extraEnvironment)
        case .laneAWrite:
            return try await executeLaneAWrite(
                descriptor, title: title, proxyConfig: proxyConfig, extraEnvironment: extraEnvironment
            )
        case .laneBPTY:
            return try await executeLaneBPTY(
                descriptor, title: title, proxyConfig: proxyConfig,
                extraEnvironment: extraEnvironment, onPTYEvent: onPTYEvent
            )
        }
    }

    /// Probes every declared `ExternalLockTarget` non-blockingly without creating or mutating lock files.
    public func probeExternalLocks(
        for descriptor: TypedCommandDescriptor,
        configuredSDKPath: String? = nil
    ) throws(RackError) {
        for target in descriptor.externalLocks {
            let lockURL = target.lockFileURL(paths: paths, configuredSDKPath: configuredSDKPath)
            if AdvisoryFileLock.probeExternalLock(at: lockURL) {
                throw .engineBusy(
                    engine: descriptor.engine.rawValue,
                    activeTask: "External lock held: \(lockURL.lastPathComponent)"
                )
            }
        }
    }

    public static func descriptorFingerprint(
        for descriptor: TypedCommandDescriptor,
        extraEnvironment: [String: String] = [:]
    ) -> String {
        let joinedArgs = descriptor.arguments.joined(separator: "\u{1F}")
        let envPart = extraEnvironment.keys.sorted().map { "\($0)=\(extraEnvironment[$0] ?? "")" }
            .joined(separator: "\u{1E}")
        return
            "\(descriptor.engine.rawValue)|\(descriptor.intentKind.rawValue)|\(descriptor.executable)|\(joinedArgs)|\(descriptor.workingDirectory ?? "")|\(envPart)"
    }

    // MARK: - Lane Implementations

    private func executeReadFastLane(
        _ descriptor: TypedCommandDescriptor,
        extraEnvironment: [String: String]
    ) async throws(RackError) -> RoutedCommandResult {
        let warnings = try CommandEnvironmentBuilder.enforceBrewEnvAuditIfNeeded(
            paths: paths, processRole: processRole, engine: descriptor.engine
        )
        let fingerprint = Self.descriptorFingerprint(for: descriptor, extraEnvironment: extraEnvironment)
        if let existing = inFlightReads[fingerprint] {
            do {
                let output = try await existing.value
                return RoutedCommandResult(
                    lane: .laneARead, pipeOutput: output, brewEnvWarnings: warnings, deduplicatedSingleFlight: true
                )
            } catch let rackError as RackError {
                throw rackError
            } catch {
                throw .commandFailed(
                    command: descriptor.executable, exitCode: -1, stderrSummary: error.localizedDescription
                )
            }
        }

        let runner = pipeRunner
        let pathsCopy = paths
        let role = processRole
        let proxy = proxyConfigProvider?()
        let task = Task<CommandOutput, any Error> {
            try await CommandEnvironmentBuilder.withPreparedEnvironment(
                for: descriptor, paths: pathsCopy, processRole: role, proxyConfig: proxy,
                extraEnvironment: extraEnvironment
            ) { prepared async throws(RackError) -> CommandOutput in
                let spec = descriptor.toCommandSpec(
                    environmentAdditions: prepared.environment, environmentRemovals: prepared.removals
                )
                return try await runner.run(spec)
            }
        }
        inFlightReads[fingerprint] = task
        do {
            let output = try await task.value
            inFlightReads.removeValue(forKey: fingerprint)
            return RoutedCommandResult(
                lane: .laneARead, pipeOutput: output, brewEnvWarnings: warnings, deduplicatedSingleFlight: false
            )
        } catch let rackError as RackError {
            inFlightReads.removeValue(forKey: fingerprint)
            throw rackError
        } catch {
            inFlightReads.removeValue(forKey: fingerprint)
            throw .commandFailed(
                command: descriptor.executable, exitCode: -1, stderrSummary: error.localizedDescription
            )
        }
    }

    private func executeLaneAWrite(
        _ descriptor: TypedCommandDescriptor,
        title: String,
        proxyConfig: ProxyConfig?,
        extraEnvironment: [String: String]
    ) async throws(RackError) -> RoutedCommandResult {
        let runner = pipeRunner
        let pathsCopy = paths
        let role = processRole
        let outcome = try await coordinator.enqueueWrite(
            engine: descriptor.engine, title: title, target: descriptor.arguments.last,
            requiresElevation: descriptor.requiresElevationHint
        ) { _ async throws(RackError) -> (CommandOutput, [BrewEnvOverrideFinding]) in
            try await CommandEnvironmentBuilder.withPreparedEnvironment(
                for: descriptor, paths: pathsCopy, processRole: role, proxyConfig: proxyConfig,
                extraEnvironment: extraEnvironment
            ) { prepared async throws(RackError) -> (CommandOutput, [BrewEnvOverrideFinding]) in
                let spec = descriptor.toCommandSpec(
                    environmentAdditions: prepared.environment, environmentRemovals: prepared.removals
                )
                let output = try await runner.run(spec)
                return (output, prepared.brewEnvWarnings)
            }
        }
        await emitReconcileHints(for: descriptor.reconcileTargets)
        return RoutedCommandResult(
            lane: .laneAWrite, pipeOutput: outcome.0, brewEnvWarnings: outcome.1
        )
    }

    private func executeLaneBPTY(
        _ descriptor: TypedCommandDescriptor,
        title: String,
        proxyConfig: ProxyConfig?,
        extraEnvironment: [String: String],
        onPTYEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
    ) async throws(RackError) -> RoutedCommandResult {
        guard let interactiveRunner else {
            throw .commandFailed(
                command: title, exitCode: -1, stderrSummary: "No interactive PTY runner is configured for Lane B."
            )
        }
        let pathsCopy = paths
        let role = processRole
        let coordinatorCopy = coordinator
        let outcome = try await coordinator.enqueueWrite(
            engine: descriptor.engine, title: title, target: descriptor.arguments.last,
            requiresElevation: descriptor.requiresElevationHint
        ) { _ async throws(RackError) -> (InteractiveCommandResult, [BrewEnvOverrideFinding]) in
            try await coordinatorCopy.runOnPTYSlot(engine: descriptor.engine, taskTitle: title) {
                _ async throws(RackError) -> (InteractiveCommandResult, [BrewEnvOverrideFinding]) in
                try await CommandEnvironmentBuilder.withPreparedEnvironment(
                    for: descriptor, paths: pathsCopy, processRole: role, proxyConfig: proxyConfig,
                    extraEnvironment: extraEnvironment
                ) { prepared async throws(RackError) -> (InteractiveCommandResult, [BrewEnvOverrideFinding]) in
                    let spec = InteractiveCommandSpec(
                        engine: descriptor.engine, taskTitle: title, executablePath: descriptor.executable,
                        arguments: descriptor.arguments, environmentAdditions: prepared.environment,
                        environmentRemovals: prepared.removals, workingDirectory: descriptor.workingDirectory,
                        requiresElevationHint: descriptor.requiresElevationHint
                    )
                    let result = try await interactiveRunner.run(spec, onEvent: onPTYEvent)
                    return (result, prepared.brewEnvWarnings)
                }
            }
        }
        if outcome.0.exitCode == 0 {
            await emitReconcileHints(for: descriptor.reconcileTargets)
        }
        return RoutedCommandResult(
            lane: .laneBPTY, interactiveResult: outcome.0, brewEnvWarnings: outcome.1
        )
    }

    private func emitReconcileHints(for targets: [ReconcileTarget]) async {
        guard !targets.isEmpty else { return }
        let now = nowProvider()
        let set = Set(targets)
        if set.contains(.brewInstalledDAG) || set.contains(.brewServices) || set.contains(.quickLaunchAliases) {
            await eventBus.publish(.brewInventoryChanged(paths: [], timestamp: now))
        }
        if set.contains(.vfoxInventory) {
            await eventBus.publish(.vfoxInventoryChanged(plugin: nil, paths: [], timestamp: now))
        }
        if set.contains(.brewTapsAndTrust) || set.contains(.environmentSnapshot) {
            await eventBus.publish(.configChanged(paths: [], timestamp: now))
        }
    }

    private static func defaultTaskTitle(for descriptor: TypedCommandDescriptor) -> String {
        let sub = descriptor.arguments.first ?? "command"
        return "\(descriptor.engine.rawValue) \(sub)"
    }
}
