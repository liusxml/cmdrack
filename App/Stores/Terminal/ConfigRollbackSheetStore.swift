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
            let keepStatus = preserveStatusOnSelectionChange
            preserveStatusOnSelectionChange = false
            loadDiffPreview(preserveStatus: keepStatus)
        }
    }
    var diffPreview: TextChangePreview?
    var isLoadingDiff = false
    var isRestoring = false
    var statusMessage: String?
    var errorMessage: String?

    @ObservationIgnored private weak var appState: AppShellState?
    @ObservationIgnored private var paths: AppPaths?
    @ObservationIgnored private var commandRunner: (any CommandRunning)?
    @ObservationIgnored private var eventBus: RackEventBus?
    @ObservationIgnored private var preserveStatusOnSelectionChange = false
    @ObservationIgnored private var diffGeneration: UInt64 = 0
    @ObservationIgnored private var listGeneration: UInt64 = 0

    init() {}

    func configureIfNeeded(appState: AppShellState) {
        guard self.appState !== appState else { return }
        self.appState = appState
        self.paths = appState.paths
        self.commandRunner = appState.commandRunner
        self.eventBus = appState.eventBus
    }

    var selectedSnapshot: ConfigSnapshotFile? {
        guard let selectedSnapshotID else { return nil }
        return snapshots.first { $0.id == selectedSnapshotID }
    }

    var canRestore: Bool {
        selectedSnapshot != nil && diffPreview?.hasChanges == true && !isRestoring && !isLoadingDiff
    }

    func loadSnapshots(preserveStatus: Bool = false) async {
        guard let paths else { return }
        listGeneration &+= 1
        let expectedListGen = listGeneration
        errorMessage = nil
        if !preserveStatus {
            statusMessage = nil
        }

        let backupsDir = paths.backupsDirURL
        let loaded = await Task.detached(priority: .userInitiated) {
            ConfigSnapshotStore.listSnapshots(inBackupsDir: backupsDir)
        }.value
        guard !Task.isCancelled, listGeneration == expectedListGen else { return }

        snapshots = loaded
        if let current = selectedSnapshotID, loaded.contains(where: { $0.id == current }) {
            loadDiffPreview(preserveStatus: preserveStatus)
        } else {
            preserveStatusOnSelectionChange = preserveStatus
            selectedSnapshotID = loaded.first?.id
            preserveStatusOnSelectionChange = false
        }
    }

    func liveURL(for snapshot: ConfigSnapshotFile) -> URL? {
        guard let paths else { return nil }
        switch Self.canonicalConfigFileName(for: snapshot.fileName) {
        case "shell.zsh":
            return paths.managedShellFileURL
        case ".zshrc":
            return paths.targetZshrcURL
        case ".zshenv":
            return paths.targetZshenvURL
        case ".zprofile":
            return paths.targetZprofileURL
        case "brew.env":
            return paths.authoritativeBrewEnvURL
        case "config.yaml":
            return paths.vfoxConfigFileURL
        case "claude_desktop_config.json":
            return paths.claudeDesktopConfigURL
        default:
            return nil
        }
    }

    static func canonicalConfigFileName(for rawName: String) -> String {
        if let match = rawName.wholeMatch(of: #/^(.+)\.[0-9A-Fa-f]{8}$/#) {
            return String(match.1)
        }
        return rawName
    }

    func loadDiffPreview(preserveStatus: Bool = false) {
        diffGeneration &+= 1
        let expectedGen = diffGeneration
        diffPreview = nil
        if !preserveStatus {
            statusMessage = nil
        }
        guard let snapshot = selectedSnapshot, let target = liveURL(for: snapshot) else {
            isLoadingDiff = false
            return
        }

        isLoadingDiff = true
        let snapshotFileURL = snapshot.fileURL
        Task { @MainActor [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<TextChangePreview, RackError> in
                do throws(RackError) {
                    let preview = try ConfigSnapshotStore.previewDiff(
                        snapshotFileURL: snapshotFileURL,
                        liveURL: target
                    )
                    return .success(preview)
                } catch {
                    return .failure(error)
                }
            }.value
            guard let self, self.diffGeneration == expectedGen else { return }
            self.isLoadingDiff = false
            switch outcome {
            case let .success(preview):
                self.diffPreview = preview
                self.errorMessage = nil
            case let .failure(error):
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func restoreSelectedSnapshot() async {
        guard let paths, let commandRunner, let eventBus,
            let snapshot = selectedSnapshot, let target = liveURL(for: snapshot), !isRestoring
        else { return }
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
            await loadSnapshots(preserveStatus: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
