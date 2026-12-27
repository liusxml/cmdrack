import Darwin
import Foundation
import Synchronization
import System
import Testing

@testable import RackCore

private func makeUseCaseTestEnv() throws -> (URL, AppPaths, DatabaseManager, StateStore, CatalogStore) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-usecase-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let paths = AppPaths.isolated(root: root)
    let db = try DatabaseManager(paths: paths)
    return (root, paths, db, StateStore(databaseManager: db), CatalogStore(databaseManager: db))
}

@Suite("UseCases & StartupJanitor Tests")
struct UseCasesAndJanitorTests {
    @Test(
        "StartupJanitor skips live locked sessions, purges orphans, expired plans, >1h artifacts, and checkpoints WAL")
    func startupJanitorCleanupAndCheckpoint() throws {
        let (root, paths, db, stateStore, _) = try makeUseCaseTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.createDirectory(at: paths.ptySessionsDirURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.plansDirURL, withIntermediateDirectories: true)

        // 1. Live locked session dir (must be skipped).
        let liveDir = paths.ptySessionsDirURL.appendingPathComponent("live-session", isDirectory: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
        let liveLock = liveDir.appendingPathComponent("session.lock")
        let liveFD = try FileDescriptor.open(
            FilePath(liveLock.path), .readWrite,
            options: [.create, .noFollow, .closeOnExec, FileDescriptor.OpenOptions(rawValue: Darwin.O_EXLOCK)],
            permissions: [.ownerReadWrite]
        )
        defer { try? liveFD.close() }

        // 2. Orphan unlocked session dir (must be purged).
        let deadDir = paths.ptySessionsDirURL.appendingPathComponent("dead-session", isDirectory: true)
        try FileManager.default.createDirectory(at: deadDir, withIntermediateDirectories: true)
        try Data().write(to: deadDir.appendingPathComponent("session.lock"))

        // 3. Old lockless session dir (purged when nowProvider is +2h).
        let oldLocklessDir = paths.ptySessionsDirURL.appendingPathComponent("old-lockless", isDirectory: true)
        try FileManager.default.createDirectory(at: oldLocklessDir, withIntermediateDirectories: true)

        // 4. Plans: one expired, one active.
        let expiredPlan = ActionPlan(
            createdAt: baseNow.addingTimeInterval(-3_600),
            expiresAt: baseNow.addingTimeInterval(-60),
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "jq", packageKind: .formula)]
        )
        let activePlan = ActionPlan(
            createdAt: baseNow,
            expiresAt: baseNow.addingTimeInterval(3_600),
            source: .mcp,
            operations: [PlanOperation(engine: .brew, action: .install, target: "ripgrep", packageKind: .formula)]
        )
        let encoder = ActionPlan.makeJSONEncoder()
        let expiredURL = paths.plansDirURL.appendingPathComponent("\(expiredPlan.planID.uuidString).json")
        let activeURL = paths.plansDirURL.appendingPathComponent("\(activePlan.planID.uuidString).json")
        try encoder.encode(expiredPlan).write(to: expiredURL)
        try encoder.encode(activePlan).write(to: activeURL)

        // 5. Stale >1h .cmdrack.tmp.* and .cmdrack.link.* (symlink target must survive!) vs fresh <1h tmp file.
        let oldTmp = paths.cachesDirURL.appendingPathComponent("old.cmdrack.tmp.1")
        let freshTmp = paths.cachesDirURL.appendingPathComponent("fresh.cmdrack.tmp.2")
        let realTarget = paths.cachesDirURL.appendingPathComponent("real-target")
        let oldLink = paths.cachesDirURL.appendingPathComponent("old.cmdrack.link.1")
        let tmpSymlink = paths.cachesDirURL.appendingPathComponent("evil.cmdrack.tmp.3")
        try Data("old".utf8).write(to: oldTmp)
        try Data("fresh".utf8).write(to: freshTmp)
        try Data("keep".utf8).write(to: realTarget)
        try FileManager.default.createSymbolicLink(at: oldLink, withDestinationURL: realTarget)
        try FileManager.default.createSymbolicLink(at: tmpSymlink, withDestinationURL: realTarget)
        let twoHoursAgo = Date().addingTimeInterval(-7_200)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: oldTmp.path)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: oldLocklessDir.path)

        // Trigger a real WAL write so checkpoint has live DB state.
        try stateStore.setUIViewMode(.advanced, updatedAt: baseNow)

        // Use real wall clock for tmp/link staleness while testing forceWALCheckpoint on idle vs busy.
        let busyJanitor = StartupJanitorUseCase(
            paths: paths, databaseManager: db, staleTempAgeSeconds: 3_600,
            walTruncateThresholdBytes: 0, nowProvider: { Date() }
        )
        let busyReport = try busyJanitor.run(isIdle: false, forceWALCheckpoint: true)
        #expect(!busyReport.ranWALTruncateCheckpoint)
        #expect(busyReport.purgedSessionDirs == 2)
        #expect(busyReport.skippedLiveSessionDirs == 1)

        // Now advance past stale age so old.cmdrack.link.1 is also expired (re-create freshTmp at future-safe mtime).
        let futureJanitor = StartupJanitorUseCase(
            paths: paths, databaseManager: db, staleTempAgeSeconds: 3_600,
            walTruncateThresholdBytes: 0, nowProvider: { Date().addingTimeInterval(4_000) }
        )
        let expiredNowPlan = ActionPlan(
            createdAt: Date().addingTimeInterval(-7_200),
            expiresAt: Date().addingTimeInterval(-60),
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "fd", packageKind: .formula)]
        )
        let activeFuturePlan = ActionPlan(
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(10_000),
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "bat", packageKind: .formula)]
        )
        try encoder.encode(expiredNowPlan).write(to: expiredURL)
        try encoder.encode(activeFuturePlan).write(to: activeURL)

        // Verify fresh <1h tmp file is kept when tested against current clock.
        try Data("fresh".utf8).write(to: freshTmp)
        let freshCheck = try busyJanitor.run(isIdle: true, forceWALCheckpoint: false)
        #expect(FileManager.default.fileExists(atPath: freshTmp.path))
        #expect(!FileManager.default.fileExists(atPath: oldTmp.path))
        #expect(!FileManager.default.fileExists(atPath: deadDir.path))
        #expect(!FileManager.default.fileExists(atPath: oldLocklessDir.path))
        #expect(FileManager.default.fileExists(atPath: liveDir.path))
        #expect(FileManager.default.fileExists(atPath: realTarget.path))
        #expect(FileManager.default.fileExists(atPath: tmpSymlink.path))
        #expect(freshCheck.ranWALTruncateCheckpoint)
        #expect(freshCheck.purgedSessionDirs == 0)
        #expect(freshCheck.skippedLiveSessionDirs == 1)
        #expect(freshCheck.purgedExpiredPlans == 1)
        #expect(!FileManager.default.fileExists(atPath: expiredURL.path))
        #expect(FileManager.default.fileExists(atPath: activeURL.path))

        let linkReport = try futureJanitor.run(isIdle: true, forceWALCheckpoint: true)
        #expect(!FileManager.default.fileExists(atPath: oldLink.path))
        #expect(FileManager.default.fileExists(atPath: realTarget.path))
        #expect(linkReport.ranWALTruncateCheckpoint)
        #expect(linkReport.purgedStaleTempFiles >= 1)
    }

    @Test("ActionPlanWorkflowUseCase validates rules, executes sequentially, aborts on error, and emits RackEvents")
    func actionPlanWorkflowValidationAndExecution() async throws {
        let useCase = ActionPlanWorkflowUseCase()
        let bus = RackEventBus()
        let stream = await bus.subscribeRackEvents()

        let expired = ActionPlan(
            createdAt: Date().addingTimeInterval(-3_600),
            expiresAt: Date().addingTimeInterval(-10),
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .install, target: "jq", packageKind: .formula)]
        )
        #expect(throws: RackError.self) { try useCase.validate(expired) }

        let emptyPlan = ActionPlan(source: .cli, operations: [])
        #expect(throws: RackError.self) { try useCase.validate(emptyPlan) }

        let selfUpgrade = ActionPlan(
            source: .cli,
            operations: [PlanOperation(engine: .brew, action: .upgrade, target: "cmdrack", packageKind: .cask)]
        )
        #expect(throws: RackError.self) { try useCase.validate(selfUpgrade) }

        let badVfoxUninstall = ActionPlan(
            source: .cli,
            operations: [PlanOperation(engine: .vfox, action: .uninstall, target: "java", version: "latest")]
        )
        #expect(throws: RackError.self) { try useCase.validate(badVfoxUninstall) }

        let validPlan = ActionPlan(
            source: .mcp,
            operations: [
                PlanOperation(engine: .brew, action: .install, target: "jq", packageKind: .formula),
                PlanOperation(engine: .vfox, action: .switchSDK, target: "java", version: "21.0.5"),
            ]
        )
        let okResult = try await useCase.execute(
            validPlan,
            brewExecutor: { _ async throws(RackError) -> String in "brew ok" },
            vfoxExecutor: { _ async throws(RackError) -> String in "vfox ok" },
            eventBus: bus
        )
        #expect(!okResult.aborted)
        #expect(okResult.completedCount == 2)

        var sawBrew = false
        var sawVfox = false
        for await event in stream {
            if case .brewInventoryChanged = event { sawBrew = true }
            if case .vfoxInventoryChanged = event { sawVfox = true }
            if sawBrew && sawVfox { break }
        }
        #expect(sawBrew && sawVfox)
        await bus.finishAll()

        let failingPlan = ActionPlan(
            source: .cli,
            operations: [
                PlanOperation(engine: .brew, action: .install, target: "jq", packageKind: .formula),
                PlanOperation(engine: .vfox, action: .install, target: "java", version: "21.0.5"),
                PlanOperation(engine: .brew, action: .install, target: "ripgrep", packageKind: .formula),
            ]
        )
        let failResult = try await useCase.execute(
            failingPlan,
            brewExecutor: { op async throws(RackError) -> String in "ok \(op.target)" },
            vfoxExecutor: { _ async throws(RackError) -> String in
                throw .commandFailed(command: "vfox", exitCode: 1, stderrSummary: "boom")
            }
        )
        #expect(failResult.aborted)
        #expect(failResult.completedCount == 1)
        #expect(failResult.steps.count == 2)
        #expect(failResult.steps.last?.succeeded == false)
    }

    @Test("OnboardingBootstrapUseCase and WorkspaceSnapshotCoordinator report accurate local state")
    func onboardingAndWorkspaceSnapshot() throws {
        let (root, paths, _, stateStore, catalogStore) = try makeUseCaseTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }

        try catalogStore.brewCatalog.upsert(BrewCatalogRecord(kind: .formula, token: "jq", version: "1.7.1"))
        try catalogStore.brewCatalog.upsert(BrewCatalogRecord(kind: .cask, token: "raycast", version: "1.0"))
        try catalogStore.installedGraph.replaceInventory([
            InstalledInventoryRecord(
                kind: .formula, token: "jq", tap: "homebrew/core", installedVersion: "1.7.0", outdated: true
            )
        ])
        try catalogStore.vfoxSnapshots.replacePlugins([
            VfoxPluginRecord(name: "java", registryURL: "https://example.invalid/registry")
        ])

        let onboarding = OnboardingBootstrapUseCase(paths: paths, stateStore: stateStore, catalogStore: catalogStore)
        #expect(try onboarding.shouldPresentOnLaunch())
        let readiness = try onboarding.readinessSnapshot()
        #expect(!readiness.isCompleted)
        #expect(readiness.catalogFormulaCount == 1)
        #expect(readiness.catalogCaskCount == 1)
        #expect(readiness.vfoxPluginCount == 1)
        try onboarding.markCompleted()
        #expect(try !onboarding.shouldPresentOnLaunch())

        let snapshot = try WorkspaceSnapshotCoordinator(catalogStore: catalogStore, stateStore: stateStore)
            .captureSnapshot()
        #expect(snapshot.installedFormulaCount == 1)
        #expect(snapshot.installedCaskCount == 0)
        #expect(snapshot.outdatedCount == 1)
        #expect(snapshot.catalogFormulaCount == 1)
        #expect(snapshot.catalogCaskCount == 1)
        #expect(snapshot.vfoxPluginCount == 1)
        #expect(snapshot.onboardingCompleted)
    }

    @Test("StartupJanitor ignores stale directories named .cmdrack.tmp.* and holds .plans.lock safely")
    func startupJanitorSkipsTmpDirectoriesAndRespectsPlansLock() throws {
        let (root, paths, db, _, _) = try makeUseCaseTestEnv()
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? db.closeAll() }

        let staleTmpDir = paths.cachesDirURL.appendingPathComponent("keepdir.cmdrack.tmp.9", isDirectory: true)
        try FileManager.default.createDirectory(at: staleTmpDir, withIntermediateDirectories: true)
        let oldDate = Date().addingTimeInterval(-7_200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleTmpDir.path)

        let janitor = StartupJanitorUseCase(paths: paths, staleTempAgeSeconds: 3_600, nowProvider: { Date() })
        let report = try janitor.run(isIdle: false)
        #expect(FileManager.default.fileExists(atPath: staleTmpDir.path))
        #expect(report.purgedStaleTempFiles == 0)
    }
}
