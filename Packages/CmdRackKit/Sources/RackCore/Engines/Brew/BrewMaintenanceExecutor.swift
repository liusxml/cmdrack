import Foundation

extension BrewService {

    public func previewMaintenance(scrub: Bool = false) async throws(RackError) -> BrewMaintenancePreview {
        var cleanupArgs = ["cleanup", "-n"]
        if scrub {
            cleanupArgs.append("-s")
        }
        let cleanupOut = try await runBrewCommand(
            arguments: cleanupArgs,
            extraEnvironment: ["HOMEBREW_NO_AUTOREMOVE": "1"]
        )
        let cleanupText = Self.combineDryRunText(stdout: cleanupOut.stdoutString, stderr: cleanupOut.stderrString)
        let cleanupEntries = Self.parseCleanupDryRunEntries(from: cleanupText)

        let autoremoveOut = try await runBrewCommand(arguments: ["autoremove", "-n"])
        let autoremoveText = Self.combineDryRunText(
            stdout: autoremoveOut.stdoutString,
            stderr: autoremoveOut.stderrString
        )
        let autoremovePackages = Self.parseAutoremoveDryRunPackages(from: autoremoveText)

        return BrewMaintenancePreview(
            cleanupOutput: cleanupText,
            cleanupEntries: cleanupEntries,
            autoremoveOutput: autoremoveText,
            autoremovePackages: autoremovePackages,
            scrubEnabled: scrub,
            previewedAt: nowProvider()
        )
    }

    /// Executes selected Homebrew maintenance operations (`brew autoremove` and/or `brew cleanup [-s]`)
    /// serially under `EngineCoordinator.runExclusive(engine: .brew)`.
    ///
    /// Sets `HOMEBREW_NO_AUTOREMOVE=1` when running `brew cleanup` so unselected autoremove never runs
    /// implicitly, reconciles local inventory on interrupted autoremove, and reports refresh failures separately.
    @discardableResult
    public func runMaintenance(
        cleanup: Bool,
        autoremove: Bool,
        scrub: Bool = false,
        interactiveRunner: (any InteractiveCommandRunning)? = nil,
        onInteractiveEvent: (@Sendable (InteractiveCommandEvent) async -> Void)? = nil
    ) async throws(RackError) -> BrewMaintenanceResult {
        guard cleanup || autoremove else {
            return BrewMaintenanceResult(ranCleanup: false, ranAutoremove: false)
        }

        let clock = ContinuousClock()
        let startedAt = clock.now
        let titleParts = [autoremove ? "autoremove" : nil, cleanup ? "cleanup" : nil].compactMap { $0 }
        let taskTitle = "brew " + titleParts.joined(separator: " & ")

        return try await engineCoordinator.runExclusive(
            engine: .brew,
            title: taskTitle,
            target: nil
        ) { _ throws(RackError) in
            var env = try self.runtimeProxyEnvironment()
            env["HOMEBREW_NO_ASK"] = "1"

            var autoremoveText = ""
            var cleanupText = ""
            var didAutoremove = false
            var didCleanup = false
            var inventoryRefreshSucceeded = true
            var inventoryRefreshError: RackError?

            if autoremove {
                if let interactiveRunner {
                    let spec = InteractiveCommandSpec(
                        engine: .brew,
                        taskTitle: "brew autoremove",
                        executablePath: self.paths.homebrewExecutableURL.path,
                        arguments: ["autoremove"],
                        environmentAdditions: env,
                        environmentRemovals: self.proxyEnvironmentRemovals,
                        workingDirectory: self.paths.homeDirectoryURL.path,
                        requiresElevationHint: false
                    )
                    let result = try await interactiveRunner.run(spec, onEvent: onInteractiveEvent)
                    if result.wasCancelled {
                        _ = try? await self.refreshInstalledInventory()
                        return BrewMaintenanceResult(
                            ranCleanup: false,
                            ranAutoremove: false,
                            wasCancelled: true,
                            durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now))
                        )
                    }
                    if result.exitCode != 0 {
                        _ = try? await self.refreshInstalledInventory()
                        throw .commandFailed(
                            command: "brew autoremove",
                            exitCode: result.exitCode,
                            stderrSummary: "Interactive brew autoremove exited with status \(result.exitCode)."
                        )
                    }
                } else {
                    do throws(RackError) {
                        let out = try await self.runBrewCommand(
                            arguments: ["autoremove"],
                            extraEnvironment: env,
                            timeout: Self.mutationCommandTimeout
                        )
                        autoremoveText = Self.combineDryRunText(stdout: out.stdoutString, stderr: out.stderrString)
                    } catch {
                        _ = try? await self.refreshInstalledInventory()
                        throw error
                    }
                }
                didAutoremove = true
                do throws(RackError) {
                    _ = try await self.refreshInstalledInventory()
                } catch {
                    inventoryRefreshSucceeded = false
                    inventoryRefreshError = error
                }
            }

            if cleanup {
                var cleanupArgs = ["cleanup"]
                if scrub {
                    cleanupArgs.append("-s")
                }
                var cleanupEnv = env
                cleanupEnv["HOMEBREW_NO_AUTOREMOVE"] = "1"
                if let interactiveRunner {
                    let spec = InteractiveCommandSpec(
                        engine: .brew,
                        taskTitle: "brew \(cleanupArgs.joined(separator: " "))",
                        executablePath: self.paths.homebrewExecutableURL.path,
                        arguments: cleanupArgs,
                        environmentAdditions: cleanupEnv,
                        environmentRemovals: self.proxyEnvironmentRemovals,
                        workingDirectory: self.paths.homeDirectoryURL.path,
                        requiresElevationHint: false
                    )
                    let result = try await interactiveRunner.run(spec, onEvent: onInteractiveEvent)
                    if result.wasCancelled {
                        return BrewMaintenanceResult(
                            ranCleanup: false,
                            ranAutoremove: didAutoremove,
                            autoremoveOutput: autoremoveText,
                            wasCancelled: true,
                            durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now)),
                            inventoryRefreshSucceeded: inventoryRefreshSucceeded,
                            inventoryRefreshError: inventoryRefreshError
                        )
                    }
                    if result.exitCode != 0 {
                        throw .commandFailed(
                            command: "brew \(cleanupArgs.joined(separator: " "))",
                            exitCode: result.exitCode,
                            stderrSummary: "Interactive brew cleanup exited with status \(result.exitCode)."
                        )
                    }
                } else {
                    let out = try await self.runBrewCommand(
                        arguments: cleanupArgs,
                        extraEnvironment: cleanupEnv,
                        timeout: Self.mutationCommandTimeout
                    )
                    cleanupText = Self.combineDryRunText(stdout: out.stdoutString, stderr: out.stderrString)
                }
                didCleanup = true
            }

            return BrewMaintenanceResult(
                ranCleanup: didCleanup,
                ranAutoremove: didAutoremove,
                cleanupOutput: cleanupText,
                autoremoveOutput: autoremoveText,
                wasCancelled: false,
                durationMS: Self.milliseconds(from: startedAt.duration(to: clock.now)),
                inventoryRefreshSucceeded: inventoryRefreshSucceeded,
                inventoryRefreshError: inventoryRefreshError
            )
        }
    }

    internal func buildReinstallPreview(kind: PackageKind, target: String) async -> String {
        var lines: [String] = [
            "Note: `brew reinstall` does not provide a `--dry-run` mode.",
            "Non-mutating summary generated from package metadata (no changes have been made):",
            "Command: brew reinstall \(kind == .cask ? "--cask" : "--formula") \(target)",
        ]
        await appendMetadataPreviewLines(to: &lines, kind: kind, target: target)
        return lines.joined(separator: "\n")
    }

    internal func appendMetadataPreviewLines(
        to lines: inout [String],
        kind: PackageKind,
        target: String
    ) async {
        if let liveDetail = try? await detail(token: target, kind: kind) {
            if !liveDetail.installedVersions.isEmpty {
                lines.append("Installed version(s): \(liveDetail.installedVersions.joined(separator: ", "))")
            }
            if !liveDetail.appPaths.isEmpty {
                lines.append("App bundle(s): \(liveDetail.appPaths.joined(separator: ", "))")
            }
            lines.append("Tap: \(liveDetail.tap)")
        } else if let cached = try? catalogStore.installedRecord(kind: kind, token: target) {
            lines.append("Installed version(s): \(cached.installedVersion)")
            if !cached.appPaths.isEmpty {
                lines.append("App bundle(s): \(cached.appPaths.joined(separator: ", "))")
            }
            lines.append("Tap: \(cached.tap)")
        }
    }

    /// Stage 2: executes a planned Homebrew mutation serially via `EngineCoordinator.runExclusive(engine: .brew)`,
    /// injecting `HOMEBREW_NO_ASK=1` and runtime proxy environment from `ProxySyncService`, routing
    /// elevation-required operations to `interactiveRunner` (or throwing `RackError.sudoRequired`),

}
