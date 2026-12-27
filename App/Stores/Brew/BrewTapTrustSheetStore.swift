import Foundation
import Observation
import RackCore

/// Tier 3B transient `@Observable @MainActor` store for `BrewTapTrustSheet`.
/// Held strictly inside `@State private var` so dismissal releases state immediately.
@Observable
@MainActor
final class BrewTapTrustSheetStore {
    var tapsState: LoadableState<[BrewTapRecord]> = .idle
    var trustManifest = BrewTrustManifest()
    var newTapName = ""
    var newTapRemoteURL = ""
    var isPerformingAction = false
    var statusMessage: String?
    var errorMessage: String?

    @ObservationIgnored private weak var appState: AppShellState?
    @ObservationIgnored private var manager: BrewTapAndTrustManager?
    @ObservationIgnored private var loadGeneration: UInt64 = 0

    init() {}

    func configureIfNeeded(appState: AppShellState) {
        guard self.appState !== appState else { return }
        self.appState = appState
        self.manager = BrewTapAndTrustManager(paths: appState.paths)
    }

    var taps: [BrewTapRecord] {
        tapsState.value ?? []
    }

    var canAddTap: Bool {
        !newTapName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isPerformingAction
    }

    func loadTaps(preserveStatus: Bool = false) async {
        guard let manager else { return }
        loadGeneration &+= 1
        let expectedGeneration = loadGeneration
        tapsState.beginLoading()
        errorMessage = nil
        if !preserveStatus {
            statusMessage = nil
        }

        let outcome = await Task.detached(priority: .userInitiated) {
            () -> Result<(BrewTrustManifest, [BrewTapRecord]), RackError> in
            do throws(RackError) {
                let manifest = try manager.loadTrustManifest()
                let scanned = try manager.scanInstalledTaps(manifest: manifest)
                return .success((manifest, scanned))
            } catch {
                return .failure(error)
            }
        }.value

        guard !Task.isCancelled, loadGeneration == expectedGeneration else { return }
        switch outcome {
        case let .success((manifest, scanned)):
            trustManifest = manifest
            tapsState.succeed(scanned)
        case let .failure(error):
            errorMessage = error.localizedDescription
            tapsState.fail(message: error.localizedDescription)
        }
    }

    func addTap() async {
        guard let manager else { return }
        let tap = newTapName.trimmingCharacters(in: .whitespacesAndNewlines)
        let remote = newTapRemoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tap.isEmpty, !isPerformingAction else { return }
        await executeDescriptor(title: "brew tap \(tap)") {
            try manager.tapDescriptor(tap: tap, remoteURL: remote.isEmpty ? nil : remote)
        } onSuccess: {
            self.newTapName = ""
            self.newTapRemoteURL = ""
        }
    }

    func untap(_ tapName: String) async {
        guard let manager else { return }
        await executeDescriptor(title: "brew untap \(tapName)") {
            try manager.untapDescriptor(tap: tapName)
        }
    }

    func trust(target: String, kind: BrewTrustKind) async {
        guard let manager else { return }
        await executeDescriptor(title: "brew trust \(kind.cliFlag) \(target)") {
            try manager.trustDescriptor(target: target, kind: kind)
        }
    }

    func untrust(target: String, kind: BrewTrustKind) async {
        guard let manager else { return }
        await executeDescriptor(title: "brew untrust \(kind.cliFlag) \(target)") {
            try manager.untrustDescriptor(target: target, kind: kind)
        }
    }

    func copyCLI(_ command: String) {
        RackPasteboard.copy(command)
        statusMessage = String(
            localized: "brewops.common.copied",
            defaultValue: "Copied CLI command.",
            table: "BrewOps"
        )
    }

    private func executeDescriptor(
        title: String,
        build: () throws -> TypedCommandDescriptor,
        onSuccess: (() -> Void)? = nil
    ) async {
        guard let appState, !isPerformingAction else { return }
        isPerformingAction = true
        errorMessage = nil
        statusMessage = nil
        defer { isPerformingAction = false }

        do {
            let descriptor = try build()
            _ = try await appState.commandExecutionRouter.execute(descriptor, taskTitle: title)
            onSuccess?()
            statusMessage = String(
                localized: "brewops.taps.action.completed",
                defaultValue: "Tap operation completed.",
                table: "BrewOps"
            )
            await loadTaps(preserveStatus: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
