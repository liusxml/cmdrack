import Foundation
import Observation
import RackCore

extension OverviewStore {
    // MARK: - Offline UI Test & Preview Fixtures

    internal func seedOfflineFixtureState(from appState: AppShellState) {
        let now = Date()
        probeReport = EnvironmentProbeReport(
            network: NetworkProbeResult(
                probeURL: EnvironmentProbeService.defaultNetworkProbeURL,
                isOnline: appState.isOnline,
                statusCode: appState.isOnline ? 200 : nil,
                latencyMS: 42,
                errorDetail: nil,
                probedAt: now
            ),
            xcodeCLT: XcodeCLTProbeResult(
                isInstalled: true,
                developerDirectory: "/Library/Developer/CommandLineTools",
                clangVersion: "Apple clang version 17.0.0",
                gitVersion: "git version 2.48.1"
            ),
            homebrew: HomebrewProbeResult(
                status: .ready,
                executablePath: appState.paths.homebrewExecutableURL.path,
                prefixPath: appState.paths.homebrewPrefixURL.path,
                version: "7.0.21",
                isPrefixWritable: true
            ),
            vfox: VfoxProbeResult(
                isInstalled: true,
                executablePath: appState.paths.vfoxExecutableURL.path,
                version: "1.1.1"
            ),
            probedAt: now
        )

        if vulnsReport == nil {
            vulnsReport = BrewVulnsReport(
                findings: [],
                checked: installedFormulaCount,
                complete: true,
                updatedAt: now
            )
            vulnsUpdatedAt = now
        }
        if brewDoctorReport == nil {
            brewDoctorReport = BrewDoctorReport(ok: true, tier: 1, findings: [], updatedAt: now)
            brewDoctorUpdatedAt = now
        }
        if vfoxDoctorReport == nil {
            vfoxDoctorReport = VfoxDoctorReport(ok: true, findings: [], updatedAt: now)
            vfoxDoctorUpdatedAt = now
        }
        if syncStates.isEmpty {
            syncStates = [
                SyncStateRecord(
                    source: .brewFormula,
                    endpointURL: "\(BrewService.defaultAPIDomain)/formula.json",
                    lastOKAt: now,
                    durationMS: 320,
                    recordCount: catalogFormulaCount
                ),
                SyncStateRecord(
                    source: .brewCask,
                    endpointURL: "\(BrewService.defaultAPIDomain)/cask.json",
                    lastOKAt: now,
                    durationMS: 280,
                    recordCount: catalogCaskCount
                ),
                SyncStateRecord(
                    source: .brewInstalled,
                    endpointURL: appState.paths.homebrewExecutableURL.path,
                    lastOKAt: now,
                    durationMS: 806,
                    recordCount: installedFormulaCount + installedCaskCount
                ),
                SyncStateRecord(
                    source: .vfoxRegistry,
                    endpointURL: "\(VfoxService.defaultRegistryAddress)/index.json",
                    lastOKAt: now,
                    durationMS: 145,
                    recordCount: vfoxPluginCount
                ),
            ]
        }
    }
}
