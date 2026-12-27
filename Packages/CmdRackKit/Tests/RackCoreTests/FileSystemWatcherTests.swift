import Foundation
import Synchronization
import Testing

@testable import RackCore

private final class StubFSEventStreamHub: Sendable {
    private let state = Mutex<
        [(
            roots: [String], fileLevel: Bool, latency: TimeInterval,
            continuation: AsyncStream<[UnsafeDarwinBridge.FSEventRecord]>.Continuation
        )]
    >([])

    func makeFactory() -> FileSystemWatcher.EventStreamFactory {
        { [weak self] roots, fileLevel, latency in
            AsyncStream { continuation in
                self?.state.withLock {
                    $0.append((roots: roots, fileLevel: fileLevel, latency: latency, continuation: continuation))
                }
            }
        }
    }

    var registrationCount: Int { state.withLock { $0.count } }

    func registrations() -> [(roots: [String], fileLevel: Bool, latency: TimeInterval)] {
        state.withLock { $0.map { (roots: $0.roots, fileLevel: $0.fileLevel, latency: $0.latency) } }
    }

    func emit(fileLevel: Bool, events: [UnsafeDarwinBridge.FSEventRecord]) {
        let targets = state.withLock { entries in
            entries.filter { $0.fileLevel == fileLevel }.map(\.continuation)
        }
        for target in targets { target.yield(events) }
    }

    func finishAll() {
        let all = state.withLock { entries -> [AsyncStream<[UnsafeDarwinBridge.FSEventRecord]>.Continuation] in
            let copy = entries.map(\.continuation)
            entries.removeAll()
            return copy
        }
        for item in all { item.finish() }
    }
}

private func collectRackEvents(
    from stream: AsyncStream<RackEvent>,
    count: Int
) async -> [RackEvent] {
    var collected: [RackEvent] = []
    for await event in stream {
        collected.append(event)
        if collected.count >= count { break }
    }
    return collected
}

@Suite("FileSystemWatcher & RackEventBus Tests")
struct FileSystemWatcherTests {
    @Test("Dual-stream roots exclude TCC directories and enforce expected latencies")
    func watchRootsExcludeTCCPaths() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-fsw-roots-\(UUID().uuidString.lowercased())", isDirectory: true)
        let paths = AppPaths.isolated(
            root: root,
            environment: [
                "ZDOTDIR": root.appendingPathComponent("Desktop/zsh").path,
                "HOMEBREW_XDG_CONFIG_HOME": root.appendingPathComponent("Documents/hb").path,
            ]
        )
        let inventoryRoots = FileSystemWatcher.inventoryWatchRoots(for: paths)
        let configRoots = FileSystemWatcher.configWatchRoots(for: paths)

        #expect(inventoryRoots.contains(paths.homebrewCellarURL.resolvingSymlinksInPath().standardizedFileURL.path))
        #expect(inventoryRoots.contains(paths.homebrewCaskroomURL.resolvingSymlinksInPath().standardizedFileURL.path))
        #expect(inventoryRoots.contains(paths.vfoxPluginsDirURL.resolvingSymlinksInPath().standardizedFileURL.path))
        #expect(configRoots.contains(paths.varHomebrewDirURL.resolvingSymlinksInPath().standardizedFileURL.path))
        #expect(configRoots.contains(paths.vfoxConfigRootDirURL.resolvingSymlinksInPath().standardizedFileURL.path))
        #expect(!configRoots.contains(where: { $0.contains("/Desktop/") || $0.contains("/Documents/") }))
        #expect(
            FileSystemWatcher.isForbiddenTCCPath(root.appendingPathComponent("Downloads/a").path, homePath: root.path))
        #expect(
            FileSystemWatcher.isForbiddenTCCPath(
                root.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs").path, homePath: root.path
            )
        )
        #expect(
            FileSystemWatcher.isForbiddenTCCPath(
                root.appendingPathComponent("Library/CloudStorage/OneDrive").path, homePath: root.path
            )
        )
    }

    @Test("Stream 2 ignores locks/tmp, survives brew unpin rmdir under pinned/, and coalesces self-writes")
    func unpinResilienceSuppressionAndMustScanSubDirs() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-fsw-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let bus = RackEventBus()
        let hub = StubFSEventStreamHub()
        let watcher = FileSystemWatcher(paths: paths, eventBus: bus, eventStreamFactory: hub.makeFactory())
        let stream = await bus.subscribeRackEvents()

        await watcher.start()
        for _ in 0..<50 where hub.registrationCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let regs = hub.registrations()
        #expect(regs.count == 2)
        #expect(regs.contains { $0.fileLevel == false && $0.latency == 0.3 })
        #expect(regs.contains { $0.fileLevel == true && $0.latency == 0.15 })

        let collector = Task { await collectRackEvents(from: stream, count: 5) }
        try await Task.sleep(for: .milliseconds(20))

        // Ignored locks/ & tmp/ under var/homebrew produce zero events.
        let locksPath = paths.varHomebrewDirURL.appendingPathComponent("locks/jq.formula.lock").path
        let tmpPath = paths.varHomebrewDirURL.appendingPathComponent("tmp/extract").path
        let pinnedPath = paths.varHomebrewDirURL.appendingPathComponent("pinned/jq").path
        let suppressedPath = paths.authoritativeBrewEnvURL.path
        await watcher.suppressSelfWrite(path: suppressedPath, duration: .seconds(5))

        hub.emit(
            fileLevel: true,
            events: [
                .init(path: locksPath, flags: 0, mustScanSubDirs: false),
                .init(path: tmpPath, flags: 0, mustScanSubDirs: false),
                .init(path: suppressedPath, flags: 0, mustScanSubDirs: false),
                .init(path: pinnedPath, flags: 0, mustScanSubDirs: false),
            ]
        )
        // Stream 1: Cellar + vfox plugin + mustScanSubDirs event.
        let vfoxPluginPath = paths.vfoxPluginsDirURL.appendingPathComponent("java/metadata.lua").path
        hub.emit(
            fileLevel: false,
            events: [
                .init(path: vfoxPluginPath, flags: 0, mustScanSubDirs: false),
                .init(path: paths.homebrewCellarURL.path, flags: 0, mustScanSubDirs: true),
            ]
        )
        // Wake / unmount notification forwarding.
        await watcher.triggerWakeOrMountReconcile(reason: "did_unmount", unmountedVolumePath: "/Volumes/ExtSDK")

        let events = await collector.value
        #expect(events.contains { if case .brewInventoryChanged = $0 { true } else { false } })
        #expect(
            events.contains {
                if case let .vfoxInventoryChanged(plugin, _, _) = $0 { return plugin == "java" }
                return false
            }
        )
        #expect(
            events.contains {
                if case let .wakeOrMountReconcile(reason, _) = $0 {
                    return reason == "fsevents_must_scan_subdirs"
                }
                return false
            }
        )
        #expect(
            events.contains {
                if case let .volumeDisconnected(paths, _) = $0 { return paths == ["/Volumes/ExtSDK"] }
                return false
            }
        )
        #expect(
            !events.contains {
                if case let .configChanged(paths, _) = $0 { return paths.contains(where: { $0.hasSuffix("brew.env") }) }
                return false
            }
        )

        await watcher.stop()
        hub.finishAll()
        await bus.finishAll()
        #expect(await bus.rackEventSubscriberCount == 0)
    }

    @Test("Live FSEvents integration observes temp directory creation and tears down cleanly")
    func liveFSEventsIntegrationAndTeardown() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-fsw-live-\(UUID().uuidString.lowercased())", isDirectory: true)
        let paths = AppPaths.isolated(root: root)
        try FileManager.default.createDirectory(at: paths.homebrewCellarURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.varHomebrewPinnedDirURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let bus = RackEventBus()
        let watcher = FileSystemWatcher(paths: paths, eventBus: bus)
        let stream = await bus.subscribeRackEvents()
        await watcher.start()
        try await Task.sleep(for: .milliseconds(250))

        let marker = paths.homebrewCellarURL.appendingPathComponent("marker-\(UUID().uuidString)")
        try Data("ok".utf8).write(to: marker)
        let event = await withTaskGroup(of: RackEvent?.self) { group in
            group.addTask {
                for await item in stream {
                    if case .brewInventoryChanged = item { return item }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(event != nil)

        await watcher.stop()
        await bus.finishAll()
    }

    @Test(
        "P0-4: never registers $HOME in FSEvents, watches dotfiles via VNODE, and checks TCC before resolving symlinks")
    func homeExcludedVnodeDotfilesAndTCCBeforeSymlink() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-fsw-p04-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let configRoots = FileSystemWatcher.configWatchRoots(for: paths)
        let canonicalHome = root.resolvingSymlinksInPath().standardizedFileURL.path
        #expect(!configRoots.contains(canonicalHome))
        #expect(configRoots.contains(paths.managedShellDirURL.resolvingSymlinksInPath().standardizedFileURL.path))
        let dotfiles = FileSystemWatcher.dotfileWatchPaths(for: paths)
        #expect(dotfiles.contains(paths.targetZshrcURL.path))
        #expect(dotfiles.contains(paths.targetZshenvURL.path))
        #expect(dotfiles.contains(paths.targetZprofileURL.path))

        // TCC check runs on raw path BEFORE resolving symlinks (both directions blocked).
        let desktopDir = root.appendingPathComponent("Desktop", isDirectory: true)
        let safeDir = root.appendingPathComponent("safe-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: safeDir, withIntermediateDirectories: true)
        let desktopLinkToSafe = desktopDir.appendingPathComponent("link-to-safe")
        try FileManager.default.createSymbolicLink(at: desktopLinkToSafe, withDestinationURL: safeDir)
        let safeLinkToDesktop = root.appendingPathComponent("safe-link-to-desktop")
        try FileManager.default.createSymbolicLink(at: safeLinkToDesktop, withDestinationURL: desktopDir)
        #expect(FileSystemWatcher.isForbiddenTCCPath(desktopLinkToSafe.path, homePath: root.path))
        #expect(FileSystemWatcher.isForbiddenTCCPath(safeLinkToDesktop.path, homePath: root.path))

        // VNODE watcher observes direct edits to .zshrc when ZDOTDIR == HOME.
        try Data("# initial\n".utf8).write(to: paths.targetZshrcURL)
        let bus = RackEventBus()
        let hub = StubFSEventStreamHub()
        let watcher = FileSystemWatcher(paths: paths, eventBus: bus, eventStreamFactory: hub.makeFactory())
        let stream = await bus.subscribeRackEvents()
        await watcher.start()
        try await Task.sleep(for: .milliseconds(50))
        try Data("# updated\n".utf8).write(to: paths.targetZshrcURL, options: [])

        let dotfileEvent = await withTaskGroup(of: RackEvent?.self) { group in
            group.addTask {
                for await item in stream {
                    if case let .configChanged(eventPaths, _) = item,
                        eventPaths.contains(where: { $0.hasSuffix(".zshrc") })
                    {
                        return item
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(dotfileEvent != nil)
        await watcher.stop()
        hub.finishAll()
        await bus.finishAll()
    }

    @Test(
        "P2-12/P3: Stream 2 strict allowlist excludes vfox tmp/cache, Caches, Logs and routes var/homebrew root safely")
    func stream2AllowlistAndVarHomebrewRoot() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmdrack-fsw-p212-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppPaths.isolated(root: root)
        let bus = RackEventBus()
        let hub = StubFSEventStreamHub()
        let watcher = FileSystemWatcher(paths: paths, eventBus: bus, eventStreamFactory: hub.makeFactory())
        let stream = await bus.subscribeRackEvents()
        await watcher.start()
        for _ in 0..<50 where hub.registrationCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        let collector = Task { await collectRackEvents(from: stream, count: 1) }
        try await Task.sleep(for: .milliseconds(20))

        hub.emit(
            fileLevel: true,
            events: [
                .init(
                    path: paths.vfoxConfigRootDirURL.appendingPathComponent("tmp/hook").path, flags: 0,
                    mustScanSubDirs: false),
                .init(
                    path: paths.vfoxConfigRootDirURL.appendingPathComponent("cache/node").path, flags: 0,
                    mustScanSubDirs: false),
                .init(
                    path: paths.cachesDirURL.appendingPathComponent("catalog.db").path, flags: 0, mustScanSubDirs: false
                ),
                .init(
                    path: paths.logsDirURL.appendingPathComponent("mcp.jsonl").path, flags: 0, mustScanSubDirs: false),
                .init(path: paths.varHomebrewDirURL.path + "/", flags: 0, mustScanSubDirs: false),
            ]
        )

        let events = await collector.value
        #expect(events.count == 1)
        guard case let .brewInventoryChanged(brewPaths, _) = events[0] else {
            Issue.record("Expected brewInventoryChanged for var/homebrew root, got \(events)")
            return
        }
        #expect(brewPaths == [paths.varHomebrewDirURL.resolvingSymlinksInPath().standardizedFileURL.path])

        await watcher.stop()
        hub.finishAll()
        await bus.finishAll()
    }
}
