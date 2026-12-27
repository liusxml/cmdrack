import Foundation

// MARK: - Internal Concurrency Helpers

internal actor VfoxAvailableSingleFlight {
    internal var inFlight: [String: Task<Result<[VfoxAvailableVersionDTO], RackError>, Never>] = [:]
    internal let onJoin: (@Sendable (_ key: String, _ joinedExisting: Bool) async -> Void)?

    init(onJoin: (@Sendable (_ key: String, _ joinedExisting: Bool) async -> Void)? = nil) {
        self.onJoin = onJoin
    }

    func run(
        key: String,
        operation: @escaping @Sendable () async throws(RackError) -> [VfoxAvailableVersionDTO]
    ) async throws(RackError) -> [VfoxAvailableVersionDTO] {
        let task: Task<Result<[VfoxAvailableVersionDTO], RackError>, Never>
        let joinedExisting: Bool
        if let existing = inFlight[key] {
            task = existing
            joinedExisting = true
        } else {
            let created = Task<Result<[VfoxAvailableVersionDTO], RackError>, Never> {
                do throws(RackError) {
                    return .success(try await operation())
                } catch {
                    return .failure(error)
                }
            }
            inFlight[key] = created
            task = created
            joinedExisting = false
        }

        if let onJoin {
            await onJoin(key, joinedExisting)
        }

        let outcome = await task.value
        if inFlight[key] == task {
            inFlight.removeValue(forKey: key)
        }

        switch outcome {
        case let .success(versions):
            return versions
        case let .failure(error):
            throw error
        }
    }
}

internal enum VfoxCustomSourceLookup: Sendable, Equatable {
    case known(Bool)
    case unknown
}

/// Helper registries synchronizing small CmdRack metadata files (`vfox_custom_plugins.json`,
/// `vfox_pending_global.json`) across distinct `VfoxService` instances via `PathSyncLockTable.shared`.
internal struct VfoxCustomSourceRegistry: Sendable {
    let storageURL: URL

    func markCustomSource(plugin: String) throws(RackError) {
        let normalized = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }

        try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var current = try loadStrictUnlocked()
            current.insert(normalized)
            try persistUnlocked(current)
        }
    }

    func clearCustomSource(plugin: String) {
        let normalized = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return }
        try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var current = try loadStrictUnlocked()
            guard current.remove(normalized) != nil else { return }
            try persistUnlocked(current)
        }
    }

    func lookup(plugin: String) -> VfoxCustomSourceLookup {
        let normalized = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return .known(false) }
        do throws(RackError) {
            let current = try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
                try loadStrictUnlocked()
            }
            return .known(current.contains(normalized))
        } catch {
            return .unknown
        }
    }

    func allCustomPlugins() -> Set<String> {
        (try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            try loadStrictUnlocked()
        }) ?? []
    }

    internal func loadStrictUnlocked() throws(RackError) -> Set<String> {
        let status = try UnsafeDarwinBridge.inspectPathStrict(storageURL.path)
        guard status.exists else {
            return []
        }
        if status.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: storageURL.path)) ?? ""
            throw .configSymlinkDetected(path: storageURL.path, target: target)
        }
        let data: Data
        do {
            data = try Data(contentsOf: storageURL)
        } catch {
            throw .ioError(path: storageURL.path, detail: error.localizedDescription)
        }
        do {
            let decoded = try JSONDecoder().decode([String].self, from: data)
            return Set(decoded.map { $0.lowercased() })
        } catch {
            throw .jsonDecodeFailed(source: storageURL.lastPathComponent, detail: error.localizedDescription)
        }
    }

    internal func persistUnlocked(_ plugins: Set<String>) throws(RackError) {
        let parentDir = storageURL.deletingLastPathComponent()
        let parentStatus = try UnsafeDarwinBridge.inspectPathStrict(parentDir.path)
        if parentStatus.exists && parentStatus.isSymlink {
            let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: parentDir.path)) ?? ""
            throw .configSymlinkDetected(path: parentDir.path, target: target)
        }
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: parentDir.path, detail: error.localizedDescription)
        }
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(plugins.sorted())
        } catch {
            throw .jsonDecodeFailed(source: storageURL.lastPathComponent, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: storageURL.path,
            permissions: 0o600,
            contents: encoded,
            fsyncBeforeRename: true
        )
    }
}

internal struct VfoxPendingGlobalRegistry: Sendable {
    let storageURL: URL

    func pendingVersion(for plugin: String) -> String? {
        let key = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            try loadUnlocked()[key]
        }
    }

    func setPending(plugin: String, version: String) {
        let key = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var map = try loadUnlocked()
            map[key] = version
            try persistUnlocked(map)
        }
    }

    func clearPending(plugin: String) {
        let key = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        try? PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var map = try loadUnlocked()
            guard map.removeValue(forKey: key) != nil else { return }
            try persistUnlocked(map)
        }
    }

    internal func loadUnlocked() throws(RackError) -> [String: String] {
        let status = try UnsafeDarwinBridge.inspectPathStrict(storageURL.path)
        guard status.exists, !status.isSymlink else { return [:] }
        guard let data = try? Data(contentsOf: storageURL),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    internal func persistUnlocked(_ map: [String: String]) throws(RackError) {
        let parentDir = storageURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: parentDir.path, detail: error.localizedDescription)
        }
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(map)
        } catch {
            throw .jsonDecodeFailed(source: storageURL.lastPathComponent, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: storageURL.path,
            permissions: 0o600,
            contents: encoded,
            fsyncBeforeRename: true
        )
    }
}
