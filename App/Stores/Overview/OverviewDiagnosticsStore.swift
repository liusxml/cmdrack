import Foundation
import Observation
import RackCore

extension OverviewStore {
    // MARK: - Explicit Diagnostic & Sync Actions

    func runVulnerabilityScan() async {
        guard let appState, !isRunningVulns else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            vulnsUpdatedAt = Date()
            return
        }

        let generation = cleanupGeneration
        isRunningVulns = true
        recoverableErrorMessage = nil
        osvDegradedMessage = nil
        defer {
            if generation == cleanupGeneration {
                isRunningVulns = false
            }
        }

        do {
            let report = try await appState.brewService.vulnsSummary()
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            vulnsReport = report
            vulnsUpdatedAt = report.updatedAt
        } catch {
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Homebrew Vulnerability Scan",
                retryAction: { [weak self] in
                    await self?.runVulnerabilityScan()
                }
            )
        }

        await runDualLayerOSVScan(from: appState, generation: generation)
        guard !Task.isCancelled, generation == cleanupGeneration else { return }
        publishSidebarBadges(to: appState)
    }

    private func runDualLayerOSVScan(from appState: AppShellState, generation: UInt64) async {
        let osvClient = BrewOSVBatchClient(
            httpFetcher: appState.httpFetcher, osvCacheRepo: appState.catalogStore.osvCache
        )
        let dualEngine = BrewOSVSecurityEngine(
            paths: appState.paths, catalogStore: appState.catalogStore, osvClient: osvClient
        )
        let proxy = try? appState.proxySyncService.currentEffectiveProxyConfig()
        do {
            let report = try await dualEngine.scanInstalledFormulae(proxyConfig: proxy)
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            osvScanReport = report
            osvDegradedMessage = nil
        } catch {
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            let localEngine = BrewOSVSecurityEngine(paths: appState.paths, catalogStore: appState.catalogStore)
            osvScanReport = try? await localEngine.scanInstalledFormulae()
            osvDegradedMessage = String(
                localized: "overview.vulns.osv_offline_degraded",
                defaultValue: "OSV network check unavailable — showing local Homebrew advisory matches.",
                table: "CoreViews"
            )
        }
    }

    func runDoctorDiagnostics() async {
        guard let appState, !isRunningDoctor else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            let now = Date()
            brewDoctorUpdatedAt = now
            vfoxDoctorUpdatedAt = now
            scanShellChain(from: appState)
            return
        }

        let generation = cleanupGeneration
        isRunningDoctor = true
        recoverableErrorMessage = nil
        defer {
            if generation == cleanupGeneration {
                isRunningDoctor = false
            }
        }

        scanShellChain(from: appState)

        let brewReady = probeReport?.homebrew.isInstalled ?? true
        let vfoxReady = probeReport?.vfox.isInstalled ?? true

        if brewReady {
            do {
                let report = try await appState.brewService.doctorReport()
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                brewDoctorReport = report
                brewDoctorUpdatedAt = report.updatedAt
            } catch {
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
                appState.errorCenter.present(error, context: "brew doctor")
            }
        }

        if vfoxReady {
            do {
                let report = try await appState.vfoxService.doctorReport()
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                vfoxDoctorReport = report
                vfoxDoctorUpdatedAt = report.updatedAt
            } catch {
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
                appState.errorCenter.present(error, context: "vfox doctor")
            }
        }
        guard !Task.isCancelled, generation == cleanupGeneration else { return }
        publishSidebarBadges(to: appState)
    }

    func adoptVfoxDoctorReceipts() async {
        guard let appState, !isAdoptingVfoxReceipts else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            appState.errorCenter.present(
                .engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask),
                context: "Adopt Existing vfox Receipts"
            )
            return
        }

        if appState.isUITestMode || appState.isPreviewMode {
            let now = Date()
            vfoxDoctorReport = VfoxDoctorReport(ok: true, findings: [], updatedAt: now)
            vfoxDoctorUpdatedAt = now
            publishSidebarBadges(to: appState)
            return
        }

        let generation = cleanupGeneration
        isAdoptingVfoxReceipts = true
        recoverableErrorMessage = nil
        defer {
            if generation == cleanupGeneration {
                isAdoptingVfoxReceipts = false
            }
        }

        do {
            let updatedReport = try await appState.vfoxService.adoptDoctorReceipts()
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            vfoxDoctorReport = updatedReport
            vfoxDoctorUpdatedAt = updatedReport.updatedAt
            publishSidebarBadges(to: appState)
        } catch {
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            loadCachedSnapshots(from: appState)
            publishSidebarBadges(to: appState)
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(error, context: "Adopt Existing vfox Receipts")
        }
    }

    func syncAllCatalogs() async {
        guard let appState, !isSyncingCatalogs else { return }

        if appState.isUITestMode || appState.isPreviewMode {
            lastUpdatedAt = Date()
            return
        }

        let generation = cleanupGeneration
        isSyncingCatalogs = true
        recoverableErrorMessage = nil
        defer {
            if generation == cleanupGeneration {
                isSyncingCatalogs = false
            }
        }

        do {
            _ = try await appState.brewService.syncCatalog(force: true)
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            if probeReport?.homebrew.isReady == true {
                _ = try? await appState.brewService.refreshInstalledInventory()
                guard !Task.isCancelled, generation == cleanupGeneration else { return }
                outdatedSummary = nil
            }
            _ = try? await appState.vfoxService.syncPluginCatalog()
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            loadCachedSnapshots(from: appState)
            lastUpdatedAt = Date()
            publishSidebarBadges(to: appState)
        } catch {
            guard !Task.isCancelled, generation == cleanupGeneration else { return }
            recoverableErrorMessage = CredentialRedactor.redact(error.localizedDescription())
            appState.errorCenter.present(
                error,
                context: "Sync Local Catalogs",
                retryAction: { [weak self] in
                    await self?.syncAllCatalogs()
                }
            )
        }
    }

    func syncState(for source: SyncSource) -> SyncStateRecord? {
        syncStatesBySource[source]
    }

    func sanitizedSyncError(for source: SyncSource) -> String? {
        sanitizedSyncErrorsBySource[source]
    }

    // MARK: - Derived Diagnostic Row Caching

    internal func recomputeVulnFindingItems() {
        guard let report = vulnsReport else {
            fixableHighVulnItems = []
            return
        }
        var items: [OverviewVulnFindingItem] = []
        for (index, finding) in report.findings.enumerated() {
            let highEntries = finding.vulnerabilities.filter { $0.isHighOrCritical && $0.hasFixAvailable }
            guard let first = highEntries.first else { continue }
            let label = first.aliases.first ?? first.id
            let fix = first.fixedVersions.first ?? ""
            let summary = fix.isEmpty ? "\(label) (\(first.severity))" : "\(label) → \(fix)"
            items.append(
                OverviewVulnFindingItem(
                    id: "\(finding.formula):\(finding.version):\(first.id)#\(index)",
                    formula: finding.formula,
                    version: finding.version,
                    advisorySummary: summary
                )
            )
            if items.count == 5 {
                break
            }
        }
        fixableHighVulnItems = items
    }

    internal func recomputeOSVFindingItems() {
        guard let report = osvScanReport else {
            osvFindingItems = []
            return
        }
        let ranked = report.findings.filter { $0.status == .affected || $0.status == .unverifiedCommitRange }
            .sorted { lhs, rhs in
                if lhs.status != rhs.status { return lhs.status == .affected }
                return lhs.formulaToken.localizedCaseInsensitiveCompare(rhs.formulaToken) == .orderedAscending
            }
        osvFindingItems = ranked.prefix(8).enumerated().map { index, finding in
            let label = finding.identifiers.first ?? finding.vulnID
            let summary =
                if let fixedIn = finding.fixedIn, !fixedIn.isEmpty {
                    "\(label) → \(fixedIn)"
                } else if let severity = finding.severity, !severity.isEmpty {
                    "\(label) (\(severity))"
                } else {
                    label
                }
            return OverviewOSVFindingItem(
                id: "\(finding.source.rawValue):\(finding.formulaToken):\(finding.vulnID)#\(index)",
                formula: finding.formulaToken,
                version: finding.installedVersion,
                source: finding.source,
                status: finding.status,
                advisorySummary: summary
            )
        }
    }

    internal func recomputeBrewDoctorFindingItems() {
        guard let report = brewDoctorReport else {
            brewDoctorFindingItems = []
            return
        }
        brewDoctorFindingItems = report.findings.prefix(4).enumerated().map { index, finding in
            let command = finding.remediation?.commands.first.flatMap { cmd -> String? in
                guard !cmd.isEmpty else { return nil }
                return CredentialRedactor.redact(cmd)
            }
            return OverviewBrewDoctorFindingItem(
                id: "brew-doctor-\(index)",
                sanitizedText: CredentialRedactor.sanitizeUntrustedText(finding.text, maxLength: 220),
                redactedCommand: command
            )
        }
    }

    internal func recomputeVfoxDoctorFindingItems() {
        guard let report = vfoxDoctorReport else {
            vfoxDoctorFindingItems = []
            return
        }
        vfoxDoctorFindingItems = report.findings.prefix(4).enumerated().map { index, finding in
            OverviewVfoxDoctorFindingItem(
                id: "\(finding.id)#\(index)",
                severityLabel: finding.severity.uppercased(),
                sanitizedMessage: CredentialRedactor.sanitizeUntrustedText(finding.message, maxLength: 200)
            )
        }
    }

    internal func recomputeShellConflictItems() {
        guard let scan = shellScan else {
            shellConflictItems = []
            return
        }
        shellConflictItems = scan.conflicts.prefix(4).enumerated().map { index, conflict in
            OverviewShellConflictItem(
                id: "\(conflict.fileRole.rawValue):\(conflict.lineNumber):\(conflict.manager)#\(index)",
                manager: conflict.manager,
                filename: conflict.fileRole.filename,
                lineNumber: conflict.lineNumber
            )
        }
    }

    // MARK: - Event Bus Subscription

    internal func subscribeToEventBus(appState: AppShellState) {
        eventTask?.cancel()
        let bus = appState.eventBus
        eventTask = Task { @MainActor [weak self] in
            let stream = await bus.subscribe()
            for await event in stream {
                guard !Task.isCancelled, let self, let currentAppState = self.appState else { break }
                let isActive = currentAppState.selectedSection == .overview
                switch event {
                case .brewInventoryChanged, .caskInventoryChanged:
                    self.outdatedSummary = nil
                    if isActive {
                        self.loadCachedSnapshots(from: currentAppState)
                        self.lastUpdatedAt = Date()
                        self.publishSidebarBadges(to: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case .vfoxInventoryChanged, .catalogUpdated, .diagnosticsUpdated:
                    if isActive {
                        self.loadCachedSnapshots(from: currentAppState)
                        self.lastUpdatedAt = Date()
                        self.publishSidebarBadges(to: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case .shellConfigChanged:
                    if isActive {
                        self.scanShellChain(from: currentAppState)
                        self.lastUpdatedAt = Date()
                        self.publishSidebarBadges(to: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case .proxyConfigChanged:
                    if isActive {
                        self.loadProxySummary(from: currentAppState)
                    } else {
                        self.needsRefresh = true
                    }
                case let .networkStatusChanged(isOnline, timestamp):
                    if let existing = self.probeReport {
                        self.probeReport = EnvironmentProbeReport(
                            network: NetworkProbeResult(
                                probeURL: existing.network.probeURL,
                                isOnline: isOnline,
                                statusCode: isOnline ? existing.network.statusCode : nil,
                                latencyMS: existing.network.latencyMS,
                                errorDetail: isOnline ? nil : existing.network.errorDetail,
                                probedAt: timestamp
                            ),
                            xcodeCLT: existing.xcodeCLT,
                            homebrew: existing.homebrew,
                            vfox: existing.vfox,
                            probedAt: existing.probedAt
                        )
                        self.publishSidebarBadges(to: currentAppState)
                    }
                case .preferencesChanged, .activeTaskChanged:
                    break
                }
            }
        }
    }

}
