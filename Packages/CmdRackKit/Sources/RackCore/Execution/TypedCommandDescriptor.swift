public import Foundation

public enum CommandIntentKind: String, Sendable, Equatable {
    case readOnly
    case dryRun
    case mutation
}

public enum ExecutionLane: String, Sendable, Equatable {
    case laneARead
    case laneAWrite
    case laneBPTY
}

public enum DryRunCapability: Sendable, Equatable {
    case nativeFlag(String)
    case synthesized
    case unsupported

    public var flag: String? {
        if case let .nativeFlag(flag) = self {
            return flag
        }
        return nil
    }
}

public enum ExternalLockTarget: Sendable, Equatable, Hashable {
    case brewUpdate
    case brewFormula(String)
    case brewCask(String)
    case vfoxRoot
    case vfoxVersion(sdk: String, version: String)

    /// Resolves the official lock file URL for non-blocking `AdvisoryFileLock.probeExternalLock` checks.
    public func lockFileURL(paths: AppPaths, configuredSDKPath: String? = nil) -> URL {
        switch self {
        case .brewUpdate:
            paths.homebrewLocksDirURL.appendingPathComponent("update", isDirectory: false)
        case let .brewFormula(name):
            paths.homebrewLocksDirURL.appendingPathComponent("\(name).formula.lock", isDirectory: false)
        case let .brewCask(token):
            paths.homebrewLocksDirURL.appendingPathComponent("\(token).cask.lock", isDirectory: false)
        case .vfoxRoot:
            paths.vfoxConfigRootDirURL.appendingPathComponent(".root.lock", isDirectory: false)
        case let .vfoxVersion(sdk, version):
            paths.vfoxSDKsDirURL(configuredSDKPath: configuredSDKPath)
                .appendingPathComponent(sdk, isDirectory: true)
                .appendingPathComponent(".v-\(version).lock", isDirectory: false)
        }
    }
}

public struct MandatoryEnvFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let homebrewNoAutoUpdate = MandatoryEnvFlags(rawValue: 1 << 0)
    public static let homebrewNoAutoremove = MandatoryEnvFlags(rawValue: 1 << 1)
    public static let homebrewNoSudo = MandatoryEnvFlags(rawValue: 1 << 2)
    public static let homebrewDevCmdRun = MandatoryEnvFlags(rawValue: 1 << 3)
    public static let vfoxTransientHookTriad = MandatoryEnvFlags(rawValue: 1 << 4)
    public static let vfoxStripInheritedHooks = MandatoryEnvFlags(rawValue: 1 << 5)
}

public enum ReconcileTarget: String, Sendable, Equatable, Hashable {
    case brewInstalledDAG
    case brewServices
    case brewTapsAndTrust
    case vfoxInventory
    case quickLaunchAliases
    case environmentSnapshot
}

/// Compile-time structured contract for external subprocess commands, replacing ad-hoc `[String]`
/// construction so `--yes` scoping, `HOMEBREW_NO_AUTOREMOVE=1`, lock probes, and routing lanes
/// stay enforced uniformly across Homebrew and `vfox`.
public struct TypedCommandDescriptor: Sendable, Equatable {
    public let engine: EngineKind
    public let intentKind: CommandIntentKind
    public let lane: ExecutionLane
    public let executable: String
    public let arguments: [String]
    public let dryRunCapability: DryRunCapability
    public let externalLocks: [ExternalLockTarget]
    public let mandatoryEnvFlags: MandatoryEnvFlags
    public let autoYesFlag: Bool
    public let reconcileTargets: [ReconcileTarget]
    public let workingDirectory: String?
    public let acceptedExitCodes: Set<Int32>
    public let timeout: Duration
    public let requiresElevationHint: Bool

    public init(
        engine: EngineKind,
        intentKind: CommandIntentKind,
        lane: ExecutionLane,
        executable: String,
        arguments: [String],
        dryRunCapability: DryRunCapability = .unsupported,
        externalLocks: [ExternalLockTarget] = [],
        mandatoryEnvFlags: MandatoryEnvFlags = [],
        autoYesFlag: Bool = false,
        reconcileTargets: [ReconcileTarget] = [],
        workingDirectory: String? = nil,
        acceptedExitCodes: Set<Int32> = [0],
        timeout: Duration = CommandSpec.defaultTimeout,
        requiresElevationHint: Bool = false
    ) {
        self.engine = engine
        self.intentKind = intentKind
        self.lane = lane
        self.executable = executable
        self.arguments = arguments
        self.dryRunCapability = dryRunCapability
        self.externalLocks = externalLocks
        self.mandatoryEnvFlags = mandatoryEnvFlags
        self.autoYesFlag = autoYesFlag
        self.reconcileTargets = reconcileTargets
        self.workingDirectory = workingDirectory
        self.acceptedExitCodes = acceptedExitCodes
        self.timeout = timeout
        self.requiresElevationHint = requiresElevationHint
    }

    public func toCommandSpec(
        environmentAdditions: [String: String] = [:],
        environmentRemovals: Set<String> = []
    ) -> CommandSpec {
        CommandSpec(
            executablePath: executable,
            arguments: arguments,
            environmentAdditions: environmentAdditions,
            environmentRemovals: environmentRemovals,
            workingDirectory: workingDirectory,
            timeout: timeout,
            acceptedExitCodes: acceptedExitCodes,
            outputByteLimit: CommandSpec.defaultOutputByteLimit
        )
    }

    // MARK: - Homebrew Factories

    public static func brewInstall(
        paths: AppPaths,
        targets: [String],
        isCask: Bool,
        dryRun: Bool = false
    ) -> TypedCommandDescriptor {
        var args = ["install"]
        args.append(isCask ? "--cask" : "--formula")
        args.append(dryRun ? "--dry-run" : "--yes")
        args.append(contentsOf: targets)
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: dryRun ? .dryRun : .mutation,
            lane: dryRun ? .laneARead : .laneBPTY,
            executable: paths.homebrewExecutableURL.path,
            arguments: args,
            dryRunCapability: .nativeFlag("--dry-run"),
            externalLocks: targets.map { isCask ? .brewCask($0) : .brewFormula($0) },
            mandatoryEnvFlags: dryRun ? [.homebrewNoAutoUpdate, .homebrewNoSudo] : [.homebrewNoAutoUpdate],
            autoYesFlag: !dryRun,
            reconcileTargets: dryRun ? [] : [.brewInstalledDAG, .quickLaunchAliases],
            requiresElevationHint: isCask && !dryRun
        )
    }

    public static func brewUpgrade(
        paths: AppPaths,
        targets: [String],
        isCask: Bool,
        dryRun: Bool = false
    ) -> TypedCommandDescriptor {
        var args = ["upgrade"]
        args.append(isCask ? "--cask" : "--formula")
        args.append(dryRun ? "--dry-run" : "--yes")
        args.append(contentsOf: targets)
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: dryRun ? .dryRun : .mutation,
            lane: dryRun ? .laneARead : .laneBPTY,
            executable: paths.homebrewExecutableURL.path,
            arguments: args,
            dryRunCapability: .nativeFlag("--dry-run"),
            externalLocks: targets.map { isCask ? .brewCask($0) : .brewFormula($0) },
            mandatoryEnvFlags: dryRun ? [.homebrewNoAutoUpdate, .homebrewNoSudo] : [.homebrewNoAutoUpdate],
            autoYesFlag: !dryRun,
            reconcileTargets: dryRun ? [] : [.brewInstalledDAG, .quickLaunchAliases],
            requiresElevationHint: isCask && !dryRun
        )
    }

    public static func brewReinstall(
        paths: AppPaths,
        targets: [String],
        isCask: Bool
    ) -> TypedCommandDescriptor {
        var args = ["reinstall", isCask ? "--cask" : "--formula", "--yes"]
        args.append(contentsOf: targets)
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: .mutation,
            lane: .laneBPTY,
            executable: paths.homebrewExecutableURL.path,
            arguments: args,
            dryRunCapability: .unsupported,
            externalLocks: targets.map { isCask ? .brewCask($0) : .brewFormula($0) },
            mandatoryEnvFlags: [.homebrewNoAutoUpdate],
            autoYesFlag: true,
            reconcileTargets: [.brewInstalledDAG, .quickLaunchAliases],
            requiresElevationHint: isCask
        )
    }

    /// `brew uninstall` does not accept `--yes`; always injects `HOMEBREW_NO_AUTOREMOVE=1`.
    public static func brewUninstall(
        paths: AppPaths,
        targets: [String],
        isCask: Bool,
        zap: Bool = false,
        dryRun: Bool = false
    ) -> TypedCommandDescriptor {
        var args = ["uninstall"]
        args.append(isCask ? "--cask" : "--formula")
        if isCask && zap {
            args.append("--zap")
        }
        if dryRun {
            args.append("--dry-run")
        }
        args.append(contentsOf: targets)
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: dryRun ? .dryRun : .mutation,
            lane: dryRun ? .laneARead : .laneBPTY,
            executable: paths.homebrewExecutableURL.path,
            arguments: args,
            dryRunCapability: .nativeFlag("--dry-run"),
            externalLocks: targets.map { isCask ? .brewCask($0) : .brewFormula($0) },
            mandatoryEnvFlags: dryRun
                ? [.homebrewNoAutoUpdate, .homebrewNoAutoremove, .homebrewNoSudo]
                : [.homebrewNoAutoUpdate, .homebrewNoAutoremove],
            autoYesFlag: false,
            reconcileTargets: dryRun ? [] : [.brewInstalledDAG, .quickLaunchAliases],
            requiresElevationHint: isCask && !dryRun
        )
    }

    public static func brewCleanup(
        paths: AppPaths,
        targets: [String] = [],
        dryRun: Bool = false
    ) -> TypedCommandDescriptor {
        var args = ["cleanup"]
        if dryRun {
            args.append("--dry-run")
        }
        args.append(contentsOf: targets)
        return TypedCommandDescriptor(
            engine: .brew,
            intentKind: dryRun ? .dryRun : .mutation,
            lane: dryRun ? .laneARead : .laneAWrite,
            executable: paths.homebrewExecutableURL.path,
            arguments: args,
            dryRunCapability: .nativeFlag("--dry-run"),
            externalLocks: targets.map { .brewFormula($0) },
            mandatoryEnvFlags: [.homebrewNoAutoUpdate, .homebrewNoAutoremove, .homebrewNoSudo],
            autoYesFlag: false,
            reconcileTargets: dryRun ? [] : [.brewInstalledDAG]
        )
    }

    // MARK: - vfox Factories

    public static func vfoxRead(
        paths: AppPaths,
        arguments: [String],
        workingDirectory: String? = nil,
        acceptedExitCodes: Set<Int32> = [0],
        timeout: Duration = CommandSpec.defaultTimeout
    ) -> TypedCommandDescriptor {
        TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .readOnly,
            lane: .laneARead,
            executable: paths.vfoxExecutableURL.path,
            arguments: arguments,
            dryRunCapability: .unsupported,
            mandatoryEnvFlags: [.vfoxStripInheritedHooks],
            reconcileTargets: [],
            workingDirectory: workingDirectory ?? paths.homeDirectoryURL.path,
            acceptedExitCodes: acceptedExitCodes,
            timeout: timeout
        )
    }

    public static func vfoxUse(
        paths: AppPaths,
        scopeFlag: String,
        target: String,
        workingDirectory: String? = nil,
        timeout: Duration = CommandSpec.defaultTimeout
    ) -> TypedCommandDescriptor {
        let needsTriad = (scopeFlag == "-g" || scopeFlag == "-p")
        return TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["use", scopeFlag, target],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: needsTriad ? [.vfoxTransientHookTriad] : [],
            reconcileTargets: [.vfoxInventory, .environmentSnapshot],
            workingDirectory: workingDirectory ?? paths.homeDirectoryURL.path,
            timeout: timeout
        )
    }

    public static func vfoxUnuse(
        paths: AppPaths,
        scopeFlag: String,
        plugin: String,
        workingDirectory: String? = nil,
        timeout: Duration = CommandSpec.defaultTimeout
    ) -> TypedCommandDescriptor {
        let needsTriad = (scopeFlag == "-g" || scopeFlag == "-p")
        return TypedCommandDescriptor(
            engine: .vfox,
            intentKind: .mutation,
            lane: .laneAWrite,
            executable: paths.vfoxExecutableURL.path,
            arguments: ["unuse", scopeFlag, plugin],
            dryRunCapability: .unsupported,
            externalLocks: [.vfoxRoot],
            mandatoryEnvFlags: needsTriad ? [.vfoxTransientHookTriad] : [],
            reconcileTargets: [.vfoxInventory, .environmentSnapshot],
            workingDirectory: workingDirectory ?? paths.homeDirectoryURL.path,
            timeout: timeout
        )
    }
}
