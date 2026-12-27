public import Foundation

// MARK: - Shell, Proxy, Quick Launch & Workspace Models

public struct ProxyConfig: Codable, Sendable, Equatable {
    public let mode: ProxyMode
    public let httpProxy: String?
    public let httpsProxy: String?
    public let allProxy: String?
    public let noProxy: String?

    public init(
        mode: ProxyMode,
        httpProxy: String? = nil,
        httpsProxy: String? = nil,
        allProxy: String? = nil,
        noProxy: String? = nil
    ) {
        self.mode = mode
        self.httpProxy = httpProxy
        self.httpsProxy = httpsProxy
        self.allProxy = allProxy
        self.noProxy = noProxy
    }
}

public struct LaunchAlias: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let alias: String
    public let targetPath: String
    public let bundleID: String?
    public let caskToken: String?
    public let origin: LaunchAliasOrigin
    public let enabled: Bool
    public let syncTerminalFunc: Bool
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        alias: String,
        targetPath: String,
        bundleID: String? = nil,
        caskToken: String? = nil,
        origin: LaunchAliasOrigin,
        enabled: Bool = true,
        syncTerminalFunc: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.alias = alias
        self.targetPath = targetPath
        self.bundleID = bundleID
        self.caskToken = caskToken
        self.origin = origin
        self.enabled = enabled
        self.syncTerminalFunc = syncTerminalFunc
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct InstalledAppRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let bundleID: String?
    public let version: String?

    public init(name: String, path: String, bundleID: String? = nil, version: String? = nil) {
        self.name = name
        self.path = path
        self.bundleID = bundleID
        self.version = version
    }
}

public struct ShellEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: ShellEntryKind
    public let name: String
    public let value: String
    public let presetID: String?
    public let enabled: Bool
    public let sortOrder: Int

    public init(
        id: String = UUID().uuidString,
        kind: ShellEntryKind,
        name: String,
        value: String,
        presetID: String? = nil,
        enabled: Bool = true,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.value = value
        self.presetID = presetID
        self.enabled = enabled
        self.sortOrder = sortOrder
    }
}

public struct RecentProjectRecord: Codable, Sendable, Equatable {
    public let path: String
    public let lastOpenedAt: Date

    public init(path: String, lastOpenedAt: Date = Date()) {
        self.path = path
        self.lastOpenedAt = lastOpenedAt
    }
}
