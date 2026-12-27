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

    private var inFlightReads: [String: SingleFlightBox] = [:]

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
        try enforceSelfUpgradeGuardIfNeeded(descriptor)
        if descriptor.lane == .laneARead || descriptor.intentKind != .mutation {
            return try await executeReadFastLane(descriptor, extraEnvironment: extraEnvironment)
        }
        let title = taskTitle ?? "\(descriptor.engine.rawValue) \(descriptor.arguments.first ?? "command")"
        if descriptor.lane == .laneBPTY {
            return try await executeLaneBPTY(
                descriptor, title: title, configuredSDKPath: configuredSDKPath,
                extraEnvironment: extraEnvironment, onPTYEvent: onPTYEvent
            )
        }
        return try await executeLaneAWrite(
            descriptor, title: title, configuredSDKPath: configuredSDKPath, extraEnvironment: extraEnvironment
        )
    }

    /// Probes every declared `ExternalLockTarget` non-blockingly without creating or mutating lock files.
    public func probeExternalLocks(
        for descriptor: TypedCommandDescriptor,
        configuredSDKPath: String? = nil
    ) throws(RackError) {
        try Self.probeExternalLocks(for: descriptor, paths: paths, configuredSDKPath: configuredSDKPath)
    }

    private static func probeExternalLocks(
        for descriptor: TypedCommandDescriptor,
        paths: AppPaths,
        configuredSDKPath: String?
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
        extraEnvironment: [String: String] = [:],
        proxyConfig: ProxyConfig? = nil
    ) -> String {
        let joinedArgs = descriptor.arguments.joined(separator: "\u{1F}")
        let envPart = extraEnvironment.keys.sorted().map { "\($0)=\(extraEnvironment[$0] ?? "")" }
            .joined(separator: "\u{1E}")
        let exitCodesPart = descriptor.acceptedExitCodes.sorted().map(String.init).joined(separator: ",")
        let flagsPart = String(descriptor.mandatoryEnvFlags.rawValue)
        let timeoutPart = "\(descriptor.timeout.components.seconds).\(descriptor.timeout.components.attoseconds)"
        let proxyPart: String
        if let proxyConfig {
            let key = EphemeralHTTPFetcher.NormalizedProxyKey(proxyConfig)
            proxyPart =
                "\(key.mode?.rawValue ?? "nil")|\(key.httpProxy ?? "")|\(key.httpsProxy ?? "")|\(key.allProxy ?? "")|\(key.noProxy ?? "")"
        } else {
            proxyPart = "nil"
        }
        return
            "\(descriptor.engine.rawValue)|\(descriptor.intentKind.rawValue)|\(descriptor.executable)|\(joinedArgs)|\(descriptor.workingDirectory ?? "")|\(exitCodesPart)|\(flagsPart)|\(timeoutPart)|\(proxyPart)|\(envPart)"
    }

    // MARK: - Lane Implementations

    private func executeReadFastLane(
        _ descriptor: TypedCommandDescriptor,
        extraEnvironment: [String: String]
    ) async throws(RackError) -> RoutedCommandResult {
        if Task.isCancelled {
            throw .commandFailed(
                command: descriptor.executable, exitCode: -1, stderrSummary: "Read command was cancelled."
            )
        }
        let sanitizedBase = Self.sanitizedBaseEnvironment()
        let auditPaths = Self.mergedAuditPaths(
            paths: paths, baseEnvironment: sanitizedBase, extraEnvironment: extraEnvironment
        )
        let warnings = try CommandEnvironmentBuilder.enforceBrewEnvAuditIfNeeded(
            paths: auditPaths, processRole: processRole, engine: descriptor.engine
        )
        let proxy = proxyConfigProvider?()
        let fingerprint = Self.descriptorFingerprint(
            for: descriptor, extraEnvironment: extraEnvironment, proxyConfig: proxy
        )
        let waiterID = UUID()
        let cancelledError = RackError.commandFailed(
            command: descriptor.executable, exitCode: -1, stderrSummary: "Read command was cancelled."
        )
        let box: SingleFlightBox
        let deduplicated: Bool
        if let existing = inFlightReads[fingerprint], existing.addWaiter(waiterID) {
            box = existing
            deduplicated = true
        } else {
            let runner = pipeRunner
            let pathsCopy = paths
            let role = processRole
            let createdBox = SingleFlightBox(initialWaiter: waiterID)
            let createdTask = Task<CommandOutput, any Error> {
                let outcome: Result<CommandOutput, any Error>
                do {
                    let output = try await CommandEnvironmentBuilder.withPreparedEnvironment(
                        for: descriptor, paths: pathsCopy, processRole: role, proxyConfig: proxy,
                        extraEnvironment: extraEnvironment, baseEnvironment: sanitizedBase
                    ) { prepared async throws(RackError) -> CommandOutput in
                        let spec = descriptor.toCommandSpec(
                            environmentAdditions: prepared.environment, environmentRemovals: prepared.removals
                        )
                        return try await runner.run(spec)
                    }
                    outcome = .success(output)
                } catch {
                    outcome = .failure(error)
                }
                self.finishInFlightRead(fingerprint: fingerprint, entryID: createdBox.id)
                createdBox.complete(with: outcome)
                return try outcome.get()
            }
            createdBox.setTask(createdTask)
            inFlightReads[fingerprint] = createdBox
            box = createdBox
            deduplicated = false
        }

        let result = await box.awaitResult(waiterID: waiterID, cancelledError: cancelledError) { [weak self] in
            Task { await self?.cancelInFlightRead(fingerprint: fingerprint, entryID: box.id) }
        }
        switch result {
        case let .success(output):
            return RoutedCommandResult(
                lane: .laneARead, pipeOutput: output, brewEnvWarnings: warnings, deduplicatedSingleFlight: deduplicated
            )
        case let .failure(error):
            if let rackError = error as? RackError { throw rackError }
            throw .commandFailed(
                command: descriptor.executable, exitCode: -1, stderrSummary: error.localizedDescription
            )
        }
    }

    private func cancelInFlightRead(fingerprint: String, entryID: UUID) {
        guard let box = inFlightReads[fingerprint], box.id == entryID else { return }
        inFlightReads.removeValue(forKey: fingerprint)
        box.cancelIfClosed()
    }

    private func finishInFlightRead(fingerprint: String, entryID: UUID) {
        guard inFlightReads[fingerprint]?.id == entryID else { return }
        inFlightReads.removeValue(forKey: fingerprint)
    }

    private func executeLaneAWrite(
        _ descriptor: TypedCommandDescriptor,
        title: String,
        configuredSDKPath: String?,
        extraEnvironment: [String: String]
    ) async throws(RackError) -> RoutedCommandResult {
        let runner = pipeRunner
        let pathsCopy = paths
        let role = processRole
        let proxyProvider = proxyConfigProvider
        let sanitizedBase = Self.sanitizedBaseEnvironment()
        let outcome = try await coordinator.enqueueWrite(
            engine: descriptor.engine, title: title, target: descriptor.arguments.last,
            requiresElevation: descriptor.requiresElevationHint
        ) { _ async throws(RackError) -> (CommandOutput, [BrewEnvOverrideFinding]) in
            try Self.probeExternalLocks(for: descriptor, paths: pathsCopy, configuredSDKPath: configuredSDKPath)
            let proxyConfig = proxyProvider?()
            return try await CommandEnvironmentBuilder.withPreparedEnvironment(
                for: descriptor, paths: pathsCopy, processRole: role, proxyConfig: proxyConfig,
                extraEnvironment: extraEnvironment, baseEnvironment: sanitizedBase
            ) { prepared async throws(RackError) -> (CommandOutput, [BrewEnvOverrideFinding]) in
                let spec = descriptor.toCommandSpec(
                    environmentAdditions: prepared.environment, environmentRemovals: prepared.removals
                )
                let output = try await runner.run(spec)
                return (output, prepared.brewEnvWarnings)
            }
        }
        await emitReconcileHints(for: descriptor.reconcileTargets)
        return RoutedCommandResult(lane: .laneAWrite, pipeOutput: outcome.0, brewEnvWarnings: outcome.1)
    }

    private func executeLaneBPTY(
        _ descriptor: TypedCommandDescriptor,
        title: String,
        configuredSDKPath: String?,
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
        let proxyProvider = proxyConfigProvider
        let sanitizedBase = Self.sanitizedBaseEnvironment()
        let outcome = try await coordinator.enqueueWrite(
            engine: descriptor.engine, title: title, target: descriptor.arguments.last,
            requiresElevation: descriptor.requiresElevationHint
        ) { _ async throws(RackError) -> (InteractiveCommandResult, [BrewEnvOverrideFinding]) in
            try Self.probeExternalLocks(for: descriptor, paths: pathsCopy, configuredSDKPath: configuredSDKPath)
            let proxyConfig = proxyProvider?()
            return try await coordinatorCopy.runOnPTYSlot(engine: descriptor.engine, taskTitle: title) {
                _ async throws(RackError) -> (InteractiveCommandResult, [BrewEnvOverrideFinding]) in
                try await CommandEnvironmentBuilder.withPreparedEnvironment(
                    for: descriptor, paths: pathsCopy, processRole: role, proxyConfig: proxyConfig,
                    extraEnvironment: extraEnvironment, baseEnvironment: sanitizedBase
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
        await emitReconcileHints(for: descriptor.reconcileTargets)
        return RoutedCommandResult(lane: .laneBPTY, interactiveResult: outcome.0, brewEnvWarnings: outcome.1)
    }

    private func enforceSelfUpgradeGuardIfNeeded(_ descriptor: TypedCommandDescriptor) throws(RackError) {
        guard descriptor.engine == .brew, descriptor.intentKind == .mutation else { return }
        let args = descriptor.arguments
        guard let subIndex = args.firstIndex(where: { !$0.hasPrefix("-") }) else { return }
        let subcommand = args[subIndex].lowercased()
        guard subcommand == "upgrade" || subcommand == "reinstall" || subcommand == "install" else { return }

        var hasCaskFlag = false
        var hasFormulaFlag = false
        var hasAdoptFlag = false
        var afterDoubleDash = false
        var targets: [String] = []
        for token in args[(subIndex + 1)...] {
            if !afterDoubleDash {
                if token == "--" {
                    afterDoubleDash = true
                    continue
                }
                if token == "--cask" || token == "--casks" {
                    hasCaskFlag = true
                    continue
                }
                if token == "--formula" || token == "--formulae" {
                    hasFormulaFlag = true
                    continue
                }
                if token == "--adopt" {
                    hasAdoptFlag = true
                    continue
                }
                if token.hasPrefix("-") { continue }
            }
            targets.append(token)
        }
        if hasFormulaFlag && !hasCaskFlag { return }
        let targetsCmdRack = targets.contains { BrewSelfUpgradePolicy.isCmdRackCaskIdentifier($0) }
        if subcommand == "upgrade", targets.isEmpty || targetsCmdRack {
            throw BrewSelfUpgradePolicy.makeBlockedError(
                actionName: "upgrade", target: BrewSelfUpgradePolicy.caskToken)
        }
        if subcommand == "reinstall", targetsCmdRack {
            throw BrewSelfUpgradePolicy.makeBlockedError(
                actionName: "reinstall", target: BrewSelfUpgradePolicy.caskToken)
        }
        if subcommand == "install", targetsCmdRack {
            let entry = paths.homebrewCaskroomURL
                .appendingPathComponent(BrewSelfUpgradePolicy.caskToken, isDirectory: true)
            if hasAdoptFlag || UnsafeDarwinBridge.inspectPath(entry.path).exists {
                throw BrewSelfUpgradePolicy.makeBlockedError(
                    actionName: "install", target: BrewSelfUpgradePolicy.caskToken)
            }
        }
    }

    private static func sanitizedBaseEnvironment(
        _ raw: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var sanitized: [String: String] = [:]
        for (key, value) in raw {
            if key.hasPrefix("__VFOX_")
                || key.hasPrefix("DYLD_")
                || key.hasPrefix("LD_")
                || EnvironmentParsing.managedProxyEnvironmentKeys.contains(key)
                || key == "SUDO_ASKPASS"
            {
                continue
            }
            sanitized[key] = value
        }
        return sanitized
    }

    private static func mergedAuditPaths(
        paths: AppPaths,
        baseEnvironment: [String: String],
        extraEnvironment: [String: String]
    ) -> AppPaths {
        var env = baseEnvironment
        for (key, value) in paths.environment { env[key] = value }
        for (key, value) in extraEnvironment { env[key] = value }
        return AppPaths(
            homeDirectoryURL: paths.homeDirectoryURL,
            homebrewPrefixURL: paths.homebrewPrefixURL,
            defaultApplicationsDirectoryURL: paths.defaultApplicationsDirectoryURL,
            systemEtcBrewEnvURL: paths.systemEtcBrewEnvURL,
            environment: env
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
}
