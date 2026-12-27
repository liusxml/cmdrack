import AppKit
import Foundation
import RackCore

/// Releases registered `NSWorkspace` notification tokens deterministically on `release()` or `deinit`.
final class WorkspaceObserverBag {
    private let center: NotificationCenter
    private var observers: [any NSObjectProtocol]

    init(center: NotificationCenter, observers: [any NSObjectProtocol]) {
        self.center = center
        self.observers = observers
    }

    func release() {
        guard !observers.isEmpty else { return }
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }

    deinit {
        release()
    }
}

extension AppShellState {
    // MARK: - Managed Data Cleanup & Container Rebuild

    func cleanManagedData(
        preserveBackups: Bool,
        removeShellFence: Bool,
        allowShellSymlinkTargetWrite: Bool,
        unregisterClaudeDesktop: Bool
    ) async throws(RackError) -> ManagedDataCleanupReport {
        guard !isCleaningManagedData, !isOnboardingMutating, !hasActiveWriteTask else {
            let busyTask =
                activeTask?.title ?? activePlanExecution?.currentStepDescription ?? "Onboarding or active task"
            throw .engineBusy(engine: "cmdrack", activeTask: busyTask)
        }

        isCleaningManagedData = true
        defer { isCleaningManagedData = false }

        stopListeners()
        workspaceStores.stopAll()
        terminalSessionManager.closeAllInteractiveTabs()
        quickLauncherController.hide()

        let shellStore = shellConfigStore
        let options = ManagedDataCleanupOptions(preserveBackups: preserveBackups)
        let removeFenceClosure: (@Sendable () async throws(RackError) -> Bool)? =
            removeShellFence
            ? { @Sendable () async throws(RackError) in
                let result = try await shellStore.removeManagedFenceFromZshrc(
                    allowSymlinkTargetWrite: allowShellSymlinkTargetWrite
                )
                return result.changed
            }
            : nil

        do {
            let report = try await environmentProbeService.cleanManagedData(
                databaseManager: databaseManager,
                options: options,
                removeShellFencedBlock: removeFenceClosure
            )
            if unregisterClaudeDesktop {
                _ = try aiClientConfigAdapter.unregisterClaudeDesktop()
            }
            await rebuildLiveServicesAfterCleanup()
            return report
        } catch {
            await rebuildLiveServicesAfterCleanup()
            throw error
        }
    }

    private func rebuildLiveServicesAfterCleanup() async {
        quickLauncherController.teardown()
        runtime = RackRuntimeContainer.build(paths: paths, logger: diagnosticsLogger, errorCenter: errorCenter)
        runtimeGeneration &+= 1
        wireCoordinatorCallbacks()
        loadPersistedPreferences()
        startEventListeners()
        await workspaceStores.resetAndRebind(to: self)
        refreshSidebarBadges()
        if !isPreviewMode {
            quickLauncherController.startMonitoringHotkey(enabled: isQuickLaunchEnabled)
        }
        if isUITestMode || isPreviewMode {
            let seededIndex = await quickLaunchEngine.currentIndex()
            quickLauncherController.updateIndex(seededIndex)
        } else {
            await quickLauncherController.refreshIndex(rescanApplications: true)
        }
        foregroundRefreshToken &+= 1
    }

    func wireCoordinatorCallbacks() {
        terminalRunner.onRequestDrawerExpandAndFocus = { [weak self] in
            guard let self else { return }
            self.terminalSessionManager.selectTab(id: TerminalSessionManager.taskTabID, focus: true)
            self.expandAndFocusTerminalDrawer()
        }

        onboardingCoordinator = OnboardingCoordinator(
            paths: paths,
            environmentProbeService: environmentProbeService,
            proxySyncService: proxySyncService,
            brewService: brewService,
            vfoxService: vfoxService,
            shellConfigStore: shellConfigStore,
            stateStore: stateStore,
            httpFetcher: httpFetcher,
            commandRunner: commandRunner,
            interactiveRunner: terminalRunner,
            errorCenter: errorCenter,
            logger: diagnosticsLogger,
            onComplete: { [weak self] in
                self?.isOnboardingPresented = false
            },
            onExpandTerminalDrawer: { [weak self] in
                self?.expandAndFocusTerminalDrawer()
            },
            canStartMutation: { [weak self] in
                guard let self else { return false }
                return !self.isCleaningManagedData && !self.isWorkflowRunning
            },
            onMutationStateChanged: { [weak self] active in
                self?.isOnboardingMutating = active
            }
        )
    }

    // MARK: - Persistence & Event Listeners

    func loadPersistedPreferences() {
        viewMode = (try? stateStore.uiViewMode()) ?? .recommended
        isQuickLaunchEnabled = (try? stateStore.isQuickLaunchEnabled()) ?? true
    }

    func loadPersistedShellUIState() {
        guard !isUITestMode, !isPreviewMode else { return }
        isRestoringShellState = true
        defer { isRestoringShellState = false }

        let defaults = UserDefaults.standard
        if let rawSection = defaults.string(forKey: ShellPersistenceKey.selectedSection),
            let restoredSection = SidebarSection(rawValue: rawSection)
        {
            selectedSection = restoredSection
        }
        if defaults.object(forKey: ShellPersistenceKey.brewInspectorPresented) != nil {
            isBrewInspectorPresented = defaults.bool(forKey: ShellPersistenceKey.brewInspectorPresented)
        }
        if defaults.object(forKey: ShellPersistenceKey.terminalDrawerHeight) != nil {
            let storedHeight = defaults.double(forKey: ShellPersistenceKey.terminalDrawerHeight)
            if storedHeight > 0 {
                terminalDrawerHeight = min(
                    max(storedHeight, Self.minTerminalDrawerHeight),
                    Self.maxTerminalDrawerHeight
                )
            }
        }
    }

    func persistShellUIStateIfAllowed(key: String, value: Any) {
        guard !isUITestMode, !isPreviewMode, !isRestoringShellState else { return }
        UserDefaults.standard.set(value, forKey: key)
    }

    func stopListeners() {
        eventBusTask?.cancel()
        eventBusTask = nil
        rackEventTask?.cancel()
        rackEventTask = nil
        caskSyncTask?.cancel()
        caskSyncTask = nil
        workspaceObserverBag?.release()
        workspaceObserverBag = nil
        let watcher = fileSystemWatcher
        Task { await watcher.stop() }
    }

    func startEventListeners() {
        stopListeners()

        let bus = eventBus
        eventBusTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleDomainEvent(event)
            }
        }
        rackEventTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribeRackEvents()
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleRackEvent(event)
            }
        }
        guard !isPreviewMode, !isUITestMode else { return }

        let watcher = fileSystemWatcher
        Task { await watcher.start() }

        let center = NSWorkspace.shared.notificationCenter
        let wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { _ in
            Task { await watcher.triggerWakeOrMountReconcile(reason: "did_wake") }
        }
        let mountObserver = center.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: nil
        ) { _ in
            Task { await watcher.triggerWakeOrMountReconcile(reason: "did_mount") }
        }
        let unmountObserver = center.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: nil
        ) { notification in
            let volumePath = (notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
            Task {
                await watcher.triggerWakeOrMountReconcile(
                    reason: "did_unmount", unmountedVolumePath: volumePath
                )
            }
        }
        workspaceObserverBag = WorkspaceObserverBag(
            center: center,
            observers: [wakeObserver, mountObserver, unmountObserver]
        )
    }

    func handleRackEvent(_ event: RackEvent) {
        switch event {
        case let .brewInventoryChanged(changedPaths, timestamp):
            lastExternalChangeTimestamp = timestamp
            workspaceStores.markInactiveStoresDirty(activeSection: selectedSection)
            refreshSidebarBadges()
            foregroundRefreshToken &+= 1
            diagnosticsLogger.info("Detected \(changedPaths.count) Homebrew inventory path change(s).")
            guard !isUITestMode else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.quickLauncherController.refreshIndex(rescanApplications: true)
                if !self.hasActiveWriteTask {
                    _ = try? await self.brewService.refreshInstalledInventory()
                }
            }
        case let .vfoxInventoryChanged(_, changedPaths, timestamp):
            lastExternalChangeTimestamp = timestamp
            workspaceStores.markInactiveStoresDirty(activeSection: selectedSection)
            refreshSidebarBadges()
            foregroundRefreshToken &+= 1
            diagnosticsLogger.info("Detected \(changedPaths.count) vfox inventory path change(s).")
        case let .configChanged(changedPaths, timestamp):
            lastExternalChangeTimestamp = timestamp
            workspaceStores.markInactiveStoresDirty(activeSection: selectedSection)
            refreshSidebarBadges()
            foregroundRefreshToken &+= 1
            diagnosticsLogger.info("Detected \(changedPaths.count) external config path change(s).")
        case let .wakeOrMountReconcile(reason, timestamp):
            lastExternalChangeTimestamp = timestamp
            workspaceStores.markInactiveStoresDirty(activeSection: selectedSection)
            refreshSidebarBadges()
            foregroundRefreshToken &+= 1
            diagnosticsLogger.info("Reconciling state after \(reason).")
            guard !isUITestMode else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.quickLauncherController.refreshIndex(rescanApplications: true)
            }
        case let .volumeDisconnected(unmountedPaths, _):
            diagnosticsLogger.info("Volume disconnected: \(unmountedPaths.joined(separator: ", ")).")
            workspaceStores.markInactiveStoresDirty(activeSection: selectedSection)
            workspaceStores.markVfoxDirty()
            refreshSidebarBadges()
            foregroundRefreshToken &+= 1
        }
    }

    func handleDomainEvent(_ event: RackDomainEvent) {
        switch event {
        case let .activeTaskChanged(snapshot):
            activeTask = snapshot
            if snapshot?.requiresElevation == true {
                expandAndFocusTerminalDrawer()
            }
        case let .networkStatusChanged(online, _):
            isOnline = online
            refreshSidebarBadges()
        case let .preferencesChanged(mode, _):
            viewMode = mode
        case let .caskInventoryChanged(payload):
            refreshSidebarBadges()
            let previousSync = caskSyncTask
            let engine = quickLaunchEngine
            caskSyncTask = Task { @MainActor [weak self] in
                await previousSync?.value
                guard !Task.isCancelled, let self else { return }
                _ = try? await engine.handleCaskInventoryChanged(payload, syncShellConfig: true)
                guard !Task.isCancelled else { return }
                await self.quickLauncherController.refreshIndex(rescanApplications: false)
            }
        case .brewInventoryChanged, .vfoxInventoryChanged, .catalogUpdated,
            .diagnosticsUpdated, .shellConfigChanged:
            refreshSidebarBadges()
        case .proxyConfigChanged:
            break
        }
    }
}
