import Darwin
import Foundation
import Synchronization
import System
import Testing

@testable import RackCore

private final class RouterStubCommandRunner: CommandRunning, Sendable {
    private let state:
        Mutex<
            (
                handler: @Sendable (CommandSpec) async throws(RackError) -> CommandOutput,
                specs: [CommandSpec]
            )
        >

    init(handler: @escaping @Sendable (CommandSpec) async throws(RackError) -> CommandOutput) {
        self.state = Mutex((handler, []))
    }

    var specs: [CommandSpec] { state.withLock { $0.specs } }

    func run(_ spec: CommandSpec) async throws(RackError) -> CommandOutput {
        let handler = state.withLock { box in
            box.specs.append(spec)
            return box.handler
        }
        return try await handler(spec)
    }
}

private final class RouterStubInteractiveRunner: InteractiveCommandRunning, Sendable {
    private let state:
        Mutex<
            (
                handler: @Sendable (InteractiveCommandSpec) async throws(RackError) -> InteractiveCommandResult,
                specs: [InteractiveCommandSpec]
            )
        >

    init(
        handler: @escaping @Sendable (InteractiveCommandSpec) async throws(RackError) -> InteractiveCommandResult
    ) {
        self.state = Mutex((handler, []))
    }

    var specs: [InteractiveCommandSpec] { state.withLock { $0.specs } }

    func run(
        _ spec: InteractiveCommandSpec,
        onEvent: (@Sendable (InteractiveCommandEvent) async -> Void)?
    ) async throws(RackError) -> InteractiveCommandResult {
        let handler = state.withLock { box in
            box.specs.append(spec)
            return box.handler
        }
        await onEvent?(.started(pid: nil))
        let result = try await handler(spec)
        await onEvent?(.exited(exitCode: result.exitCode, durationMS: result.durationMS))
        return result
    }

    func cancelActiveProcess() async {}
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor OrderedLog {
    private(set) var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}

private func makeRouterTestPaths() throws -> (URL, AppPaths) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-router-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths.isolated(root: root)
    try FileManager.default.createDirectory(at: paths.homebrewLocksDirURL, withIntermediateDirectories: true)
    return (root, paths)
}

@Suite("ExecutionRouting & EngineCoordinator Tests")
struct ExecutionRoutingAndCoordinatorTests {
    @Test("Brew PTY, vfox Lane A write, and read/dry-run fast lane run concurrently (TSan)")
    func concurrentBrewPTYVfoxWriteAndReadBypass() async throws {
        let (root, paths) = try makeRouterTestPaths()
        defer { try? FileManager.default.removeItem(at: root) }

        let bus = RackEventBus()
        let coordinator = EngineCoordinator(eventBus: bus)
        let brewPTYEntered = AsyncGate()
        let releaseBrewPTY = AsyncGate()
        let vfoxCompletedBeforeRelease = Mutex(false)
        let readCompletedBeforeRelease = Mutex(false)

        let ptyRunner = RouterStubInteractiveRunner { _ async throws(RackError) -> InteractiveCommandResult in
            await brewPTYEntered.open()
            await releaseBrewPTY.wait()
            return InteractiveCommandResult(exitCode: 0, wasCancelled: false, durationMS: 12)
        }
        let pipeRunner = RouterStubCommandRunner { spec async throws(RackError) -> CommandOutput in
            if spec.executablePath == paths.vfoxExecutableURL.path {
                vfoxCompletedBeforeRelease.withLock { $0 = true }
            } else {
                readCompletedBeforeRelease.withLock { $0 = true }
            }
            return CommandOutput(exitCode: 0, stdout: Data("ok".utf8), stderr: Data(), durationMS: 2)
        }
        let router = CommandExecutionRouter(
            paths: paths, pipeRunner: pipeRunner, interactiveRunner: ptyRunner,
            coordinator: coordinator, eventBus: bus
        )

        let eventStream = await bus.subscribeRackEvents()
        let brewPTYTask = Task {
            try await router.execute(.brewInstall(paths: paths, targets: ["ripgrep"], isCask: false))
        }
        await brewPTYEntered.wait()

        // Both a Lane A vfox write AND a brew dry-run read must complete BEFORE Brew PTY releases!
        let vfoxWrite = try await router.execute(.vfoxUse(paths: paths, scopeFlag: "-g", target: "java@21"))
        let brewDryRun = try await router.execute(
            .brewInstall(paths: paths, targets: ["jq"], isCask: false, dryRun: true)
        )
        #expect(vfoxWrite.lane == .laneAWrite)
        #expect(brewDryRun.lane == .laneARead)
        #expect(vfoxCompletedBeforeRelease.withLock { $0 })
        #expect(readCompletedBeforeRelease.withLock { $0 })
        #expect(await coordinator.isPTYSlotBusy)

        await releaseBrewPTY.open()
        let brewResult = try await brewPTYTask.value
        #expect(brewResult.lane == .laneBPTY)
        #expect(brewResult.interactiveResult?.exitCode == 0)
        #expect(await !coordinator.isPTYSlotBusy)

        // Both brew & vfox write exits published RackEvent reconcile hints.
        var sawBrew = false
        var sawVfox = false
        for await event in eventStream {
            if case .brewInventoryChanged = event { sawBrew = true }
            if case .vfoxInventoryChanged = event { sawVfox = true }
            if sawBrew && sawVfox { break }
        }
        #expect(sawBrew)
        #expect(sawVfox)
        await bus.finishAll()
    }

    @Test("Single-Flight deduplicates concurrent identical laneARead descriptors and clears on error")
    func singleFlightReadDeduplicationAndRetry() async throws {
        let (root, paths) = try makeRouterTestPaths()
        defer { try? FileManager.default.removeItem(at: root) }

        let entered = AsyncGate()
        let release = AsyncGate()
        let callCount = Mutex(0)
        let pipeRunner = RouterStubCommandRunner { _ async throws(RackError) -> CommandOutput in
            let attempt = callCount.withLock { box -> Int in
                box += 1
                return box
            }
            if attempt == 1 {
                await entered.open()
                await release.wait()
                return CommandOutput(exitCode: 0, stdout: Data("shared".utf8), stderr: Data(), durationMS: 5)
            }
            if attempt == 2 {
                throw .commandFailed(command: "vfox read", exitCode: 1, stderrSummary: "boom")
            }
            return CommandOutput(exitCode: 0, stdout: Data("retried".utf8), stderr: Data(), durationMS: 1)
        }
        let coordinator = EngineCoordinator()
        let router = CommandExecutionRouter(paths: paths, pipeRunner: pipeRunner, coordinator: coordinator)
        let descriptor = TypedCommandDescriptor.vfoxRead(paths: paths, arguments: ["current", "--json"])

        let first = Task { try await router.execute(descriptor) }
        await entered.wait()
        let second = Task { try await router.execute(descriptor) }
        try await Task.sleep(for: .milliseconds(25))
        await release.open()

        let r1 = try await first.value
        let r2 = try await second.value
        #expect(callCount.withLock { $0 } == 1)
        #expect([r1.deduplicatedSingleFlight, r2.deduplicatedSingleFlight].filter { $0 }.count == 1)
        #expect(r1.pipeOutput?.stdoutString == "shared")
        #expect(r2.pipeOutput?.stdoutString == "shared")

        await #expect(throws: RackError.self) {
            try await router.execute(descriptor)
        }
        let retried = try await router.execute(descriptor)
        #expect(retried.pipeOutput?.stdoutString == "retried")
        #expect(!retried.deduplicatedSingleFlight)

        // Distinct extraEnvironment values must produce distinct Single-Flight fingerprints.
        let fpA = CommandExecutionRouter.descriptorFingerprint(for: descriptor, extraEnvironment: ["K": "1"])
        let fpB = CommandExecutionRouter.descriptorFingerprint(for: descriptor, extraEnvironment: ["K": "2"])
        #expect(fpA != fpB)
    }

    @Test("Bounded 16-slot FIFO write queue preserves order, rejects 17th waiter, and handles cancellation")
    func boundedFIFOQueueOverflowAndCancellation() async throws {
        let coordinator = EngineCoordinator()
        let log = OrderedLog()
        let headEntered = AsyncGate()
        let releaseHead = AsyncGate()

        let head = Task {
            try await coordinator.enqueueWrite(engine: .brew, title: "head") { _ async throws(RackError) -> String in
                await log.append("head")
                await headEntered.open()
                await releaseHead.wait()
                return "head"
            }
        }
        await headEntered.wait()

        // Fill all 16 pending slots.
        var queuedTasks: [Task<String, any Error>] = []
        for idx in 1...EngineCoordinator.maxQueuedWrites {
            queuedTasks.append(
                Task {
                    try await coordinator.enqueueWrite(engine: .brew, title: "q-\(idx)") {
                        _ async throws(RackError) -> String in
                        await log.append("q-\(idx)")
                        return "q-\(idx)"
                    }
                }
            )
            // Poll briefly so FIFO insertion order is deterministic.
            while await coordinator.queuedWriteCount(for: .brew) < idx {
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        // 17th pending write must fail immediately with engineBusy.
        do {
            _ = try await coordinator.enqueueWrite(engine: .brew, title: "overflow") {
                _ async throws(RackError) -> String in "overflow"
            }
            Issue.record("Expected engineBusy when 16-slot FIFO queue is full.")
        } catch let error {
            guard case .engineBusy = error else {
                Issue.record("Expected engineBusy, got \(error).")
                return
            }
        }

        // Cancel slot 5; queue count drops to 15 and no slot leaks.
        queuedTasks[4].cancel()
        while await coordinator.queuedWriteCount(for: .brew) != EngineCoordinator.maxQueuedWrites - 1 {
            try await Task.sleep(for: .milliseconds(2))
        }
        await #expect(throws: RackError.self) {
            try await queuedTasks[4].value
        }

        await releaseHead.open()
        _ = try await head.value
        for (idx, task) in queuedTasks.enumerated() where idx != 4 {
            _ = try await task.value
        }

        var expected = ["head"]
        for idx in 1...EngineCoordinator.maxQueuedWrites where idx != 5 {
            expected.append("q-\(idx)")
        }
        #expect(await log.entries == expected)
        #expect(await coordinator.queuedWriteCount(for: .brew) == 0)
        #expect(await !coordinator.hasAnyActiveTask)
    }

    @Test("CommandSaga aborts remaining steps and runs LIFO rollbacks on failure")
    func commandSagaAbortAndLIFORollback() async throws {
        let log = OrderedLog()
        try await CommandSaga.run(steps: [
            SagaStep(name: "ok-1", execute: { await log.append("e1") }, rollback: { await log.append("r1") }),
            SagaStep(name: "ok-2", execute: { await log.append("e2") }, rollback: { await log.append("r2") }),
        ])
        #expect(await log.entries == ["e1", "e2"])

        let failLog = OrderedLog()
        do {
            try await CommandSaga.run(steps: [
                SagaStep(
                    name: "s0", execute: { await failLog.append("e0") }, rollback: { await failLog.append("r0") }
                ),
                SagaStep(
                    name: "s1", execute: { await failLog.append("e1") }, rollback: { await failLog.append("r1") }
                ),
                SagaStep(
                    name: "s2",
                    execute: { () async throws(RackError) in
                        await failLog.append("e2-fail")
                        throw .commandFailed(command: "s2", exitCode: 1, stderrSummary: "failed")
                    },
                    rollback: { await failLog.append("r2") }
                ),
                SagaStep(
                    name: "s3", execute: { await failLog.append("e3-never") }, rollback: { await failLog.append("r3") }
                ),
            ])
            Issue.record("Expected CommandSaga to rethrow step s2 error.")
        } catch let error {
            guard case let .commandFailed(cmd, _, _) = error else {
                Issue.record("Expected commandFailed, got \(error).")
                return
            }
            #expect(cmd == "s2")
        }
        #expect(await failLog.entries == ["e0", "e1", "e2-fail", "r1", "r0"])
    }

    @Test("Preflight rejects externally locked Homebrew lockfile and surfaces brew.env warnings")
    func externalLockPreflightAndBrewEnvAudit() async throws {
        let (root, paths) = try makeRouterTestPaths()
        defer { try? FileManager.default.removeItem(at: root) }

        let lockURL = paths.homebrewLocksDirURL.appendingPathComponent("jq.formula.lock")
        let lockFD = try FileDescriptor.open(
            FilePath(lockURL.path),
            .readWrite,
            options: [.create, .noFollow, .closeOnExec, FileDescriptor.OpenOptions(rawValue: Darwin.O_EXLOCK)],
            permissions: [.ownerReadWrite]
        )

        let pipeRunner = RouterStubCommandRunner { _ async throws(RackError) -> CommandOutput in
            CommandOutput(exitCode: 0, stdout: Data("ok".utf8), stderr: Data(), durationMS: 1)
        }
        let coordinator = EngineCoordinator()
        let router = CommandExecutionRouter(paths: paths, pipeRunner: pipeRunner, coordinator: coordinator)

        let descriptor = TypedCommandDescriptor.brewCleanup(paths: paths, targets: ["jq"], dryRun: false)
        do {
            _ = try await router.execute(descriptor)
            Issue.record("Expected engineBusy while external lock is held.")
        } catch let error {
            guard case let .engineBusy(_, activeTask) = error else {
                Issue.record("Expected engineBusy, got \(error).")
                return
            }
            #expect(activeTask.contains("jq.formula.lock"))
        }
        #expect(pipeRunner.specs.isEmpty)

        try lockFD.close()

        // Write a dangerous user brew.env override and verify GUI surfaces warning while CLI fails closed.
        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewUserConfigDirURL, withIntermediateDirectories: true)
        try Data("HOMEBREW_NO_AUTOREMOVE=0\n".utf8).write(to: paths.authoritativeBrewEnvURL)

        let guiResult = try await router.execute(descriptor)
        #expect(guiResult.brewEnvWarnings.contains { $0.key == "HOMEBREW_NO_AUTOREMOVE" })
        #expect(pipeRunner.specs.count == 1)

        let cliRouter = CommandExecutionRouter(
            paths: paths, pipeRunner: pipeRunner, coordinator: coordinator, processRole: .cli
        )
        await #expect(throws: RackError.self) {
            try await cliRouter.execute(descriptor)
        }

        // Lane B without an interactive runner fails cleanly.
        await #expect(throws: RackError.self) {
            try await router.execute(.brewInstall(paths: paths, targets: ["ripgrep"], isCask: false))
        }
    }

    @Test("PTY slot handle enforces exclusivity and ignores mismatched release")
    func ptySlotExclusivity() async throws {
        let coordinator = EngineCoordinator()
        let h1 = try await coordinator.acquirePTYSlot(engine: .brew, taskTitle: "brew upgrade")
        #expect(await coordinator.currentPTYSlot()?.slotID == h1.slotID)
        await #expect(throws: RackError.self) {
            try await coordinator.acquirePTYSlot(engine: .vfox, taskTitle: "other")
        }
        await coordinator.releasePTYSlot(PTYSlotHandle(engine: .brew, taskTitle: "wrong-id"))
        #expect(await coordinator.isPTYSlotBusy)
        await coordinator.releasePTYSlot(h1)
        #expect(await !coordinator.isPTYSlotBusy)
    }
}
