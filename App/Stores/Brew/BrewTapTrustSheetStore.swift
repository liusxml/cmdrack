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

    @ObservationIgnored private let manager: BrewTapAndTrustManager
    @ObservationIgnored private let router: CommandExecutionRouter

    init(appState: AppShellState) {
        self.manager = BrewTapAndTrustManager(paths: appState.paths)
        self.router = CommandExecutionRouter(
            paths: appState.paths,
            pipeRunner: appState.commandRunner,
            coordinator: appState.engineCoordinator,
            eventBus: appState.eventBus
        )
    }

    var taps: [BrewTapRecord] {
        tapsState.value ?? []
    }

    var canAddTap: Bool {
        !newTapName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isPerformingAction
    }

    func loadTaps() {
        tapsState.beginLoading()
        errorMessage = nil
        do {
            let manifest = try manager.loadTrustManifest()
            trustManifest = manifest
            let scanned = try manager.scanInstalledTaps(manifest: manifest)
            tapsState.succeed(scanned)
        } catch {
            errorMessage = error.localizedDescription
            tapsState.fail(message: error.localizedDescription)
        }
    }

    func addTap() async {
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
        await executeDescriptor(title: "brew untap \(tapName)") {
            try manager.untapDescriptor(tap: tapName)
        }
    }

    func trust(target: String, kind: BrewTrustKind) async {
        await executeDescriptor(title: "brew trust \(kind.cliFlag) \(target)") {
            try manager.trustDescriptor(target: target, kind: kind)
        }
    }

    func untrust(target: String, kind: BrewTrustKind) async {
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
        guard !isPerformingAction else { return }
        isPerformingAction = true
        errorMessage = nil
        statusMessage = nil
        defer { isPerformingAction = false }

        do {
            let descriptor = try build()
            _ = try await router.execute(descriptor, taskTitle: title)
            onSuccess?()
            statusMessage = String(
                localized: "brewops.taps.action.completed",
                defaultValue: "Tap operation completed.",
                table: "BrewOps"
            )
            loadTaps()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
