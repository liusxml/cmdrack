import Foundation
import RackCore

extension VfoxMigrationSheetStore {
    func runMigrationPreflight(recentProjects: [RecentProjectRecord], appState: AppShellState) async {
        guard !isWorking else { return }
        errorMessage = nil
        statusMessage = nil
        migrationPreflight = nil
        let trimmedDest = destinationPathText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedDest.isEmpty else {
            errorMessage = String(
                localized: "vfox.adv.migrate.missing_dest",
                defaultValue: "Choose a destination directory before running migration preflight.",
                table: "VfoxWorkbench"
            )
            return
        }
        isWorking = true
        defer { isWorking = false }
        let paths = appState.paths
        let projectPaths = recentProjects.map(\.path)
        let outcome = await Task.detached(priority: .userInitiated) {
            () -> Result<VfoxSDKMigrationPreflight, RackError> in
            let configured = VfoxDiskInventoryScanner(paths: paths).readConfiguredSDKPath()
            let sourceURL =
                if let configured {
                    AppPaths.expandTilde(configured, homeDirectoryURL: paths.homeDirectoryURL)
                } else {
                    paths.vfoxPluginsDirURL
                        .deletingLastPathComponent()
                        .appendingPathComponent("cache", isDirectory: true)
                }
            let destURL = AppPaths.expandTilde(trimmedDest, homeDirectoryURL: paths.homeDirectoryURL)
            do throws(RackError) {
                let result = try VfoxAdvancedWorkflows(paths: paths).preflightMigrateSDKPath(
                    sourceDir: sourceURL,
                    destinationDir: destURL,
                    recentProjects: projectPaths
                )
                return .success(result)
            } catch {
                return .failure(error)
            }
        }.value
        switch outcome {
        case let .success(preflight):
            migrationPreflight = preflight
        case let .failure(error):
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    func migrationCommand(for preflight: VfoxSDKMigrationPreflight) -> String? {
        guard let src = Self.shellSingleQuoted(preflight.sourcePath + "/"),
            let dstSlash = Self.shellSingleQuoted(preflight.destinationPath + "/"),
            let dst = Self.shellSingleQuoted(preflight.destinationPath)
        else { return nil }
        return "rsync -aH --progress \(src) \(dstSlash) && vfox config storage.sdkPath \(dst)"
    }

    func copyMigrationCommand(for preflight: VfoxSDKMigrationPreflight) {
        guard let cmd = migrationCommand(for: preflight) else { return }
        RackPasteboard.copy(cmd)
        statusMessage = String(
            localized: "vfox.adv.migrate.copied",
            defaultValue: "Copied SDK cache migration command.",
            table: "VfoxWorkbench"
        )
    }

    func applyMigratedSDKPath(appState: AppShellState) async {
        guard !isWorking, let preflight = migrationPreflight, preflight.hasSufficientSpace else { return }
        guard !appState.hasActiveWriteTask else {
            let busyTask =
                appState.activeTask?.title ?? appState.activePlanExecution?.currentStepDescription ?? "Active task"
            errorMessage = RackError.engineBusy(engine: EngineKind.vfox.rawValue, activeTask: busyTask)
                .localizedDescription()
            return
        }
        errorMessage = nil
        statusMessage = nil
        if appState.isPreviewMode || appState.isUITestMode {
            statusMessage = String(
                localized: "vfox.adv.migrate.applied",
                defaultValue: "Updated storage.sdkPath to the selected destination.",
                table: "VfoxWorkbench"
            )
            return
        }
        isWorking = true
        defer { isWorking = false }
        do {
            try await appState.vfoxService.setConfig(key: "storage.sdkPath", value: preflight.destinationPath)
            statusMessage = String(
                localized: "vfox.adv.migrate.applied",
                defaultValue: "Updated storage.sdkPath to the selected destination.",
                table: "VfoxWorkbench"
            )
        } catch {
            errorMessage = CredentialRedactor.redact(error.localizedDescription)
        }
    }

    private static func shellSingleQuoted(_ value: String) -> String? {
        guard !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else { return nil }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
