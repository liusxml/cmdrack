public import Foundation

public enum VfoxDetectLinkOutcome: Sendable, Equatable {
    case ready(descriptor: TypedCommandDescriptor)
    case requiresManualPath(plugin: String, reason: String)
}

public enum VfoxProjectMigrationStatus: String, Codable, Sendable, Equatable {
    case inspectableLocal = "inspectable_local"
    case deferredTCCRequiresUserClick = "deferred_tcc_requires_user_click"
    case missingDirectory = "missing_directory"
}

public struct VfoxProjectMigrationNote: Codable, Sendable, Equatable, Identifiable {
    public var id: String { projectPath }
    public let projectPath: String
    public let status: VfoxProjectMigrationStatus
    public let hasDanglingVfoxLink: Bool

    public init(projectPath: String, status: VfoxProjectMigrationStatus, hasDanglingVfoxLink: Bool) {
        self.projectPath = projectPath
        self.status = status
        self.hasDanglingVfoxLink = hasDanglingVfoxLink
    }
}

public struct VfoxSDKMigrationPreflight: Sendable, Equatable {
    public let sourcePath: String
    public let destinationPath: String
    public let sourceAllocatedBytes: UInt64
    public let requiredFreeBytes: UInt64
    public let destinationAvailableBytes: UInt64
    public let hasSufficientSpace: Bool
    public let projectNotes: [VfoxProjectMigrationNote]

    public init(
        sourcePath: String,
        destinationPath: String,
        sourceAllocatedBytes: UInt64,
        requiredFreeBytes: UInt64,
        destinationAvailableBytes: UInt64,
        hasSufficientSpace: Bool,
        projectNotes: [VfoxProjectMigrationNote]
    ) {
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.sourceAllocatedBytes = sourceAllocatedBytes
        self.requiredFreeBytes = requiredFreeBytes
        self.destinationAvailableBytes = destinationAvailableBytes
        self.hasSufficientSpace = hasSufficientSpace
        self.projectNotes = projectNotes
    }
}

/// Pure headless command descriptors, alias parsing, `hooks/detect.lua` preflight, and
/// TCC-safe SDK storage migration preflight for advanced `vfox 1.1.x` workflows.
public struct VfoxAdvancedWorkflows: Sendable {
    public let paths: AppPaths
    private let provenanceVerifier: VfoxProvenanceVerifier?
    private let volumeInspector: @Sendable (String) -> UnsafeDarwinBridge.MountedVolumeInfo?
    private let directorySizeMeasurer: @Sendable (String) throws(RackError) -> UInt64

    public init(
        paths: AppPaths = .live(),
        provenanceVerifier: VfoxProvenanceVerifier? = nil,
        volumeInspector: @escaping @Sendable (String) -> UnsafeDarwinBridge.MountedVolumeInfo? =
            UnsafeDarwinBridge.inspectMountedVolume(atPath:),
        directorySizeMeasurer: @escaping @Sendable (String) throws(RackError) -> UInt64 =
            UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath:)
    ) {
        self.paths = paths
        self.provenanceVerifier = provenanceVerifier
        self.volumeInspector = volumeInspector
        self.directorySizeMeasurer = directorySizeMeasurer
    }

    // MARK: - Typed Command Descriptors

    /// Builds `vfox install <plugin>@<version> --as <alias>` with validated arguments.
    public func installWithAliasDescriptor(
        plugin: String,
        version: String,
        alias: String
    ) throws(RackError) -> TypedCommandDescriptor {
        let safePlugin = try Self.validateToken(plugin, label: "plugin")
        let safeVersion = try Self.validateToken(version, label: "version")
        let safeAlias = try Self.validateToken(alias, label: "alias")
        return TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneBPTY,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["install", "\(safePlugin)@\(safeVersion)", "--as", safeAlias],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: [.vfoxTransientHookTriad],
            reconcileTargets: [.vfoxInventory, .environmentSnapshot],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    /// Checks `<pluginDir>/hooks/detect.lua` existence (rejecting symlinked `pluginDir`, `hooks`, or `detect.lua`)
    /// and verifies provenance when a `VfoxProvenanceVerifier` is supplied before authorizing
    /// `vfox link --detect --yes <plugin>`.
    public func detectAndLinkPlan(
        plugin: String,
        pluginDir: URL,
        provenanceVerifier: VfoxProvenanceVerifier? = nil
    ) throws(RackError) -> VfoxDetectLinkOutcome {
        let safePlugin = try Self.validateToken(plugin, label: "plugin")
        guard VfoxProvenanceVerifier.isValidSingleComponentPluginName(safePlugin) else {
            throw .commandFailed(
                command: "vfox link", exitCode: 2, stderrSummary: "Invalid plugin identifier '\(safePlugin)'."
            )
        }
        let pluginStatus = UnsafeDarwinBridge.inspectPath(pluginDir.path)
        let hooksURL = pluginDir.appendingPathComponent("hooks", isDirectory: true)
        let hooksStatus = UnsafeDarwinBridge.inspectPath(hooksURL.path)
        let detectHookURL = hooksURL.appendingPathComponent("detect.lua", isDirectory: false)
        let detectStatus = UnsafeDarwinBridge.inspectPath(detectHookURL.path)
        guard pluginStatus.exists, !pluginStatus.isSymlink,
            hooksStatus.exists, !hooksStatus.isSymlink,
            detectStatus.exists, !detectStatus.isSymlink
        else {
            return .requiresManualPath(
                plugin: safePlugin,
                reason: "Plugin '\(safePlugin)' does not ship hooks/detect.lua; specify the local SDK path manually."
            )
        }
        if let verifier = provenanceVerifier ?? self.provenanceVerifier {
            _ = try verifier.verifyTrustedForAutoExecution(plugin: safePlugin, pluginDirectory: pluginDir)
            try verifier.verifyAllInstalledPlugins()
        }
        let descriptor = TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["link", "--detect", "--yes", safePlugin],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: [.vfoxTransientHookTriad],
            reconcileTargets: [.vfoxInventory, .environmentSnapshot],
            workingDirectory: paths.homeDirectoryURL.path
        )
        return .ready(descriptor: descriptor)
    }

    /// Builds manual `vfox link <plugin>@<version> <path>` fallback descriptor.
    public func manualLinkDescriptor(
        plugin: String,
        version: String,
        targetPath: String
    ) throws(RackError) -> TypedCommandDescriptor {
        let safePlugin = try Self.validateToken(plugin, label: "plugin")
        let safeVersion = try Self.validateToken(version, label: "version")
        let trimmedPath = targetPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty, !trimmedPath.hasPrefix("-"), !trimmedPath.contains("\0") else {
            throw .commandFailed(
                command: "vfox link", exitCode: 2, stderrSummary: "Invalid local SDK path for vfox link."
            )
        }
        return TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["link", "\(safePlugin)@\(safeVersion)", trimmedPath],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: [.vfoxTransientHookTriad],
            reconcileTargets: [.vfoxInventory, .environmentSnapshot],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    /// Builds 3-argument `vfox alias set <sdk> <alias> <version>`.
    public func aliasSetDescriptor(
        plugin: String,
        alias: String,
        version: String
    ) throws(RackError) -> TypedCommandDescriptor {
        let safePlugin = try Self.validateToken(plugin, label: "plugin")
        let safeAlias = try Self.validateToken(alias, label: "alias")
        let safeVersion = try Self.validateToken(version, label: "version")
        return TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["alias", "set", safePlugin, safeAlias, safeVersion],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: [.vfoxStripInheritedHooks],
            reconcileTargets: [.vfoxInventory],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    /// Builds `vfox alias unset <sdk> <alias>`.
    public func aliasUnsetDescriptor(plugin: String, alias: String) throws(RackError) -> TypedCommandDescriptor {
        let safePlugin = try Self.validateToken(plugin, label: "plugin")
        let safeAlias = try Self.validateToken(alias, label: "alias")
        return TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["alias", "unset", safePlugin, safeAlias],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: [.vfoxStripInheritedHooks],
            reconcileTargets: [.vfoxInventory],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    /// Builds `vfox env --cleanup` descriptor to prune stale transient session directories.
    public func envCleanupDescriptor() -> TypedCommandDescriptor {
        TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["env", "--cleanup"],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: [.vfoxStripInheritedHooks],
            reconcileTargets: [.environmentSnapshot],
            workingDirectory: paths.homeDirectoryURL.path
        )
    }

    // MARK: - Alias List Parsing

    /// Parses `vfox alias list` output after stripping ANSI escapes and empty-state prose messages.
    public static func parseAliasListOutput(_ raw: String) -> [String: String] {
        let stripped = stripANSI(raw)
        var aliases: [String: String] = [:]
        for rawLine in stripped.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || isEmptyAliasProse(trimmed) {
                continue
            }
            if let range = trimmed.range(of: "->") {
                let key = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let val = trimmed[range.upperBound...].trimmingCharacters(in: .whitespaces)
                if !key.isEmpty && !val.isEmpty { aliases[key] = val }
                continue
            }
            if let sep = trimmed.firstIndex(where: { $0 == "=" || $0 == ":" }) {
                let key = trimmed[..<sep].trimmingCharacters(in: .whitespaces)
                let val = trimmed[trimmed.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                if !key.isEmpty && !val.isEmpty { aliases[key] = val }
                continue
            }
            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count == 2 {
                aliases[String(parts[0])] = String(parts[1])
            }
        }
        return aliases
    }

    // MARK: - TCC-Safe SDK Storage Migration Preflight

    /// Checks allocated source size, enforces `>= 1.5x` free space on destination volume, and
    /// classifies `recentProjects` without proactively scanning TCC-protected paths.
    public func preflightMigrateSDKPath(
        sourceDir: URL,
        destinationDir: URL,
        recentProjects: [String]
    ) throws(RackError) -> VfoxSDKMigrationPreflight {
        let sourceBytes = try directorySizeMeasurer(sourceDir.standardizedFileURL.path)
        let extraHalf = (sourceBytes / 2) + (sourceBytes % 2)
        let (requiredBytes, overflowed) = sourceBytes.addingReportingOverflow(extraHalf)
        guard !overflowed else {
            throw .ioError(
                path: destinationDir.path,
                detail: "SDK source size exceeds supported space calculation bounds."
            )
        }

        guard let destInfo = resolveVolumeInfo(for: destinationDir) else {
            throw .ioError(
                path: destinationDir.path,
                detail: "Destination volume is unavailable or unmounted."
            )
        }
        let hasSpace = destInfo.availableBytes >= requiredBytes
        guard hasSpace else {
            throw .ioError(
                path: destinationDir.path,
                detail:
                    "Insufficient free space for SDK migration (required \(requiredBytes) bytes [1.5x], available \(destInfo.availableBytes) bytes)."
            )
        }

        let canonicalSource = sourceDir.standardizedFileURL.path
        var projectNotes: [VfoxProjectMigrationNote] = []
        var visited: Set<String> = []
        for rawPath in recentProjects {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let projectURL = AppPaths.expandTilde(trimmed, homeDirectoryURL: paths.homeDirectoryURL)
            guard visited.insert(projectURL.path).inserted else { continue }

            // Strictly skip TCC-protected directories without touching the filesystem.
            if VfoxDiskInventoryScanner.isTCCProtectedPath(projectURL, homeDirectoryURL: paths.homeDirectoryURL) {
                projectNotes.append(
                    VfoxProjectMigrationNote(
                        projectPath: projectURL.path,
                        status: .deferredTCCRequiresUserClick,
                        hasDanglingVfoxLink: false
                    )
                )
                continue
            }

            let status = UnsafeDarwinBridge.inspectPath(projectURL.path)
            guard status.exists else {
                projectNotes.append(
                    VfoxProjectMigrationNote(
                        projectPath: projectURL.path,
                        status: .missingDirectory,
                        hasDanglingVfoxLink: false
                    )
                )
                continue
            }

            let hasDangling = Self.projectHasReferenceUnderSource(
                projectURL: projectURL,
                sourcePath: canonicalSource
            )
            projectNotes.append(
                VfoxProjectMigrationNote(
                    projectPath: projectURL.path,
                    status: .inspectableLocal,
                    hasDanglingVfoxLink: hasDangling
                )
            )
        }

        return VfoxSDKMigrationPreflight(
            sourcePath: canonicalSource,
            destinationPath: destinationDir.standardizedFileURL.path,
            sourceAllocatedBytes: sourceBytes,
            requiredFreeBytes: requiredBytes,
            destinationAvailableBytes: destInfo.availableBytes,
            hasSufficientSpace: hasSpace,
            projectNotes: projectNotes
        )
    }

    // MARK: - Private Helpers

    private func resolveVolumeInfo(for url: URL) -> UnsafeDarwinBridge.MountedVolumeInfo? {
        var cursor = url.standardizedFileURL
        while true {
            if let info = volumeInspector(cursor.path) {
                return info
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                return nil
            }
            cursor = parent
        }
    }

    private static func projectHasReferenceUnderSource(projectURL: URL, sourcePath: String) -> Bool {
        let vfoxDirURL = projectURL.appendingPathComponent(".vfox", isDirectory: true)
        if linkPointsIntoSource(linkURL: vfoxDirURL, sourcePath: sourcePath) {
            return true
        }
        let vfoxStatus = UnsafeDarwinBridge.inspectPath(vfoxDirURL.path)
        guard vfoxStatus.exists, !vfoxStatus.isSymlink else { return false }

        let sdksDirURL = vfoxDirURL.appendingPathComponent("sdks", isDirectory: true)
        if linkPointsIntoSource(linkURL: sdksDirURL, sourcePath: sourcePath) {
            return true
        }
        let sdksStatus = UnsafeDarwinBridge.inspectPath(sdksDirURL.path)
        guard sdksStatus.exists, !sdksStatus.isSymlink,
            (try? sdksDirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
            let entries = try? FileManager.default.contentsOfDirectory(
                at: sdksDirURL, includingPropertiesForKeys: nil, options: []
            )
        else { return false }

        return entries.contains { linkPointsIntoSource(linkURL: $0, sourcePath: sourcePath) }
    }

    private static func linkPointsIntoSource(linkURL: URL, sourcePath: String) -> Bool {
        let st = UnsafeDarwinBridge.inspectPath(linkURL.path)
        guard st.exists, st.isSymlink,
            let rawDest = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: linkURL.path)
        else { return false }
        let targetURL =
            rawDest.hasPrefix("/")
            ? URL(fileURLWithPath: rawDest)
            : linkURL.deletingLastPathComponent().appendingPathComponent(rawDest)
        let dest = normalizePrivatePrefix(targetURL.resolvingSymlinksInPath().standardizedFileURL.path)
        let src = normalizePrivatePrefix(
            URL(fileURLWithPath: sourcePath).resolvingSymlinksInPath().standardizedFileURL.path
        )
        return dest == src || dest.hasPrefix(src + "/")
    }

    private static func normalizePrivatePrefix(_ path: String) -> String {
        for prefix in ["/private/var/", "/private/tmp/", "/private/etc/"] where path.hasPrefix(prefix) {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    private static func validateToken(_ raw: String, label: String) throws(RackError) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PlanOperation.isValidTarget(trimmed) else {
            throw .commandFailed(
                command: "vfox",
                exitCode: 2,
                stderrSummary: "Invalid \(label) token '\(trimmed)'."
            )
        }
        return trimmed
    }

    private static func stripANSI(_ text: String) -> String {
        text.replacing(#/\u{001B}\[[0-9;?]*[ -/]*[@-~]/#, with: "")
    }

    private static func isEmptyAliasProse(_ line: String) -> Bool {
        let lowered = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered == "none" || lowered == "none." || lowered == "(empty)" {
            return true
        }
        let emptyMarkers = [
            "no alias",
            "no aliases",
            "aliases configured",
        ]
        return emptyMarkers.contains { lowered.contains($0) }
    }
}
