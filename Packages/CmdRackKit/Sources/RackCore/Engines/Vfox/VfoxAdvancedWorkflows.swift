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
    private let volumeInspector: @Sendable (String) -> UnsafeDarwinBridge.MountedVolumeInfo?
    private let directorySizeMeasurer: @Sendable (String) throws(RackError) -> UInt64

    public init(
        paths: AppPaths = .live(),
        volumeInspector: @escaping @Sendable (String) -> UnsafeDarwinBridge.MountedVolumeInfo? =
            UnsafeDarwinBridge.inspectMountedVolume(atPath:),
        directorySizeMeasurer: @escaping @Sendable (String) throws(RackError) -> UInt64 =
            UnsafeDarwinBridge.measureDirectoryAllocatedBytes(atPath:)
    ) {
        self.paths = paths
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

    /// Checks `<pluginDir>/hooks/detect.lua` existence before authorizing `vfox link --detect --yes`,
    /// falling back to `.requiresManualPath` when the plugin ships no `detect` hook.
    public func detectAndLinkPlan(plugin: String, pluginDir: URL) throws(RackError) -> VfoxDetectLinkOutcome {
        let safePlugin = try Self.validateToken(plugin, label: "plugin")
        let detectHookURL =
            pluginDir
            .appendingPathComponent("hooks", isDirectory: true)
            .appendingPathComponent("detect.lua", isDirectory: false)
        let status = UnsafeDarwinBridge.inspectPath(detectHookURL.path)
        guard status.exists && !status.isSymlink else {
            return .requiresManualPath(
                plugin: safePlugin,
                reason: "Plugin '\(safePlugin)' does not ship hooks/detect.lua; specify the local SDK path manually."
            )
        }
        let descriptor = TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["link", "--detect", "--yes"],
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
        let extraHalf = (sourceBytes + 1) / 2
        let requiredBytes = sourceBytes &+ extraHalf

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
            let projectURL = URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL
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
        let candidateLinks = [
            projectURL.appendingPathComponent(".vfox/sdks", isDirectory: true),
            projectURL.appendingPathComponent(".vfox", isDirectory: true),
        ]
        for linkURL in candidateLinks {
            let st = UnsafeDarwinBridge.inspectPath(linkURL.path)
            if st.exists, st.isSymlink,
                let dest = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: linkURL.path),
                dest == sourcePath || dest.hasPrefix(sourcePath + "/")
            {
                return true
            }
        }
        return false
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
        let lowered = line.lowercased()
        let emptyMarkers = [
            "no alias",
            "no aliases",
            "aliases configured",
            "none",
            "(empty)",
        ]
        return emptyMarkers.contains { lowered.contains($0) }
    }
}
