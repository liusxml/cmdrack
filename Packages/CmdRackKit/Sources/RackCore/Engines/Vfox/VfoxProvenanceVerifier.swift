import CryptoKit
public import Foundation
import System

public enum VfoxPluginSourceKind: String, Codable, Sendable, Equatable {
    case official
    case custom
}

public struct VfoxPluginProvenanceRecord: Codable, Sendable, Equatable {
    public let pluginName: String
    public let sourceKind: VfoxPluginSourceKind
    public let sourceURL: String?
    public let trustedTreeSHA256: String?
    public let verifiedAt: Date

    public init(
        pluginName: String,
        sourceKind: VfoxPluginSourceKind,
        sourceURL: String? = nil,
        trustedTreeSHA256: String? = nil,
        verifiedAt: Date = Date()
    ) {
        self.pluginName = pluginName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.sourceKind = sourceKind
        self.sourceURL = sourceURL
        self.trustedTreeSHA256 = trustedTreeSHA256
        self.verifiedAt = verifiedAt
    }
}

/// Abstract provenance store so `state.db` v2 (`vfox_plugin_provenance`) can plug in cleanly
/// once Slice 1.2 merges without coupling `VfoxProvenanceVerifier` to `DatabaseManager`.
public protocol VfoxProvenanceStoring: Sendable {
    func record(for pluginName: String) throws(RackError) -> VfoxPluginProvenanceRecord?
    func upsert(_ record: VfoxPluginProvenanceRecord) throws(RackError)
    func delete(pluginName: String) throws(RackError)
    func allRecords() throws(RackError) -> [VfoxPluginProvenanceRecord]
}

/// Atomic `0o600` JSON file adapter protected by `PathSyncLockTable`.
public struct FileVfoxProvenanceStore: VfoxProvenanceStoring, Sendable {
    public let storageURL: URL

    public init(storageURL: URL) { self.storageURL = storageURL }

    public func record(for pluginName: String) throws(RackError) -> VfoxPluginProvenanceRecord? {
        let key = pluginName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        return try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            try loadUnlocked()[key]
        }
    }

    public func upsert(_ record: VfoxPluginProvenanceRecord) throws(RackError) {
        let key = record.pluginName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var map = try loadUnlocked()
            map[key] = record
            try persistUnlocked(map)
        }
    }

    public func delete(pluginName: String) throws(RackError) {
        let key = pluginName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            var map = try loadUnlocked()
            guard map.removeValue(forKey: key) != nil else { return }
            try persistUnlocked(map)
        }
    }

    public func allRecords() throws(RackError) -> [VfoxPluginProvenanceRecord] {
        try PathSyncLockTable.shared.withLock(for: storageURL) { () throws(RackError) in
            let map = try loadUnlocked()
            return map.keys.sorted().compactMap { map[$0] }
        }
    }

    private func loadUnlocked() throws(RackError) -> [String: VfoxPluginProvenanceRecord] {
        let status = try UnsafeDarwinBridge.inspectPathStrict(storageURL.path)
        guard status.exists else { return [:] }
        if status.isSymlink { throw VfoxProvenanceVerifier.symlinkError(at: storageURL) }
        let data = try VfoxProvenanceVerifier.mapIO(path: storageURL.path) { try Data(contentsOf: storageURL) }
        return try VfoxProvenanceVerifier.mapJSON(source: storageURL.lastPathComponent) {
            try ActionPlan.makeJSONDecoder().decode([String: VfoxPluginProvenanceRecord].self, from: data)
        }
    }

    private func persistUnlocked(_ map: [String: VfoxPluginProvenanceRecord]) throws(RackError) {
        let parent = storageURL.deletingLastPathComponent()
        let status = try UnsafeDarwinBridge.inspectPathStrict(parent.path)
        if status.exists, status.isSymlink { throw VfoxProvenanceVerifier.symlinkError(at: parent) }
        try VfoxProvenanceVerifier.mapIO(path: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let encoded = try VfoxProvenanceVerifier.mapJSON(source: storageURL.lastPathComponent) {
            try ActionPlan.makeJSONEncoder().encode(map)
        }
        try UnsafeDarwinBridge.createSecureFileAtomically(
            atPath: storageURL.path, permissions: 0o600, contents: encoded)
    }
}

/// Fail-Closed `tree_sha256` verifier gating every plugin-loading `vfox` subprocess.
public struct VfoxProvenanceVerifier: Sendable {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    public let paths: AppPaths
    public let store: any VfoxProvenanceStoring
    private let nowProvider: @Sendable () -> Date

    public init(
        paths: AppPaths,
        store: any VfoxProvenanceStoring,
        nowProvider: @escaping @Sendable () -> Date = Date.init
    ) {
        self.paths = paths
        self.store = store
        self.nowProvider = nowProvider
    }

    /// Computes a deterministic SHA-256 tree hash via iterative `lstat(2)` + `O_NOFOLLOW` traversal.
    /// Rejects any symbolic link, ignores `.DS_Store`, and sorts paths in UTF-8 lexicographical order.
    public static func computeTreeSHA256(pluginDirURL: URL) throws(RackError) -> String {
        let rootStatus = try UnsafeDarwinBridge.inspectPathStrict(pluginDirURL.path)
        guard rootStatus.exists else { throw .vfoxPluginNotInstalled(plugin: pluginDirURL.lastPathComponent) }
        if rootStatus.isSymlink { throw symlinkError(at: pluginDirURL) }
        guard (try? pluginDirURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw .ioError(path: pluginDirURL.path, detail: "Expected a plugin directory.")
        }

        var entries: [(path: String, fileURL: URL?)] = []
        var stack: [(dirURL: URL, prefix: String)] = [(pluginDirURL, "")]
        while let current = stack.popLast() {
            let children = try listDirectory(current.dirURL)
            for child in children where child.lastPathComponent != ".DS_Store" {
                let status = try UnsafeDarwinBridge.inspectPathStrict(child.path)
                guard status.exists else { continue }
                if status.isSymlink { throw symlinkError(at: child) }
                let rel =
                    current.prefix.isEmpty ? child.lastPathComponent : "\(current.prefix)/\(child.lastPathComponent)"
                let values = try mapIO(path: child.path) {
                    try child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
                }
                if values.isDirectory == true {
                    entries.append((rel, nil))
                    stack.append((child, rel))
                } else if values.isRegularFile == true {
                    entries.append((rel, child))
                }
            }
        }

        entries.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        var hasher = SHA256()
        for entry in entries {
            hasher.update(data: [entry.fileURL == nil ? 0x44 : 0x46])
            updateLengthPrefixed(Data(entry.path.utf8), into: &hasher)
            if let fileURL = entry.fileURL {
                updateLengthPrefixed(try readRegularFileNoFollow(at: fileURL), into: &hasher)
            }
        }
        return String(
            decoding: hasher.finalize().flatMap { [hexDigits[Int($0 >> 4)], hexDigits[Int($0 & 0x0F)]] }, as: UTF8.self)
    }

    /// Resolves `plugin` across `$VFOX_HOME/plugin/<sdk>` and legacy `~/.version-fox/plugin/<sdk>`.
    public func resolvePluginDirectory(for plugin: String) throws(RackError) -> URL {
        guard Self.isValidSingleComponentPluginName(plugin) else {
            throw validationError(command: "vfox-provenance", detail: "Invalid plugin identifier.")
        }
        for root in [paths.vfoxPluginsDirURL, paths.vfoxLegacyPluginsDirURL] {
            let rootStatus = try UnsafeDarwinBridge.inspectPathStrict(root.path)
            guard rootStatus.exists else { continue }
            if rootStatus.isSymlink { throw Self.symlinkError(at: root) }
            let candidate = root.appendingPathComponent(plugin, isDirectory: true)
            let candidateStatus = try UnsafeDarwinBridge.inspectPathStrict(candidate.path)
            if candidateStatus.exists {
                if candidateStatus.isSymlink { throw Self.symlinkError(at: candidate) }
                return candidate
            }
        }
        throw .vfoxPluginNotInstalled(plugin: plugin)
    }

    internal static func isValidSingleComponentPluginName(_ plugin: String) -> Bool {
        PlanOperation.isValidTarget(plugin)
            && !plugin.contains("/")
            && !plugin.contains("\\")
            && plugin != "."
            && plugin != ".."
    }

    /// Fail-closed verification ensuring stored `trustedTreeSHA256` matches the live plugin directory.
    @discardableResult
    public func verifyTrustedForAutoExecution(plugin: String, pluginDirectory: URL? = nil) throws(RackError) -> String {
        let dirURL: URL = if let pluginDirectory { pluginDirectory } else { try resolvePluginDirectory(for: plugin) }
        guard let record = try store.record(for: plugin) else {
            throw validationError(
                command: "vfox-provenance:\(plugin)", detail: "Plugin '\(plugin)' has no verified provenance record.")
        }
        guard let expected = record.trustedTreeSHA256, !expected.isEmpty else {
            throw validationError(
                command: "vfox-provenance:\(plugin)",
                detail: "Plugin '\(plugin)' (\(record.sourceKind.rawValue)) is not yet trusted.")
        }
        let liveHash = try Self.computeTreeSHA256(pluginDirURL: dirURL)
        guard liveHash == expected.lowercased() else {
            throw validationError(
                command: "vfox-provenance:\(plugin)", detail: "Plugin '\(plugin)' tree SHA-256 mismatch.")
        }
        return liveHash
    }

    /// Verifies every installed plugin directory across primary and legacy `vfox` plugin roots,
    /// without skipping duplicate plugin names across distinct roots.
    public func verifyAllInstalledPlugins() throws(RackError) {
        var seenRoots: Set<String> = []
        for root in [paths.vfoxPluginsDirURL, paths.vfoxLegacyPluginsDirURL] {
            guard seenRoots.insert(root.standardizedFileURL.path).inserted else { continue }
            let rootStatus = try UnsafeDarwinBridge.inspectPathStrict(root.path)
            guard rootStatus.exists else { continue }
            if rootStatus.isSymlink { throw Self.symlinkError(at: root) }
            let items = try Self.listDirectory(root).sorted { $0.lastPathComponent < $1.lastPathComponent }
            for item in items where item.lastPathComponent != ".DS_Store" {
                let status = try UnsafeDarwinBridge.inspectPathStrict(item.path)
                if status.isSymlink { throw Self.symlinkError(at: item) }
                guard (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                _ = try verifyTrustedForAutoExecution(plugin: item.lastPathComponent, pluginDirectory: item)
            }
        }
    }

    public func recordCustomSourceBeforeAdd(plugin: String, sourceURL: String) throws(RackError) {
        try store.upsert(
            VfoxPluginProvenanceRecord(
                pluginName: plugin, sourceKind: .custom, sourceURL: sourceURL, verifiedAt: nowProvider())
        )
    }

    @discardableResult
    public func trustInstalledPlugin(
        plugin: String,
        sourceKind: VfoxPluginSourceKind,
        sourceURL: String? = nil,
        pluginDirectory: URL? = nil
    ) throws(RackError) -> String {
        let dirURL: URL = if let pluginDirectory { pluginDirectory } else { try resolvePluginDirectory(for: plugin) }
        let treeHash = try Self.computeTreeSHA256(pluginDirURL: dirURL)
        try store.upsert(
            VfoxPluginProvenanceRecord(
                pluginName: plugin, sourceKind: sourceKind, sourceURL: sourceURL,
                trustedTreeSHA256: treeHash, verifiedAt: nowProvider()
            )
        )
        return treeHash
    }

    private static func listDirectory(_ url: URL) throws(RackError) -> [URL] {
        try mapIO(path: url.path) {
            try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [])
        }
    }

    private static func readRegularFileNoFollow(at url: URL) throws(RackError) -> Data {
        let fd: FileDescriptor
        do {
            fd = try FileDescriptor.open(
                FilePath(url.path), .readOnly, options: [.noFollow, .closeOnExec], retryOnInterrupt: true)
        } catch let errno as Errno where errno == .tooManySymbolicLinkLevels {
            throw symlinkError(at: url)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        defer { try? fd.close() }
        return try mapIO(path: url.path) {
            try FileHandle(fileDescriptor: fd.rawValue, closeOnDealloc: false).readToEnd() ?? Data()
        }
    }

    private static func updateLengthPrefixed(_ data: Data, into hasher: inout SHA256) {
        let n = UInt64(data.count)
        hasher.update(data: (0..<8).map { UInt8((n >> ((7 - $0) * 8)) & 0xFF) })
        hasher.update(data: data)
    }

    private func validationError(command: String, detail: String) -> RackError {
        .commandFailed(command: command, exitCode: CLIExitCode.validationError.rawValue, stderrSummary: detail)
    }

    fileprivate static func mapIO<T>(path: String, _ body: () throws -> T) throws(RackError) -> T {
        do { return try body() } catch { throw .ioError(path: path, detail: error.localizedDescription) }
    }

    fileprivate static func mapJSON<T>(source: String, _ body: () throws -> T) throws(RackError) -> T {
        do { return try body() } catch { throw .jsonDecodeFailed(source: source, detail: error.localizedDescription) }
    }

    fileprivate static func symlinkError(at url: URL) -> RackError {
        let target = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? "<unknown>"
        return .configSymlinkDetected(path: url.path, target: target)
    }
}
