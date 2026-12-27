public import Foundation

// MARK: - AIClientConfigAdapter

/// Manages host app bundle install-location checks, Coding Agent `SKILL.md` and MCP snippet
/// generation, lossless standard-JSON Claude Desktop registration/removal with JSONC degradation,
/// external configuration path & `brew mcp-server` overlap auditing, and safe `cmdrack` CLI symlinks.
public struct AIClientConfigAdapter: Sendable {
    public static let mcpServerKey = "cmdrack"
    public static let mcpServerArguments = ["mcp-server"]

    internal static let pathLocks = PathSyncLockTable()

    public let paths: AppPaths

    public init(paths: AppPaths = .live()) {
        self.paths = paths
    }

    // MARK: - 1. Host App Bundle Validation

    /// Resolves a host `.app` bundle root (from either the `.app` URL itself or an embedded
    /// `.../Contents/Helpers/cmdrack` / `.../Contents/MacOS/CmdRack` executable URL) and verifies it
    /// resides under `/Applications/` or `~/Applications/`.
    public func validateHostAppBundleURL(from executableOrBundleURL: URL) throws(RackError) -> URL {
        let resolvedBundle: URL
        if executableOrBundleURL.pathExtension == "app" {
            resolvedBundle = executableOrBundleURL.resolvingSymlinksInPath().standardizedFileURL
        } else if let derived = AppPaths.resolveHostAppBundleURL(from: executableOrBundleURL) {
            resolvedBundle = derived
        } else {
            throw .invalidAppInstallLocation(currentPath: executableOrBundleURL.path)
        }

        guard paths.isSupportedAppInstallLocation(resolvedBundle) else {
            throw .invalidAppInstallLocation(currentPath: resolvedBundle.path)
        }
        return resolvedBundle
    }

    /// Returns `<AppBundle>/Contents/Helpers/cmdrack`.
    public static func embeddedCLIURL(forAppBundleURL appBundleURL: URL) -> URL {
        AppPaths.embeddedCLIExecutableURL(inAppBundle: appBundleURL)
    }

    // MARK: - 5. Safe `cmdrack` CLI Symlink Management

    public var primaryCLISymlinkURL: URL {
        paths.homebrewPrefixURL
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("cmdrack", isDirectory: false)
    }

    public var fallbackCLISymlinkURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("cmdrack", isDirectory: false)
    }

    /// Inspects both `/opt/homebrew/bin/cmdrack` and `~/.local/bin/cmdrack` without modifying disk.
    public func cliSymlinkStatus(expectedAppBundleURL: URL? = nil) -> CLISymlinkStatus {
        let expectedCLIPath = expectedAppBundleURL.map {
            Self.embeddedCLIURL(forAppBundleURL: $0.resolvingSymlinksInPath().standardizedFileURL).path
        }
        return CLISymlinkStatus(
            primaryURL: primaryCLISymlinkURL,
            primaryState: Self.inspectSymlinkLocation(at: primaryCLISymlinkURL, expectedCLIPath: expectedCLIPath),
            fallbackURL: fallbackCLISymlinkURL,
            fallbackState: Self.inspectSymlinkLocation(at: fallbackCLISymlinkURL, expectedCLIPath: expectedCLIPath)
        )
    }

    /// Installs or updates the `cmdrack` CLI symlink in `<homebrewPrefix>/bin/cmdrack`, falling back
    /// to `~/.local/bin/cmdrack` if the Homebrew `bin/` directory is not writable. Never clobbers an
    /// unrelated non-CmdRack binary or symlink.
    @discardableResult
    public func installCLISymlink(appBundleURL: URL) throws(RackError) -> CLISymlinkInstallResult {
        let validatedBundle = try validateHostAppBundleURL(from: appBundleURL)
        let cliTargetURL = Self.embeddedCLIURL(forAppBundleURL: validatedBundle)
        try Self.verifyExecutableHelper(at: cliTargetURL)

        switch tryPlaceManagedSymlink(at: primaryCLISymlinkURL, pointingTo: cliTargetURL) {
        case .installed:
            return CLISymlinkInstallResult(
                symlinkURL: primaryCLISymlinkURL,
                targetURL: cliTargetURL,
                usedFallbackLocation: false
            )
        case .unrelatedConflict:
            throw .ioError(
                path: primaryCLISymlinkURL.path,
                detail: "Refusing to overwrite unrelated non-CmdRack file or symlink at \(primaryCLISymlinkURL.path)."
            )
        case .notWritable:
            break
        case let .failed(detail):
            throw .ioError(path: primaryCLISymlinkURL.path, detail: detail)
        }

        // Prefix bin/ is not writable: fall back to ~/.local/bin/cmdrack.
        switch tryPlaceManagedSymlink(at: fallbackCLISymlinkURL, pointingTo: cliTargetURL) {
        case .installed:
            return CLISymlinkInstallResult(
                symlinkURL: fallbackCLISymlinkURL,
                targetURL: cliTargetURL,
                usedFallbackLocation: true
            )
        case .unrelatedConflict:
            throw .ioError(
                path: fallbackCLISymlinkURL.path,
                detail: "Refusing to overwrite unrelated non-CmdRack file or symlink at \(fallbackCLISymlinkURL.path)."
            )
        case .notWritable:
            throw .ioError(
                path: fallbackCLISymlinkURL.path,
                detail:
                    "Neither \(primaryCLISymlinkURL.deletingLastPathComponent().path) nor \(fallbackCLISymlinkURL.deletingLastPathComponent().path) is writable."
            )
        case let .failed(detail):
            throw .ioError(path: fallbackCLISymlinkURL.path, detail: detail)
        }
    }

    /// Safely removes only CmdRack-managed CLI symlinks at primary and fallback locations using
    /// non-recursive identity-verified `unlink(2)`, leaving any unrelated binaries untouched.
    @discardableResult
    public func removeCLISymlink() throws(RackError) -> [URL] {
        var removed: [URL] = []
        for candidateURL in [primaryCLISymlinkURL, fallbackCLISymlinkURL] {
            let unlinked = try Self.pathLocks.withLock(for: candidateURL) { () throws(RackError) -> Bool in
                guard let identity = Self.verifiedManagedSymlinkIdentity(at: candidateURL) else {
                    return false
                }
                return try UnsafeDarwinBridge.unlinkSymlinkIfMatching(
                    atPath: candidateURL.path,
                    expected: identity
                )
            }
            if unlinked {
                removed.append(candidateURL)
            }
        }
        return removed
    }

    public static func isCmdRackManagedSymlinkTarget(_ targetPath: String) -> Bool {
        let targetURL = URL(fileURLWithPath: targetPath).standardizedFileURL
        guard targetURL.lastPathComponent == "cmdrack" else {
            return false
        }
        return AppPaths.resolveHostAppBundleURL(from: targetURL) != nil
    }

    // MARK: - Private Helpers

    internal var cursorConfigURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".cursor", isDirectory: true)
            .appendingPathComponent("mcp.json", isDirectory: false)
    }

    internal var claudeCodeConfigURL: URL {
        paths.homeDirectoryURL.appendingPathComponent(".claude.json", isDirectory: false)
    }

    internal var codexConfigURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("config.toml", isDirectory: false)
    }

    internal var windsurfConfigURL: URL {
        paths.homeDirectoryURL
            .appendingPathComponent(".codeium", isDirectory: true)
            .appendingPathComponent("windsurf", isDirectory: true)
            .appendingPathComponent("mcp_config.json", isDirectory: false)
    }

    internal static func readOptionalFileBytes(at url: URL) throws(RackError) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
    }

    internal static func verifyExecutableHelper(at cliURL: URL) throws(RackError) {
        let resolvedURL = cliURL.resolvingSymlinksInPath().standardizedFileURL
        let isRegular = (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        guard isRegular && FileManager.default.isExecutableFile(atPath: resolvedURL.path) else {
            throw .ioError(
                path: cliURL.path,
                detail: "Embedded cmdrack helper binary does not exist or is not executable."
            )
        }
    }

    internal func createBackup(contents data: Data, filename: String, now: Date) throws(RackError) -> URL {
        let stamp = ShellConfigStore.makeBackupTimestamp(from: now)
        let backupFolder = paths.backupsDirURL.appendingPathComponent(stamp, isDirectory: true)
        try ensureSecureDirectory(at: paths.backupsDirURL)
        try ensureSecureDirectory(at: backupFolder)

        return try UnsafeDarwinBridge.createUniqueSecureFileAtomically(
            inDirectory: backupFolder,
            preferredFilename: filename,
            permissions: 0o600,
            contents: data
        )
    }

    internal func ensureSecureDirectory(at url: URL) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let dest = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
            throw .configSymlinkDetected(path: url.path, target: dest)
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: url.path)
    }

    // MARK: - Symlink Helpers

    internal enum SymlinkPlacementOutcome {
        case installed
        case unrelatedConflict
        case notWritable
        case failed(String)
    }

    internal static func resolveSymlinkTargetURL(_ targetPath: String, relativeTo symlinkURL: URL) -> URL {
        if targetPath.hasPrefix("/") {
            return URL(fileURLWithPath: targetPath).resolvingSymlinksInPath().standardizedFileURL
        }
        return URL(
            fileURLWithPath: targetPath,
            relativeTo: symlinkURL.deletingLastPathComponent()
        ).resolvingSymlinksInPath().standardizedFileURL
    }

    internal static func verifiedManagedSymlinkIdentity(at url: URL) -> UnsafeDarwinBridge.SymlinkIdentity? {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        guard status.exists, status.isSymlink, let inode = status.inode else {
            return nil
        }
        guard let rawTarget = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path) else {
            return nil
        }
        let resolvedTarget = resolveSymlinkTargetURL(rawTarget, relativeTo: url)
        guard isCmdRackManagedSymlinkTarget(resolvedTarget.path) else {
            return nil
        }
        return UnsafeDarwinBridge.SymlinkIdentity(
            inode: inode,
            deviceID: status.deviceID,
            destination: rawTarget
        )
    }

    internal static func inspectSymlinkLocation(
        at url: URL,
        expectedCLIPath: String?
    ) -> CLISymlinkLocationState {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        guard status.exists else {
            return .notPresent
        }
        guard status.isSymlink else {
            return .unrelatedFile
        }
        guard let targetPath = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path) else {
            return .unrelatedSymlink(targetPath: "<unreadable>")
        }
        let resolvedURL = resolveSymlinkTargetURL(targetPath, relativeTo: url)
        guard isCmdRackManagedSymlinkTarget(resolvedURL.path) else {
            return .unrelatedSymlink(targetPath: targetPath)
        }

        let isRegular = (try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
        let executable = isRegular && FileManager.default.isExecutableFile(atPath: resolvedURL.path)
        let matchesExpected = expectedCLIPath.map { resolvedURL.path == $0 }
        return .managedSymlink(
            targetPath: targetPath,
            isTargetExecutable: executable,
            matchesExpectedBundle: matchesExpected
        )
    }

    internal func tryPlaceManagedSymlink(
        at symlinkURL: URL,
        pointingTo targetURL: URL
    ) -> SymlinkPlacementOutcome {
        let fileManager = FileManager.default
        return Self.pathLocks.withLock(for: symlinkURL) { () -> SymlinkPlacementOutcome in
            let state = Self.inspectSymlinkLocation(at: symlinkURL, expectedCLIPath: nil)
            let replacingIdentity: UnsafeDarwinBridge.SymlinkIdentity?
            switch state {
            case .unrelatedFile, .unrelatedSymlink:
                return .unrelatedConflict
            case .managedSymlink:
                guard let identity = Self.verifiedManagedSymlinkIdentity(at: symlinkURL) else {
                    return .unrelatedConflict
                }
                replacingIdentity = identity
            case .notPresent:
                replacingIdentity = nil
            }

            let parentDir = symlinkURL.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                do {
                    try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                } catch {
                    if Self.isPermissionDeniedError(error) {
                        return .notWritable
                    }
                    return .failed(error.localizedDescription)
                }
            }

            switch UnsafeDarwinBridge.placeSymlinkAtomically(
                atPath: symlinkURL.path,
                destinationPath: targetURL.path,
                replacing: replacingIdentity
            ) {
            case .installed:
                return .installed
            case .permissionDenied:
                return .notWritable
            case .conflictExists:
                return .unrelatedConflict
            case let .failed(detail):
                return .failed(detail)
            }
        }
    }

    internal static func isPermissionDeniedError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            if nsError.code == CocoaError.Code.fileWriteNoPermission.rawValue
                || nsError.code == CocoaError.Code.fileWriteVolumeReadOnly.rawValue
            {
                return true
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            if nsError.code == Int(POSIXErrorCode.EACCES.rawValue)
                || nsError.code == Int(POSIXErrorCode.EPERM.rawValue)
                || nsError.code == Int(POSIXErrorCode.EROFS.rawValue)
            {
                return true
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionDeniedError(underlying)
        }
        return false
    }
}
