import Foundation

extension VfoxService {

    // MARK: - Local SDK Matrix & Diagnostics

    /// Runs `vfox current --json` after verifying all installed plugins' `tree_sha256` provenance.
    public func currentSDKs(workingDirectory: String? = nil) async throws(RackError) -> [VfoxCurrentSDK] {
        try provenanceVerifier.verifyAllInstalledPlugins()
        let output = try await runVfoxCommand(
            arguments: ["current", "--json"],
            workingDirectory: workingDirectory
        )
        let dto = try Self.decodeJSON(VfoxCurrentWireDTO.self, from: output.stdout, source: "vfox current --json")
        return dto.sdks
    }

    /// Runs `vfox info --json <plugin>` after verifying `plugin`'s `tree_sha256` provenance.
    public func pluginInfo(for plugin: String) async throws(RackError) -> VfoxPluginInfo {
        try Self.validateIdentifier(plugin, label: "plugin")
        try provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)
        let output = try await runVfoxCommand(arguments: ["info", "--json", plugin])
        return try Self.decodeJSON(VfoxPluginInfo.self, from: output.stdout, source: "vfox info --json")
    }

    /// Runs `vfox doctor --json` (`acceptedExitCodes = [0, 1]`) after verifying all installed plugins,
    /// persists the `DiagnosticSnapshot`, and publishes `.diagnosticsUpdated(source: .vfoxDoctor, ...)`.
    @discardableResult
    public func doctorReport() async throws(RackError) -> VfoxDoctorReport {
        try provenanceVerifier.verifyAllInstalledPlugins()
        let output = try await runVfoxCommand(
            arguments: ["doctor", "--json"],
            acceptedExitCodes: [0, 1]
        )
        if output.exitCode == 1 && output.stdout.isEmpty {
            throw .commandFailed(
                command: "vfox doctor --json",
                exitCode: output.exitCode,
                stderrSummary: Self.redactedStderrSummary(from: output)
            )
        }

        let dto = try Self.decodeJSON(VfoxDoctorWireDTO.self, from: output.stdout, source: "vfox doctor --json")
        let now = nowProvider()
        let report = VfoxDoctorReport(
            ok: output.exitCode == 0 && dto.ok,
            findings: dto.findings,
            updatedAt: now
        )
        let payloadJSON = try Self.encodeJSONString(report, source: "VfoxDoctorReport")
        try catalogStore.upsertDiagnosticSnapshot(
            DiagnosticSnapshot(
                source: .vfoxDoctor,
                payloadJSON: payloadJSON,
                ok: report.ok,
                updatedAt: now
            )
        )
        await eventBus.publish(.diagnosticsUpdated(source: .vfoxDoctor, ok: report.ok, timestamp: now))
        return report
    }

    /// Aggregates the local SDK matrix from `vfox current --json`, installed plugin directories,
    /// filesystem SDK directory scan (`storage.sdkPath` / `$VFOX_HOME/cache` / `$HOME/.vfox/cache`),
    /// and ANSI-stripped `vfox ls` fallback.
    public func localSDKMatrix(
        workingDirectory: String? = nil,
        configuredSDKPath: String? = nil
    ) async throws(RackError) -> [VfoxLocalSDKEntry] {
        let currentList = (try? await currentSDKs(workingDirectory: workingDirectory)) ?? []
        let currentByPlugin = Dictionary(uniqueKeysWithValues: currentList.map { ($0.sdk, $0) })

        let installedDirs = discoverInstalledPluginDirectories()
        let resolvedSDKPath: String? =
            if let configuredSDKPath {
                configuredSDKPath
            } else {
                (try? await readConfig())?.sdkPath
            }
        var versionsByPlugin = scanInstalledSDKVersionsOnDisk(configuredSDKPath: resolvedSDKPath)

        // Fallback / supplement with ANSI-stripped `vfox ls` when disk scan is empty or missing plugins.
        let needsListFallback =
            versionsByPlugin.isEmpty
            || currentList.contains { $0.installed && (versionsByPlugin[$0.sdk]?.isEmpty ?? true) }
        if needsListFallback, (try? provenanceVerifier.verifyAllInstalledPlugins()) != nil {
            if let lsOutput = try? await runVfoxCommand(arguments: ["ls"], acceptedExitCodes: [0, 1]),
                lsOutput.exitCode == 0
            {
                let parsed = Self.parseVfoxListOutput(lsOutput.stdoutString)
                for (plugin, versions) in parsed {
                    let merged = Self.mergeUniqueOrdered(versionsByPlugin[plugin] ?? [], versions)
                    versionsByPlugin[plugin] = merged
                }
            }
        }

        var customPlugins = customSourceRegistry.allCustomPlugins()
        if let records = try? provenanceVerifier.store.allRecords() {
            customPlugins.formUnion(records.filter { $0.sourceKind == .custom }.map(\.pluginName))
        }
        var allPlugins = Set(installedDirs.keys)
        allPlugins.formUnion(currentByPlugin.keys)
        allPlugins.formUnion(versionsByPlugin.keys)

        return allPlugins.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }.map { plugin in
            let current = currentByPlugin[plugin]
            var versions = versionsByPlugin[plugin] ?? []
            if let active = current?.active, !active.isEmpty, !versions.contains(active) {
                versions.append(active)
            }
            let resolvedScope = resolveActiveScope(
                for: plugin,
                current: current,
                configuredSDKPath: resolvedSDKPath
            )
            return VfoxLocalSDKEntry(
                plugin: plugin,
                pluginDirectoryPath: installedDirs[plugin]?.path,
                installedVersions: versions,
                activeVersion: current?.active,
                requiredVersion: current?.required,
                activeScope: resolvedScope,
                isCustomSource: customPlugins.contains(plugin.lowercased())
            )
        }
    }

    internal func resolveActiveScope(
        for plugin: String,
        current: VfoxCurrentSDK?,
        configuredSDKPath: String?
    ) -> String? {
        guard let current, let active = current.active, !active.isEmpty else {
            return nil
        }
        guard current.scope == "project" else {
            return current.scope
        }
        // When a project requires an uninstalled (or different) version and vfox falls back to a global version,
        // never mislabel the active fallback version as `"project"`.
        let matchesRequiredProject =
            current.installed && (current.required == nil || current.required == active)
        if matchesRequiredProject {
            return "project"
        }
        let candidateRoots = [
            paths.vfoxSDKsDirURL(configuredSDKPath: configuredSDKPath),
            paths.vfoxSDKsDirURL(configuredSDKPath: nil),
        ]
        for root in candidateRoots {
            let globalSymlink = root.appendingPathComponent(plugin, isDirectory: false)
            if let linkTarget = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: globalSymlink.path) {
                let targetComponent = URL(fileURLWithPath: linkTarget).lastPathComponent
                if targetComponent == "v-\(active)" || targetComponent == active {
                    return "global"
                }
            }
        }
        return nil
    }

    /// Authoritatively determines whether `plugin` has zero installed versions using `vfox config --list`
    /// (`storage.sdkPath` / `$VFOX_HOME/cache` / `$HOME/.vfox/cache` / `$HOME/.version-fox/cache`) and
    /// `vfox list <plugin>`. Returns `false` conservatively if discovery fails so existing installs are never
    /// overwritten with an unintended global default.
    internal func hasConfirmedZeroInstalledVersions(for plugin: String) async -> Bool {
        let config = try? await readConfig()
        let onDisk = scanInstalledSDKVersionsOnDisk(configuredSDKPath: config?.sdkPath)[plugin] ?? []
        if !onDisk.isEmpty {
            return false
        }

        guard (try? provenanceVerifier.verifyTrustedForAutoExecution(plugin: plugin)) != nil else {
            return false
        }

        if let listOutput = try? await runVfoxCommand(arguments: ["list", plugin], acceptedExitCodes: [0, 1]) {
            let cleaned = Self.stripANSI(listOutput.stdoutString + "\n" + listOutput.stderrString)
            let lowered = cleaned.lowercased()
            if listOutput.exitCode == 1 {
                if lowered.contains("no available version")
                    || lowered.contains("don't have any")
                    || lowered.contains("not installed")
                {
                    return true
                }
                return false
            }
            let versionLines =
                cleaned
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return versionLines.isEmpty
        }

        // `vfox list <plugin>` unavailable: allow authoritative disk-root result only if `readConfig()` succeeded
        // and `currentSDKs()` (when reachable) does not report an installed version.
        guard config != nil else {
            return false
        }
        if let currentList = try? await currentSDKs(),
            let entry = currentList.first(where: { $0.sdk == plugin }),
            entry.installed
        {
            return false
        }
        return true
    }

    internal func discoverInstalledPluginDirectories() -> [String: URL] {
        var discovered: [String: URL] = [:]
        // Scan legacy first so primary `$VFOX_HOME/plugin` takes precedence on overlap.
        for root in [paths.vfoxLegacyPluginsDirURL, paths.vfoxPluginsDirURL] {
            guard Self.isExistingDirectory(root),
                let children = try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                continue
            }
            for child in children where Self.isExistingDirectory(child) {
                discovered[child.lastPathComponent] = child
            }
        }
        return discovered
    }

    internal func scanInstalledSDKVersionsOnDisk(configuredSDKPath: String?) -> [String: [String]] {
        var roots: [URL] = []
        if let configuredSDKPath, let trimmed = Self.nonEmptyTrimmed(configuredSDKPath) {
            roots.append(paths.vfoxSDKsDirURL(configuredSDKPath: trimmed))
        }
        // `$VFOX_HOME/cache` (sibling of `paths.vfoxPluginsDirURL`)
        let vfoxHomeCache = paths.vfoxPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        roots.append(vfoxHomeCache)
        // Default `$HOME/.vfox/cache`
        let defaultCache = paths.vfoxConfigRootDirURL.appendingPathComponent("cache", isDirectory: true)
        if defaultCache.standardizedFileURL.path != vfoxHomeCache.standardizedFileURL.path {
            roots.append(defaultCache)
        }
        // Legacy `$HOME/.version-fox/cache`
        let legacyCache = paths.vfoxLegacyPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        if !roots.contains(where: { $0.standardizedFileURL.path == legacyCache.standardizedFileURL.path }) {
            roots.append(legacyCache)
        }
        // Default `$HOME/.vfox/sdks` (only non-symlink plugin directories, since vfox puts symlinks for active SDKs)
        let defaultSDKs = paths.vfoxSDKsDirURL(configuredSDKPath: nil)
        if !roots.contains(where: { $0.standardizedFileURL.path == defaultSDKs.standardizedFileURL.path }) {
            roots.append(defaultSDKs)
        }

        var versionsByPlugin: [String: [String]] = [:]
        let excludedChildNames: Set<String> = ["bin", "lib", "include", "share", "libexec", "man"]

        for root in roots {
            guard Self.isExistingDirectory(root),
                let pluginDirs = try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            else {
                continue
            }

            for pluginDir in pluginDirs {
                let status = UnsafeDarwinBridge.inspectPath(pluginDir.path)
                guard status.exists, !status.isSymlink, Self.isExistingDirectory(pluginDir) else {
                    continue
                }
                let pluginName = pluginDir.lastPathComponent
                guard
                    let versionDirs = try? FileManager.default.contentsOfDirectory(
                        at: pluginDir,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )
                else {
                    continue
                }

                var discoveredVersions: [String] = []
                for versionDir in versionDirs where Self.isExistingDirectory(versionDir) {
                    let rawName = versionDir.lastPathComponent
                    if excludedChildNames.contains(rawName.lowercased()) {
                        continue
                    }
                    let normalizedVersion: String =
                        if rawName.hasPrefix("v-") && rawName.count > 2 {
                            String(rawName.dropFirst(2))
                        } else {
                            rawName
                        }
                    discoveredVersions.append(normalizedVersion)
                }

                if !discoveredVersions.isEmpty {
                    let sorted = discoveredVersions.sorted()
                    versionsByPlugin[pluginName] = Self.mergeUniqueOrdered(
                        versionsByPlugin[pluginName] ?? [],
                        sorted
                    )
                }
            }
        }

        return versionsByPlugin
    }

}
