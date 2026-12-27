public import Foundation

public struct VfoxDiskInventorySnapshot: Sendable, Equatable {
    public let installedPlugins: [String]
    public let cacheRootURL: URL
    public let sdksRootURL: URL
    public let sdkRecords: [VfoxInstalledSDKRecord]
    public let projectBindings: [String: String]
    public let skippedTCCProjectPath: String?
    public let isVolumeDisconnected: Bool

    public init(
        installedPlugins: [String],
        cacheRootURL: URL,
        sdksRootURL: URL,
        sdkRecords: [VfoxInstalledSDKRecord],
        projectBindings: [String: String] = [:],
        skippedTCCProjectPath: String? = nil,
        isVolumeDisconnected: Bool = false
    ) {
        self.installedPlugins = installedPlugins
        self.cacheRootURL = cacheRootURL
        self.sdksRootURL = sdksRootURL
        self.sdkRecords = sdkRecords
        self.projectBindings = projectBindings
        self.skippedTCCProjectPath = skippedTCCProjectPath
        self.isVolumeDisconnected = isVolumeDisconnected
    }
}

/// 100% pure-Swift `vfox 1.1.1` disk inventory scanner (zero Lua, zero subprocesses, zero `unsafe`).
///
/// Honors verified `vfox 1.1.1` path invariants:
/// - `$VFOX_HOME` relocates `plugin/` and `cache/` only.
/// - `storage.sdkPath` in fixed `$HOME/.vfox/config.yaml` relocates `cache/` (installed archives) only;
///   `$HOME/.vfox/sdks` and `$HOME/.vfox/config.yaml` remain fixed.
/// - Strictly refuses to scan TCC-protected project directories (`~/Desktop`, `~/Documents`,
///   `~/Downloads`, and cloud-drive mounts).
public struct VfoxDiskInventoryScanner: Sendable {
    public let paths: AppPaths
    private let volumeOnlineChecker: @Sendable (String) -> Bool

    public init(
        paths: AppPaths,
        volumeOnlineChecker: @escaping @Sendable (String) -> Bool = UnsafeDarwinBridge.isExternalStoragePathOnline(_:)
    ) {
        self.paths = paths
        self.volumeOnlineChecker = volumeOnlineChecker
    }

    @discardableResult
    public func scanAndPersist(
        snapshotRepo: VfoxSnapshotRepo,
        projectDirectory: URL? = nil
    ) throws(RackError) -> VfoxDiskInventorySnapshot {
        let snapshot = scan(projectDirectory: projectDirectory)
        // Freeze cached vfox_installed_sdks read-only when external SDK storage is disconnected.
        guard !snapshot.isVolumeDisconnected else { return snapshot }
        try snapshotRepo.replaceInstalledSDKs(snapshot.sdkRecords)
        return snapshot
    }

    public func scan(projectDirectory: URL? = nil) -> VfoxDiskInventorySnapshot {
        let configuredSDKPath = readConfiguredSDKPath()
        let vfoxHomeCache = paths.vfoxPluginsDirURL
            .deletingLastPathComponent()
            .appendingPathComponent("cache", isDirectory: true)
        let cacheRootURL: URL =
            if let configuredSDKPath {
                AppPaths.expandTilde(configuredSDKPath, homeDirectoryURL: paths.homeDirectoryURL)
            } else {
                vfoxHomeCache
            }
        let sdksRootURL = paths.vfoxConfigRootDirURL.appendingPathComponent("sdks", isDirectory: true)

        if !volumeOnlineChecker(cacheRootURL.path) {
            return VfoxDiskInventorySnapshot(
                installedPlugins: scanPluginNames(),
                cacheRootURL: cacheRootURL,
                sdksRootURL: sdksRootURL,
                sdkRecords: [],
                projectBindings: [:],
                skippedTCCProjectPath: nil,
                isVolumeDisconnected: true
            )
        }

        var skippedTCCPath: String?
        var projectBindings: [String: String] = [:]
        if let projectDirectory {
            let normalized = projectDirectory.standardizedFileURL
            if Self.isTCCProtectedPath(normalized, homeDirectoryURL: paths.homeDirectoryURL) {
                skippedTCCPath = normalized.path
            } else {
                projectBindings = Self.readProjectVersionBindings(in: normalized)
            }
        }

        let installedPlugins = scanPluginNames()
        let globalActiveBySDK = scanGlobalActiveSymlinks(in: sdksRootURL)

        var cacheRoots: [URL] = [cacheRootURL]
        for candidate in [
            vfoxHomeCache,
            paths.vfoxConfigRootDirURL.appendingPathComponent("cache", isDirectory: true),
            paths.vfoxLegacyPluginsDirURL.deletingLastPathComponent().appendingPathComponent(
                "cache", isDirectory: true),
        ] {
            let standardized = candidate.standardizedFileURL.path
            if !cacheRoots.contains(where: { $0.standardizedFileURL.path == standardized }) {
                cacheRoots.append(candidate)
            }
        }

        let excludedChildren: Set<String> = ["bin", "lib", "include", "share", "libexec", "man"]
        var recordsByKey: [String: VfoxInstalledSDKRecord] = [:]

        for root in cacheRoots {
            guard isRegularDirectory(root),
                let sdkDirs = try? FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            else { continue }

            for sdkDir in sdkDirs {
                let status = UnsafeDarwinBridge.inspectPath(sdkDir.path)
                guard status.exists, !status.isSymlink, isRegularDirectory(sdkDir) else { continue }
                let sdkName = sdkDir.lastPathComponent
                guard
                    let versionDirs = try? FileManager.default.contentsOfDirectory(
                        at: sdkDir,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )
                else { continue }

                for versionDir in versionDirs {
                    let vStatus = UnsafeDarwinBridge.inspectPath(versionDir.path)
                    guard vStatus.exists, !vStatus.isSymlink, isRegularDirectory(versionDir) else { continue }
                    let rawName = versionDir.lastPathComponent
                    if excludedChildren.contains(rawName.lowercased()) { continue }
                    let version = Self.stripVersionPrefix(rawName)
                    let key = "\(sdkName.lowercased())|\(version)"
                    guard recordsByKey[key] == nil else { continue }

                    let scope: String?
                    if projectBindings[sdkName.lowercased()] == version {
                        scope = "project"
                    } else if globalActiveBySDK[sdkName.lowercased()] == version
                        || globalActiveBySDK[sdkName.lowercased()] == rawName
                    {
                        scope = "global"
                    } else {
                        scope = nil
                    }

                    recordsByKey[key] = VfoxInstalledSDKRecord(
                        sdk: sdkName,
                        version: version,
                        alias: nil,
                        scope: scope,
                        path: versionDir.path
                    )
                }
            }
        }

        let sortedRecords = recordsByKey.values.sorted {
            if $0.sdk.lowercased() != $1.sdk.lowercased() {
                return $0.sdk.localizedCaseInsensitiveCompare($1.sdk) == .orderedAscending
            }
            return $0.version.compare($1.version, options: [.numeric]) == .orderedAscending
        }

        return VfoxDiskInventorySnapshot(
            installedPlugins: installedPlugins,
            cacheRootURL: cacheRootURL,
            sdksRootURL: sdksRootURL,
            sdkRecords: sortedRecords,
            projectBindings: projectBindings,
            skippedTCCProjectPath: skippedTCCPath
        )
    }

    /// Returns `true` when `url` is inside a macOS TCC-protected or cloud-drive location.
    public static func isTCCProtectedPath(_ url: URL, homeDirectoryURL: URL) -> Bool {
        let rawCandidate = url.standardizedFileURL.path.lowercased()
        let rawHome = homeDirectoryURL.standardizedFileURL.path.lowercased()
        if matchesProtectedRoot(candidate: rawCandidate, home: rawHome) {
            return true
        }
        let resolvedCandidate = url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        let resolvedHome = homeDirectoryURL.resolvingSymlinksInPath().standardizedFileURL.path.lowercased()
        return matchesProtectedRoot(candidate: resolvedCandidate, home: resolvedHome)
    }

    private static func matchesProtectedRoot(candidate: String, home: String) -> Bool {
        let protectedSuffixes = [
            "/desktop",
            "/documents",
            "/downloads",
            "/library/mobile documents",
            "/library/cloudstorage",
        ]
        return protectedSuffixes.contains { suffix in
            let root = home + suffix
            return candidate == root || candidate.hasPrefix(root + "/")
        }
    }

    /// Pure-Swift extraction of `storage.sdkPath` from `$HOME/.vfox/config.yaml` (no YAML library, ignores symlinks).
    public func readConfiguredSDKPath() -> String? {
        let configURL = paths.vfoxConfigFileURL
        let status = UnsafeDarwinBridge.inspectPath(configURL.path)
        guard status.exists, !status.isSymlink, let text = try? String(contentsOf: configURL, encoding: .utf8) else {
            return nil
        }
        return Self.parseSDKPath(fromConfigYAML: text)
    }

    static func parseSDKPath(fromConfigYAML text: String) -> String? {
        var inStorage = false
        var storageIndent = -1
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let lineStr = String(rawLine)
            let stripped = stripInlineComment(lineStr)
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let indent = lineStr.prefix(while: { $0 == " " || $0 == "\t" }).count

            if !inStorage {
                if trimmed == "storage:" {
                    inStorage = true
                    storageIndent = indent
                }
                continue
            }
            if indent <= storageIndent {
                inStorage = trimmed == "storage:"
                storageIndent = inStorage ? indent : -1
                continue
            }
            if trimmed.hasPrefix("sdkPath:") {
                let rawVal = String(trimmed.dropFirst("sdkPath:".count)).trimmingCharacters(in: .whitespaces)
                let unquoted = unquoteScalar(rawVal)
                return unquoted.isEmpty ? nil : unquoted
            }
        }
        return nil
    }

    static func readProjectVersionBindings(in projectDir: URL) -> [String: String] {
        var bindings: [String: String] = [:]
        let tomlURL = projectDir.appendingPathComponent(".vfox.toml", isDirectory: false)
        let tomlStatus = UnsafeDarwinBridge.inspectPath(tomlURL.path)
        if tomlStatus.exists, !tomlStatus.isSymlink, let content = try? String(contentsOf: tomlURL, encoding: .utf8) {
            var inTools = false
            for rawLine in content.split(whereSeparator: \.isNewline) {
                let trimmed = stripInlineComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                    inTools = trimmed == "[tools]"
                    continue
                }
                guard inTools, let eq = trimmed.firstIndex(of: "=") else { continue }
                let key = unquoteScalar(String(trimmed[..<eq])).lowercased()
                let value = unquoteScalar(String(trimmed[trimmed.index(after: eq)...]))
                if !key.isEmpty && !value.isEmpty { bindings[key] = stripVersionPrefix(value) }
            }
            return bindings
        }

        let legacyURL = projectDir.appendingPathComponent(".tool-versions", isDirectory: false)
        let legacyStatus = UnsafeDarwinBridge.inspectPath(legacyURL.path)
        if legacyStatus.exists, !legacyStatus.isSymlink,
            let content = try? String(contentsOf: legacyURL, encoding: .utf8)
        {
            for rawLine in content.split(whereSeparator: \.isNewline) {
                let trimmed = stripInlineComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2 {
                    bindings[String(parts[0]).lowercased()] = stripVersionPrefix(String(parts[1]))
                }
            }
        }
        return bindings
    }

    // MARK: - Private Helpers

    private func scanPluginNames() -> [String] {
        var names: Set<String> = []
        for dir in [paths.vfoxPluginsDirURL, paths.vfoxLegacyPluginsDirURL] {
            guard isRegularDirectory(dir),
                let entries = try? FileManager.default.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            else { continue }
            for entry in entries {
                let status = UnsafeDarwinBridge.inspectPath(entry.path)
                guard status.exists, !status.isSymlink, isRegularDirectory(entry) else { continue }
                names.insert(entry.lastPathComponent)
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func scanGlobalActiveSymlinks(in sdksRootURL: URL) -> [String: String] {
        guard isRegularDirectory(sdksRootURL),
            let entries = try? FileManager.default.contentsOfDirectory(
                at: sdksRootURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        else { return [:] }
        var map: [String: String] = [:]
        for entry in entries {
            let status = UnsafeDarwinBridge.inspectPath(entry.path)
            guard status.exists, status.isSymlink,
                let dest = try? UnsafeDarwinBridge.readSymlinkDestination(atPath: entry.path)
            else { continue }
            let leaf = URL(fileURLWithPath: dest).lastPathComponent
            map[entry.lastPathComponent.lowercased()] = Self.stripVersionPrefix(leaf)
        }
        return map
    }

    private func isRegularDirectory(_ url: URL) -> Bool {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        guard status.exists, !status.isSymlink else { return false }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func stripVersionPrefix(_ raw: String) -> String {
        raw.hasPrefix("v-") && raw.count > 2 ? String(raw.dropFirst(2)) : raw
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var result = ""
        for ch in line {
            if ch == "'" && !inDouble { inSingle.toggle() }
            if ch == "\"" && !inSingle { inDouble.toggle() }
            if ch == "#" && !inSingle && !inDouble { break }
            result.append(ch)
        }
        return result
    }

    private static func unquoteScalar(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2,
            (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
                || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))
        {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }
}
