import Darwin
import Dispatch
public import Foundation
import Synchronization
import System

/// Dual-stream `NoDefer` `FSEvents` watcher (zero `AppKit` imports, zero TCC watches).
/// - Stream 1 (`fileLevel: false`, `latency: 0.3`): `Cellar`, `Caskroom`, `vfox` `plugin/` & `cache/`,
///   `/Applications`, `~/Applications`.
/// - Stream 2 (`fileLevel: true`, `latency: 0.15`): `var/homebrew` (strictly filtered to root, `linked/`,
///   `pinned/`, `pinned_casks/`, ignoring `locks/` & `tmp/`), authoritative Homebrew user config dir,
///   `$HOME/.vfox` (excluding `tmp/` & `cache/`), `$HOME/.config/cmdrack`, Claude Desktop config dir,
///   and non-`$HOME` `$ZDOTDIR`. When `$ZDOTDIR == $HOME`, watches target dotfiles non-recursively
///   via VNODE `DispatchSourceFileSystemObject` instead of registering `$HOME` in `FSEvents`.
public actor FileSystemWatcher {
    public typealias EventStreamFactory =
        @Sendable (_ roots: [String], _ fileLevel: Bool, _ latency: TimeInterval) -> AsyncStream<
            [UnsafeDarwinBridge.FSEventRecord]
        >

    private struct WatcherHandles: @unchecked Sendable {
        var stream1Task: Task<Void, Never>?
        var stream2Task: Task<Void, Never>?
        var vnodeSources: [String: any DispatchSourceFileSystemObject] = [:]
    }

    public static let inventoryLatency: TimeInterval = 0.3
    public static let configLatency: TimeInterval = 0.15
    private static let allowedVarHomebrewSubdirs = ["linked", "pinned", "pinned_casks"]
    private static let ignoredVarHomebrewSubdirs = ["locks", "tmp"]
    private static let ignoredVfoxConfigSubdirs = ["tmp", "cache"]
    private static let forbiddenTCCRelativePaths = [
        "Desktop", "Documents", "Downloads", "Library/Mobile Documents", "Library/CloudStorage",
    ]

    public let paths: AppPaths
    private let eventBus: RackEventBus
    private let eventStreamFactory: EventStreamFactory
    private let volumeOnlineChecker: @Sendable (String) -> Bool
    private let nowProvider: @Sendable () -> Date

    private let handles = Mutex(WatcherHandles())
    private let vnodeQueue = DispatchQueue(label: "com.chonkybird.cmdrack.fsw.vnode")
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

    deinit { cancelAllHandles() }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        let inventoryRoots = Self.inventoryWatchRoots(for: paths)
        let configRoots = Self.configWatchRoots(for: paths)
        let factory = eventStreamFactory
        let s1: Task<Void, Never>? =
            inventoryRoots.isEmpty
            ? nil
            : Task { [weak self] in
                for await batch in factory(inventoryRoots, false, Self.inventoryLatency) {
                    guard !Task.isCancelled, let self else { break }
                    await self.handleEvents(batch, isInventoryStream: true)
                }
            }
        let s2: Task<Void, Never>? =
            configRoots.isEmpty
            ? nil
            : Task { [weak self] in
                for await batch in factory(configRoots, true, Self.configLatency) {
                    guard !Task.isCancelled, let self else { break }
                    await self.handleEvents(batch, isInventoryStream: false)
                }
            }
        handles.withLock {
            $0.stream1Task = s1
            $0.stream2Task = s2
        }
        startDotfileVnodeWatchersIfNeeded()
    }

    public func stop() {
        isStarted = false
        cancelAllHandles()
        selfWriteSuppressions.removeAll()
    }

    private nonisolated func cancelAllHandles() {
        let drained = handles.withLock {
            box -> (Task<Void, Never>?, Task<Void, Never>?, [any DispatchSourceFileSystemObject]) in
            let snapshot = (box.stream1Task, box.stream2Task, Array(box.vnodeSources.values))
            box.stream1Task = nil
            box.stream2Task = nil
            box.vnodeSources.removeAll()
            return snapshot
        }
        drained.0?.cancel()
        drained.1?.cancel()
        for source in drained.2 { source.cancel() }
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
        if let sdkPath = EnvironmentParsing.readVfoxConfiguredSDKPath(from: paths.vfoxConfigFileURL) {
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
    /// Never registers `$HOME` recursively; when `$ZDOTDIR == $HOME`, watches `managedShellDirURL` here
    /// and watches target dotfiles non-recursively via VNODE `DispatchSourceFileSystemObject`.
    public static func configWatchRoots(for paths: AppPaths) -> [String] {
        var candidates = [
            paths.varHomebrewDirURL.path,
            paths.authoritativeBrewUserConfigDirURL.path,
            paths.vfoxConfigRootDirURL.path,
            paths.managedShellDirURL.path,
            paths.claudeDesktopConfigURL.deletingLastPathComponent().path,
        ]
        if !isZdotdirEqualToHome(paths) {
            candidates.append(paths.zdotdirURL.path)
        }
        return sanitizeWatchRoots(candidates, homePath: paths.homeDirectoryURL.path)
    }

    /// Returns non-TCC target dotfiles monitored via non-recursive VNODE sources when `$ZDOTDIR == $HOME`.
    public static func dotfileWatchPaths(for paths: AppPaths) -> [String] {
        guard isZdotdirEqualToHome(paths) else { return [] }
        return [paths.targetZshenvURL.path, paths.targetZprofileURL.path, paths.targetZshrcURL.path]
            .filter { !isForbiddenTCCPath($0, homePath: paths.homeDirectoryURL.path) }
    }

    /// Returns `true` when `path` is inside a TCC-protected user or cloud-drive directory.
    /// Checks raw standardized path first and canonical symlink-resolved path as defense in depth.
    public static func isForbiddenTCCPath(_ path: String, homePath: String) -> Bool {
        let rawHome = URL(fileURLWithPath: homePath).standardizedFileURL.path
        let rawTarget = URL(fileURLWithPath: path).standardizedFileURL.path
        if isInsideTCC(rawTarget, homePath: rawHome) { return true }
        return isInsideTCC(canonicalPath(path), homePath: canonicalPath(homePath))
    }

    // MARK: - VNODE Dotfile Watching

    private func startDotfileVnodeWatchersIfNeeded() {
        for path in Self.dotfileWatchPaths(for: paths) { installVnodeSource(for: path) }
    }

    private func installVnodeSource(for path: String) {
        guard
            let fd = try? FileDescriptor.open(
                FilePath(path), .readOnly,
                options: [FileDescriptor.OpenOptions(rawValue: Darwin.O_EVTONLY), .noFollow, .closeOnExec]
            )
        else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd.rawValue, eventMask: [.write, .delete, .rename, .attrib, .extend], queue: vnodeQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            let flags = source?.data ?? []
            let needsRearm = flags.contains(.delete) || flags.contains(.rename)
            Task { await self.handleVnodeEvent(path: path, needsRearm: needsRearm) }
        }
        source.setCancelHandler { try? fd.close() }
        let previous = handles.withLock { box -> (any DispatchSourceFileSystemObject)? in
            let old = box.vnodeSources[path]
            box.vnodeSources[path] = source
            return old
        }
        previous?.cancel()
        source.resume()
    }

    private func handleVnodeEvent(path: String, needsRearm: Bool) async {
        guard isStarted else { return }
        if needsRearm {
            let old = handles.withLock { $0.vnodeSources.removeValue(forKey: path) }
            old?.cancel()
            installVnodeSource(for: path)
        }
        pruneExpiredSuppressions()
        let canonical = Self.canonicalPath(path)
        guard !isSuppressed(canonical), !Self.isForbiddenTCCPath(path, homePath: paths.homeDirectoryURL.path) else {
            return
        }
        await eventBus.publish(.configChanged(paths: [canonical], timestamp: nowProvider()))
    }

    // MARK: - Internal Event Filtering & Dispatch

    private struct ConfigFilterRoots {
        let varHomebrew: String
        let brewUserConfig: String
        let vfoxConfig: String
        let managedShell: String
        let claudeConfig: String
        let zdotdir: String?
        let caches: String
        let logs: String

        init(paths: AppPaths) {
            self.varHomebrew = FileSystemWatcher.canonicalPath(paths.varHomebrewDirURL.path)
            self.brewUserConfig = FileSystemWatcher.canonicalPath(paths.authoritativeBrewUserConfigDirURL.path)
            self.vfoxConfig = FileSystemWatcher.canonicalPath(paths.vfoxConfigRootDirURL.path)
            self.managedShell = FileSystemWatcher.canonicalPath(paths.managedShellDirURL.path)
            self.claudeConfig = FileSystemWatcher.canonicalPath(
                paths.claudeDesktopConfigURL.deletingLastPathComponent().path
            )
            self.zdotdir =
                FileSystemWatcher.isZdotdirEqualToHome(paths)
                ? nil : FileSystemWatcher.canonicalPath(paths.zdotdirURL.path)
            self.caches = FileSystemWatcher.canonicalPath(paths.cachesDirURL.path)
            self.logs = FileSystemWatcher.canonicalPath(paths.logsDirURL.path)
        }
    }

    private func handleEvents(_ batch: [UnsafeDarwinBridge.FSEventRecord], isInventoryStream: Bool) async {
        pruneExpiredSuppressions()
        let roots = ConfigFilterRoots(paths: paths)
        let brewCellarRoot = Self.canonicalPath(paths.homebrewCellarURL.path)
        let brewCaskroomRoot = Self.canonicalPath(paths.homebrewCaskroomURL.path)
        let vfoxPluginRoot = Self.canonicalPath(paths.vfoxPluginsDirURL.path)
        let vfoxHomeCacheRoot = Self.canonicalPath(
            paths.vfoxPluginsDirURL.deletingLastPathComponent().appendingPathComponent("cache").path
        )
        let vfoxDefaultCacheRoot = Self.canonicalPath(paths.vfoxConfigRootDirURL.appendingPathComponent("cache").path)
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
            if !isInventoryStream && !Self.shouldAcceptConfigStreamPath(canonical, roots: roots) { continue }
            if event.mustScanSubDirs {
                needsFullReconcile = true
                continue
            }
            guard seen.insert(canonical).inserted else { continue }

            if Self.isWithin(canonical, root: brewCellarRoot)
                || Self.isWithin(canonical, root: brewCaskroomRoot)
                || Self.isWithin(canonical, root: systemAppsRoot)
                || Self.isWithin(canonical, root: userAppsRoot)
                || canonical == roots.varHomebrew
                || Self.isAllowedVarHomebrewSubpath(canonical, varHomebrewRoot: roots.varHomebrew)
            {
                brewPaths.append(canonical)
            } else if Self.isWithin(canonical, root: vfoxPluginRoot)
                || Self.isWithin(canonical, root: vfoxHomeCacheRoot)
                || Self.isWithin(canonical, root: vfoxDefaultCacheRoot)
            {
                vfoxPaths.append(canonical)
            } else {
                if Self.isWithin(canonical, root: roots.vfoxConfig) { vfoxPaths.append(canonical) }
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
            guard !raw.isEmpty,
                !isForbiddenTCCPath(raw, homePath: homePath),
                !isHomeOrFilesystemRoot(raw, homePath: homePath)
            else { continue }
            let canonical = canonicalPath(raw)
            guard !canonical.isEmpty,
                !isForbiddenTCCPath(canonical, homePath: homePath),
                !isHomeOrFilesystemRoot(canonical, homePath: homePath)
            else { continue }
            if seen.insert(canonical).inserted { result.append(canonical) }
        }
        return result
    }

    private static func isInsideTCC(_ target: String, homePath: String) -> Bool {
        for rel in forbiddenTCCRelativePaths {
            let blocked = homePath + "/" + rel
            if target == blocked || target.hasPrefix(blocked + "/") {
                return true
            }
        }
        return false
    }

    private static func isZdotdirEqualToHome(_ paths: AppPaths) -> Bool {
        let zdotRaw = paths.zdotdirURL.standardizedFileURL.path
        let homeRaw = paths.homeDirectoryURL.standardizedFileURL.path
        return zdotRaw == homeRaw || canonicalPath(zdotRaw) == canonicalPath(homeRaw)
    }

    private static func isHomeOrFilesystemRoot(_ path: String, homePath: String) -> Bool {
        let rawStd = URL(fileURLWithPath: path).standardizedFileURL.path
        let rawHomeStd = URL(fileURLWithPath: homePath).standardizedFileURL.path
        let canonTarget = canonicalPath(path)
        let canonHome = canonicalPath(homePath)
        return rawStd == "/" || canonTarget == "/" || rawStd == rawHomeStd || canonTarget == canonHome
    }

    private static func shouldAcceptConfigStreamPath(_ path: String, roots: ConfigFilterRoots) -> Bool {
        if isWithin(path, root: roots.caches) || isWithin(path, root: roots.logs) { return false }
        if isWithin(path, root: roots.varHomebrew) {
            return shouldAcceptVarHomebrewPath(path, varHomebrewRoot: roots.varHomebrew)
        }
        if isWithin(path, root: roots.vfoxConfig) {
            return !ignoredVfoxConfigSubdirs.contains { isWithin(path, root: roots.vfoxConfig + "/" + $0) }
        }
        if isWithin(path, root: roots.brewUserConfig) || isWithin(path, root: roots.managedShell)
            || isWithin(path, root: roots.claudeConfig)
        {
            return true
        }
        return roots.zdotdir.map { isWithin(path, root: $0) } ?? false
    }

    private static func shouldAcceptVarHomebrewPath(_ path: String, varHomebrewRoot: String) -> Bool {
        guard isWithin(path, root: varHomebrewRoot) else { return true }
        if path == varHomebrewRoot { return true }
        let suffix = String(path.dropFirst(varHomebrewRoot.count + 1))
        guard let firstComponent = suffix.split(separator: "/", maxSplits: 1).first else {
            return false
        }
        let topComponent = String(firstComponent)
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
