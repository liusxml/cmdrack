import AppKit
import Foundation
import Observation
import RackCore

extension OnboardingCoordinator {
    // MARK: - Stage 4: vfox Installation via Interactive PTY

    func installVfoxViaHomebrew() async {
        guard canStartMutation() else {
            let busyError = RackError.engineBusy(engine: "cmdrack", activeTask: "Managed data maintenance")
            stageErrorMessage = busyError.localizedDescription()
            errorCenter.present(busyError, context: "Onboarding vfox Install")
            return
        }

        isPerformingAction = true
        onMutationStateChanged(true)
        stageErrorMessage = nil
        stageNotice = nil
        defer {
            isPerformingAction = false
            onMutationStateChanged(false)
        }

        onExpandTerminalDrawer()
        do {
            let plan = try await brewService.plan(
                action: .install,
                kind: .formula,
                target: "vfox",
                bypassRuntimeGuardrail: true
            )
            let result = try await brewService.execute(
                plan: plan,
                interactiveRunner: interactiveRunner
            )
            if result.wasCancelled {
                stageNotice = String(
                    localized: "onboarding.vfox.cancelled",
                    defaultValue: "vfox installation was cancelled."
                )
                return
            }

            let vfoxResult = await environmentProbeService.probeVfox()
            if let current = probeReport {
                probeReport = EnvironmentProbeReport(
                    network: current.network,
                    xcodeCLT: current.xcodeCLT,
                    homebrew: current.homebrew,
                    vfox: vfoxResult
                )
            }
            if vfoxResult.isInstalled {
                stageNotice = String(
                    localized: "onboarding.vfox.installed",
                    defaultValue: "vfox installed and verified."
                )
            }
        } catch {
            stageErrorMessage = error.localizedDescription()
            errorCenter.present(error, context: "Onboarding vfox Install")
        }
    }

    // MARK: - Stage 5: Recommended Defaults & Zsh Managed Fence

    func applyShellAndRecommendedDefaults() async {
        guard canStartMutation() else {
            let busyError = RackError.engineBusy(engine: "cmdrack", activeTask: "Managed data maintenance")
            stageErrorMessage = busyError.localizedDescription()
            errorCenter.present(busyError, context: "Onboarding Zsh Setup")
            return
        }

        isPerformingAction = true
        onMutationStateChanged(true)
        stageErrorMessage = nil
        stageNotice = nil
        defer {
            isPerformingAction = false
            onMutationStateChanged(false)
        }

        do {
            if applyRecommendedEngineDefaults {
                if isHomebrewReady {
                    _ = try brewService.applyBrewEnvSettings(.recommendedDefaults)
                }
                if isVfoxReady {
                    try await vfoxService.setConfig(key: "path.mode", value: "baseline")
                    try await vfoxService.setConfig(key: "legacyVersionFile.enable", value: "true")
                    try await vfoxService.setConfig(key: "legacyVersionFile.strategy", value: "specified")
                }
            }

            if injectZshManagedFence {
                _ = try await shellConfigStore.syncManagedShellFromStateStore(
                    includeBrewShellenv: true,
                    includeVfoxActivate: true
                )
                _ = try await shellConfigStore.injectManagedFenceIntoZshrc(
                    allowSymlinkTargetWrite: allowSymlinkTargetWrite
                )
            }

            refreshShellSnapshot()
            if injectZshManagedFence, shellScanResult?.initOrderStatus == .outOfOrder {
                didApplyShellSetup = false
                let summary = shellScanResult?.diagnosticSummary ?? ""
                stageErrorMessage = String(
                    localized: "onboarding.shell.out_of_order_guidance",
                    defaultValue:
                        "Managed block added, but an earlier vfox activation outside CmdRack's block still runs before Homebrew shellenv (\(summary)). Move or remove that earlier vfox line and click Re-check, or uncheck Zsh fence injection to opt out."
                )
            } else {
                didApplyShellSetup = true
                stageNotice =
                    injectZshManagedFence
                    ? String(
                        localized: "onboarding.shell.applied",
                        defaultValue: "Shell initialization and recommended defaults applied safely."
                    )
                    : String(
                        localized: "onboarding.shell.applied_without_fence",
                        defaultValue: "Recommended settings applied (Zsh managed block skipped by choice)."
                    )
            }
        } catch {
            stageErrorMessage = error.localizedDescription()
            errorCenter.present(error, context: "Onboarding Zsh Setup")
        }
    }

    // MARK: - Private Helpers

    internal func loadProxySnapshot() async {
        guard let snapshot = try? await proxySyncService.readNativeSnapshot() else {
            return
        }
        proxyMode = snapshot.mode
        manualHTTPProxy = snapshot.brewEnvConfig.httpProxy ?? snapshot.effectiveConfig.httpProxy ?? ""
        manualHTTPSProxy = snapshot.brewEnvConfig.httpsProxy ?? snapshot.effectiveConfig.httpsProxy ?? ""
        if let noProxy = snapshot.brewEnvConfig.noProxy, !noProxy.isEmpty {
            manualNoProxy = noProxy
        }
        validateInlineProxyInput()
    }

    internal func refreshShellSnapshot() {
        shellScanResult = try? shellConfigStore.scanStartupChain()
        zshrcDiffPreview = try? shellConfigStore.previewManagedFenceInjection()
    }

    internal func recomputeInitialStage(from report: EnvironmentProbeReport) {
        if !report.network.isOnline {
            currentStage = .networkProbe
        } else if !report.xcodeCLT.isInstalled {
            currentStage = .xcodeCLT
        } else if !report.homebrew.isReady {
            currentStage = .homebrew
        } else if !report.vfox.isInstalled {
            currentStage = .vfox
        } else if !isShellReady {
            currentStage = .shellSetup
        } else {
            currentStage = .summary
        }
    }

    internal static func nonEmpty(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
