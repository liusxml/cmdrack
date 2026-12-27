public import Foundation

/// Dual-stream `NoDefer` `FSEvents` watcher (zero `AppKit` imports, zero TCC watches).
/// - Stream 1 (`fileLevel: false`, `latency: 0.3`): `Cellar`, `Caskroom`, `vfox` `plugin/` & `cache/`,
///   `/Applications`, `~/Applications`.
/// - Stream 2 (`fileLevel: true`, `latency: 0.15`): `var/homebrew` (strictly filtered to `linked/`,
///   `pinned/`, `pinned_casks/`, ignoring `locks/` & `tmp/` so `brew unpin` `rmdir` never drops the watch),
///   authoritative Homebrew user config dir, `$HOME/.vfox`, `$ZDOTDIR`, and Claude Desktop config dir.
public actor FileSystemWatcher {
    public typealias EventStreamFactory =
        @Sendable (_ roots: [String], _ fileLevel: Bool, _ latency: TimeInterval) -> AsyncStream<
            [UnsafeDarwinBridge.FSEventRecord]
        >

    public static let inventoryLatency: TimeInterval = 0.3
    public static let configLatency: TimeInterval = 0.15
    private static let allowedVarHomebrewSubdirs = ["linked", "pinned", "pinned_casks"]
    private static let ignoredVarHomebrewSubdirs = ["locks", "tmp"]
    private static let forbiddenTCCRelativePaths = [
        "Desktop",
        "Documents",
        "Downloads",
        "Library/Mobile Documents",
        "Library/CloudStorage",
    ]

    public let paths: AppPaths
    private let eventBus: RackEventBus
    private let eventStreamFactory: EventStreamFactory
    private let volumeOnlineChecker: @Sendable (String) -> Bool
    private let nowProvider: @Sendable () -> Date

    private var stream1Task: Task<Void, Never>?
    private var stream2Task: Task<Void, Never>?
    private var selfWriteSuppressions: [String: ContinuousClock.Instant] = [:]
    private let clock = ContinuousClock()
    private var isStarted = false

    public init(
        paths: AppPaths,
        eventBus: RackEventBus,
        eventStreamFactory: EventStreamFactory? = nil,
        volumeOnlineChecker: @escaping @Sendable (String) -> Bool = UnsafeDarwinBridge.isExternalStoragePathOnline(_:),
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.eventBus = eventBus
        self.eventStreamFactory = eventStreamFactory ?? UnsafeDarwinBridge.observeFileSystem
        self.volumeOnlineChecker = volumeOnlineChecker
        self.nowProvider = nowProvider
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true

        let inventoryRoots = Self.inventoryWatchRoots(for: paths)
        let configRoots = Self.configWatchRoots(for: paths)
        let factory = eventStreamFactory

        if !inventoryRoots.isEmpty {
            stream1Task = Task { [weak self] in
                let stream = factory(inventoryRoots, false, Self.inventoryLatency)
                for await batch in stream {
                    guard !Task.isCancelled, let self else { break }
                    await self.handleEvents(batch, isInventoryStream: true)
                }
            }
        }
        if !configRoots.isEmpty {
            stream2Task = Task { [weak self] in
                let stream = factory(configRoots, true, Self.configLatency)
                for await batch in stream {
                    guard !Task.isCancelled, let self else { break }
                    await self.handleEvents(batch, isInventoryStream: false)
                }
            }
        }
    }

    public func stop() {
        isStarted = false
        stream1Task?.cancel()
        stream1Task = nil
        stream2Task?.cancel()
        stream2Task = nil
        selfWriteSuppressions.removeAll()
    }

    /// Suppresses watcher events matching `path` (or descendants) until `duration` elapses.
    public func suppressSelfWrite(path: String, duration: Duration = .milliseconds(500)) {
        let canonical = Self.canonicalPath(path)
        selfWriteSuppressions[canonical] = clock.now + duration
    }

    /// Forwards system wake, volume mount, or volume unmount notifications into `RackEventBus`,
    /// also checking configured external `vfox` `storage.sdkPath` availability.
    public func triggerWakeOrMountReconcile(reason: String, unmountedVolumePath: String? = nil) async {
        let now = nowProvider()
        var disconnected: [String] = []
        if let unmountedVolumePath, !unmountedVolumePath.isEmpty {
            disconnected.append(unmountedVolumePath)
        }
        if let sdkPath = VfoxDiskInventoryScanner(paths: paths).readConfiguredSDKPath() {
            let expanded = AppPaths.expandTilde(sdkPath, homeDirectoryURL: paths.homeDirectoryURL).path
            if !volumeOnlineChecker(expanded), !disconnected.contains(expanded) {
                disconnected.append(expanded)
            }
        }
        if !disconnected.isEmpty {
            await eventBus.publish(.volumeDisconnected(paths: disconnected, timestamp: now))
        }
        await eventBus.publish(.wakeOrMountReconcile(reason: reason, timestamp: now))
    }

    /// Resolves canonical non-TCC Stream 1 roots (`fileLevel: false`, `latency: 0.3`).
    public static func inventoryWatchRoots(for paths: AppPaths) -> [String] {
        let vfoxHomeCache = paths.vfoxPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        let vfoxDefaultCache = paths.vfoxConfigRootDirURL.appendingPathComponent("cache", isDirectory: true)
        let userApps = paths.homeDirectoryURL.appendingPathComponent("Applications", isDirectory: true)
        let candidates = [
            paths.homebrewCellarURL.path,
            paths.homebrewCaskroomURL.path,
            paths.vfoxPluginsDirURL.path,
            vfoxHomeCache.path,
            vfoxDefaultCache.path,
            paths.defaultApplicationsDirectoryURL.path,
            userApps.path,
        ]
        return sanitizeWatchRoots(candidates, homePath: paths.homeDirectoryURL.path)
    }

    /// Resolves canonical non-TCC Stream 2 roots (`fileLevel: true`, `latency: 0.15`).
    public static func configWatchRoots(for paths: AppPaths) -> [String] {
        let candidates = [
            paths.varHomebrewDirURL.path,
            paths.authoritativeBrewUserConfigDirURL.path,
            paths.vfoxConfigRootDirURL.path,
            paths.zdotdirURL.path,
            paths.claudeDesktopConfigURL.deletingLastPathComponent().path,
        ]
        return sanitizeWatchRoots(candidates, homePath: paths.homeDirectoryURL.path)
    }

    /// Returns `true` when `path` is inside a TCC-protected user or cloud-drive directory.
    public static func isForbiddenTCCPath(_ path: String, homePath: String) -> Bool {
        let canonicalHome = canonicalPath(homePath)
        let canonicalTarget = canonicalPath(path)
        for rel in forbiddenTCCRelativePaths {
            let blocked = canonicalHome + "/" + rel
            if canonicalTarget == blocked || canonicalTarget.hasPrefix(blocked + "/") {
                return true
            }
        }
        return false
    }

    // MARK: - Internal Event Filtering & Dispatch

    private func handleEvents(_ batch: [UnsafeDarwinBridge.FSEventRecord], isInventoryStream: Bool) async {
        pruneExpiredSuppressions()
        let varBrewRoot = Self.canonicalPath(paths.varHomebrewDirURL.path)
        let brewCellarRoot = Self.canonicalPath(paths.homebrewCellarURL.path)
        let brewCaskroomRoot = Self.canonicalPath(paths.homebrewCaskroomURL.path)
        let vfoxPluginRoot = Self.canonicalPath(paths.vfoxPluginsDirURL.path)
        let vfoxConfigRoot = Self.canonicalPath(paths.vfoxConfigRootDirURL.path)
        let vfoxHomeCacheRoot = Self.canonicalPath(
            paths.vfoxPluginsDirURL.deletingLastPathComponent().appendingPathComponent("cache").path
        )
        let vfoxDefaultCacheRoot = Self.canonicalPath(
            paths.vfoxConfigRootDirURL.appendingPathComponent("cache").path
        )
        let systemAppsRoot = Self.canonicalPath(paths.defaultApplicationsDirectoryURL.path)
        let userAppsRoot = Self.canonicalPath(paths.homeDirectoryURL.appendingPathComponent("Applications").path)

        var needsFullReconcile = false
        var brewPaths: [String] = []
        var vfoxPaths: [String] = []
        var configPaths: [String] = []
        var seen: Set<String> = []

        for event in batch {
            let canonical = Self.canonicalPath(event.path)
            if isSuppressed(canonical) { continue }
            if !isInventoryStream && !Self.shouldAcceptVarHomebrewPath(canonical, varHomebrewRoot: varBrewRoot) {
                continue
            }
            if event.mustScanSubDirs {
                needsFullReconcile = true
                continue
            }
            guard seen.insert(canonical).inserted else { continue }

            if Self.isWithin(canonical, root: brewCellarRoot)
                || Self.isWithin(canonical, root: brewCaskroomRoot)
                || Self.isWithin(canonical, root: systemAppsRoot)
                || Self.isWithin(canonical, root: userAppsRoot)
                || Self.isAllowedVarHomebrewSubpath(canonical, varHomebrewRoot: varBrewRoot)
            {
                brewPaths.append(canonical)
            } else if Self.isWithin(canonical, root: vfoxPluginRoot)
                || Self.isWithin(canonical, root: vfoxHomeCacheRoot)
                || Self.isWithin(canonical, root: vfoxDefaultCacheRoot)
            {
                vfoxPaths.append(canonical)
            } else {
                if Self.isWithin(canonical, root: vfoxConfigRoot) {
                    vfoxPaths.append(canonical)
                }
                configPaths.append(canonical)
            }
        }

        let now = nowProvider()
        if needsFullReconcile {
            await eventBus.publish(.wakeOrMountReconcile(reason: "fsevents_must_scan_subdirs", timestamp: now))
        }
        if !brewPaths.isEmpty {
            await eventBus.publish(.brewInventoryChanged(paths: brewPaths.sorted(), timestamp: now))
        }
        if !vfoxPaths.isEmpty {
            let plugin = Self.extractVfoxPluginName(from: vfoxPaths, pluginRoot: vfoxPluginRoot)
            await eventBus.publish(.vfoxInventoryChanged(plugin: plugin, paths: vfoxPaths.sorted(), timestamp: now))
        }
        if !configPaths.isEmpty {
            await eventBus.publish(.configChanged(paths: configPaths.sorted(), timestamp: now))
        }
    }

    private func pruneExpiredSuppressions() {
        let now = clock.now
        selfWriteSuppressions = selfWriteSuppressions.filter { $0.value > now }
    }

    private func isSuppressed(_ canonicalPath: String) -> Bool {
        let now = clock.now
        return selfWriteSuppressions.contains { root, deadline in
            deadline > now && Self.isWithin(canonicalPath, root: root)
        }
    }

    private static func sanitizeWatchRoots(_ candidates: [String], homePath: String) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in candidates {
            let canonical = canonicalPath(raw)
            guard !canonical.isEmpty, !isForbiddenTCCPath(canonical, homePath: homePath) else { continue }
            if seen.insert(canonical).inserted { result.append(canonical) }
        }
        return result
    }

    private static func shouldAcceptVarHomebrewPath(_ path: String, varHomebrewRoot: String) -> Bool {
        guard isWithin(path, root: varHomebrewRoot) else { return true }
        if path == varHomebrewRoot { return true }
        let suffix = String(path.dropFirst(varHomebrewRoot.count + 1))
        let topComponent = String(suffix.split(separator: "/", maxSplits: 1)[0])
        if ignoredVarHomebrewSubdirs.contains(topComponent) { return false }
        return allowedVarHomebrewSubdirs.contains(topComponent)
    }

    private static func isAllowedVarHomebrewSubpath(_ path: String, varHomebrewRoot: String) -> Bool {
        for sub in allowedVarHomebrewSubdirs {
            if isWithin(path, root: varHomebrewRoot + "/" + sub) { return true }
        }
        return false
    }

    private static func extractVfoxPluginName(from paths: [String], pluginRoot: String) -> String? {
        for path in paths where path.hasPrefix(pluginRoot + "/") {
            let rel = path.dropFirst(pluginRoot.count + 1)
            if let first = rel.split(separator: "/", maxSplits: 1).first, !first.isEmpty {
                return String(first)
            }
        }
        return nil
    }

    private static func isWithin(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private static func canonicalPath(_ raw: String) -> String {
        URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
