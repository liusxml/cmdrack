import Foundation

extension EnvironmentProbeService {
    // MARK: - Managed Data Cleanup Orchestrator

    /// Cleanly removes ONLY CmdRack-managed paths (`appSupportDirURL`, `cachesDirURL`, `logsDirURL`,
    /// `managedShellDirURL`) after preflighting every managed path & ancestor symlink BEFORE closing
    /// database connections or mutating files.
    ///
    /// Never modifies or removes user native `~/.zshrc` outside the injected callback,
    /// `paths.authoritativeBrewEnvURL`, `paths.vfoxConfigRootDirURL`, or `paths.homebrewPrefixURL`.
    @discardableResult
    public func cleanManagedData(
        databaseManager: DatabaseManager? = nil,
        options: ManagedDataCleanupOptions = .all,
        removeShellFencedBlock: (@Sendable () async throws(RackError) -> Bool)? = nil
    ) async throws(RackError) -> ManagedDataCleanupReport {
        // 1. Preflight ALL managed roots (and backup dir identity when preserving backups)
        // BEFORE closing databases, mutating shell config, or deleting any files.
        let managedRoots = [
            paths.appSupportDirURL,
            paths.cachesDirURL,
            paths.logsDirURL,
            paths.managedShellDirURL,
        ]
        var appSupportExists = false
        for root in managedRoots {
            let status = try validateManagedPathAncestors(for: root)
            if root == paths.appSupportDirURL {
                appSupportExists = status.exists
            }
        }

        var preservedBackupIdentity: FileIdentity?
        if options.preserveBackups && appSupportExists {
            let backupStatus = try validateManagedPathAncestors(for: paths.backupsDirURL)
            if backupStatus.exists, let deviceID = backupStatus.deviceID, let inode = backupStatus.inode {
                preservedBackupIdentity = FileIdentity(deviceID: deviceID, inode: inode)
            }
        }

        // 2. Close databases and invoke optional shell fenced-block removal.
        var databasesClosed = false
        if let databaseManager {
            try databaseManager.closeAll()
            databasesClosed = true
        }

        var shellFencedBlockRemoved = false
        if let removeShellFencedBlock {
            do {
                shellFencedBlockRemoved = try await removeShellFencedBlock()
            } catch {
                if databasesClosed {
                    throw .ioError(
                        path: paths.targetZshrcURL.path,
                        detail:
                            "Cleanup halted after closing databases (databasesClosed=true, shellFencedBlockRemoved=false, removedCount=0): \(error.errorDescription ?? error.code)"
                    )
                }
                throw error
            }
        }

        // 3. Remove managed directories with point-of-use validation and partial-progress reporting.
        var removedPaths: [String] = []
        var skippedMissingPaths: [String] = []

        do {
            if options.preserveBackups {
                try cleanDirectoryPreservingIdentity(
                    directoryURL: paths.appSupportDirURL,
                    preservedIdentity: preservedBackupIdentity,
                    removedPaths: &removedPaths,
                    skippedMissingPaths: &skippedMissingPaths
                )
            } else {
                try removeManagedDirectory(
                    paths.appSupportDirURL,
                    removedPaths: &removedPaths,
                    skippedMissingPaths: &skippedMissingPaths
                )
            }

            for managedDir in [paths.cachesDirURL, paths.logsDirURL, paths.managedShellDirURL] {
                try removeManagedDirectory(
                    managedDir,
                    removedPaths: &removedPaths,
                    skippedMissingPaths: &skippedMissingPaths
                )
            }
        } catch {
            if databasesClosed || shellFencedBlockRemoved || !removedPaths.isEmpty {
                let reason = CredentialRedactor.redact(error.errorDescription ?? error.code)
                let removedSummary = removedPaths.joined(separator: ", ")
                throw .ioError(
                    path: paths.appSupportDirURL.path,
                    detail:
                        "Cleanup failed after partial progress (databasesClosed=\(databasesClosed), shellFencedBlockRemoved=\(shellFencedBlockRemoved), removedCount=\(removedPaths.count), removed=[\(removedSummary)]): \(reason)"
                )
            }
            throw error
        }

        return ManagedDataCleanupReport(
            removedPaths: removedPaths,
            skippedMissingPaths: skippedMissingPaths,
            shellFencedBlockRemoved: shellFencedBlockRemoved,
            databasesClosed: databasesClosed
        )
    }

    // MARK: - Managed Path Ancestor & Cleanup Helpers

    internal struct FileIdentity: Equatable {
        let deviceID: UInt64
        let inode: UInt64
    }

    /// Walks every relative path component from canonicalized `paths.homeDirectoryURL` down to `targetURL`
    /// using strict `lstat(2)` so neither target directories nor their intermediate ancestors may be symlinks
    /// or inaccessible directories (`EACCES`).
    @discardableResult
    internal func validateManagedPathAncestors(for targetURL: URL) throws(RackError) -> UnsafeDarwinBridge.SymlinkStatus
    {
        let normalizedHome = paths.homeDirectoryURL.standardizedFileURL
        let normalizedTarget = targetURL.standardizedFileURL
        let homeComponents = normalizedHome.pathComponents
        let targetComponents = normalizedTarget.pathComponents

        guard targetComponents.count >= homeComponents.count,
            Array(targetComponents.prefix(homeComponents.count)) == homeComponents
        else {
            throw .ioError(
                path: normalizedTarget.path,
                detail: "Managed path escapes trusted home directory root."
            )
        }

        let relativeComponents = Array(targetComponents.dropFirst(homeComponents.count))
        var current = normalizedHome.resolvingSymlinksInPath().standardizedFileURL
        var displayCurrent = normalizedHome
        var latestStatus = try UnsafeDarwinBridge.inspectPathStrict(current.path)

        for component in relativeComponents {
            current = current.appendingPathComponent(component)
            displayCurrent = displayCurrent.appendingPathComponent(component)
            let status = try UnsafeDarwinBridge.inspectPathStrict(current.path)
            if !status.exists {
                return status
            }
            if status.isSymlink {
                let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: current.path)) ?? ""
                throw .configSymlinkDetected(path: displayCurrent.path, target: target)
            }
            latestStatus = status
        }

        return latestStatus
    }

    internal func removeManagedDirectory(
        _ directoryURL: URL,
        removedPaths: inout [String],
        skippedMissingPaths: inout [String]
    ) throws(RackError) {
        let status = try validateManagedPathAncestors(for: directoryURL)
        guard status.exists else {
            skippedMissingPaths.append(directoryURL.path)
            return
        }
        do {
            try itemRemover(directoryURL)
            removedPaths.append(directoryURL.path)
        } catch {
            throw .ioError(path: directoryURL.path, detail: error.localizedDescription)
        }
    }

    internal func cleanDirectoryPreservingIdentity(
        directoryURL: URL,
        preservedIdentity: FileIdentity?,
        removedPaths: inout [String],
        skippedMissingPaths: inout [String]
    ) throws(RackError) {
        let status = try validateManagedPathAncestors(for: directoryURL)
        guard status.exists else {
            skippedMissingPaths.append(directoryURL.path)
            return
        }

        let children: [URL]
        do {
            children = try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            throw .ioError(path: directoryURL.path, detail: error.localizedDescription)
        }

        for child in children {
            let childStatus = try UnsafeDarwinBridge.inspectPathStrict(child.path)
            if let preservedIdentity,
                let childDevice = childStatus.deviceID,
                let childInode = childStatus.inode,
                FileIdentity(deviceID: childDevice, inode: childInode) == preservedIdentity
            {
                continue
            }
            do {
                try itemRemover(child)
                removedPaths.append(child.path)
            } catch {
                throw .ioError(path: child.path, detail: error.localizedDescription)
            }
        }
    }

    // MARK: - Private Parsing & Utility Helpers

    internal func ensureSecureDownloadsDirectory() throws(RackError) {
        let dirURL = paths.downloadsDirURL
        _ = try validateManagedPathAncestors(for: dirURL)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: dirURL.path, detail: error.localizedDescription)
        }
        _ = try validateManagedPathAncestors(for: dirURL)
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: dirURL.path)
    }

}
