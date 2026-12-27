import Foundation
import Observation
import RackCore

/// Tier 3B transient `@Observable @MainActor` store for `ConfigRollbackSheet`.
/// Held strictly inside `@State private var` so dismissal releases memory immediately.
@Observable
@MainActor
final class ConfigRollbackSheetStore {
    var snapshots: [ConfigSnapshotFile] = []
    var selectedSnapshotID: String? {
        didSet {
            guard selectedSnapshotID != oldValue else { return }
            loadDiffPreview()
        }
    }
    var diffPreview: TextChangePreview?
    var isRestoring = false
    var statusMessage: String?
    var errorMessage: String?

    @ObservationIgnored private let paths: AppPaths
    @ObservationIgnored private let commandRunner: any CommandRunning
    @ObservationIgnored private let eventBus: RackEventBus

    init(appState: AppShellState) {
        self.paths = appState.paths
        self.commandRunner = appState.commandRunner
        self.eventBus = appState.eventBus
    }

    var selectedSnapshot: ConfigSnapshotFile? {
        guard let selectedSnapshotID else { return nil }
        return snapshots.first { $0.id == selectedSnapshotID }
    }

    var canRestore: Bool {
        selectedSnapshot != nil && diffPreview?.hasChanges == true && !isRestoring
    }

    func loadSnapshots() {
        errorMessage = nil
        snapshots = ConfigSnapshotStore.listSnapshots(inBackupsDir: paths.backupsDirURL)
        if let current = selectedSnapshotID, snapshots.contains(where: { $0.id == current }) {
            loadDiffPreview()
        } else {
            selectedSnapshotID = snapshots.first?.id
        }
    }

    func liveURL(for snapshot: ConfigSnapshotFile) -> URL? {
        switch snapshot.fileName {
        case "shell.zsh":
            paths.managedShellFileURL
        case ".zshrc":
            paths.targetZshrcURL
        case ".zshenv":
            paths.targetZshenvURL
        case ".zprofile":
            paths.targetZprofileURL
        case "brew.env":
            paths.authoritativeBrewEnvURL
        case "config.yaml":
            paths.vfoxConfigFileURL
        default:
            nil
        }
    }

    func loadDiffPreview() {
        diffPreview = nil
        statusMessage = nil
        guard let snapshot = selectedSnapshot, let target = liveURL(for: snapshot) else { return }
        do {
            diffPreview = try ConfigSnapshotStore.previewDiff(snapshotFileURL: snapshot.fileURL, liveURL: target)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func restoreSelectedSnapshot() async {
        guard let snapshot = selectedSnapshot, let target = liveURL(for: snapshot), !isRestoring else { return }
        isRestoring = true
        errorMessage = nil
        statusMessage = nil
        defer { isRestoring = false }

        do {
            _ = try await ConfigSnapshotStore.restoreSnapshot(
                snapshot, to: target, paths: paths, commandRunner: commandRunner, eventBus: eventBus
            )
            statusMessage = String(
                localized: "brewops.rollback.action.restored",
                defaultValue: "Restored configuration snapshot safely after validation.",
                table: "BrewOps"
            )
            loadSnapshots()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
