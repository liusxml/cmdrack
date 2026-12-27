import Foundation
import Observation
import RackCore

struct EditableServiceEnvRow: Identifiable, Sendable, Equatable {
    let id: UUID
    var key: String
    var value: String

    init(id: UUID = UUID(), key: String, value: String) {
        self.id = id
        self.key = key
        self.value = value
    }
}

/// Tier 3B transient `@Observable @MainActor` store for `BrewServicesSheet`.
/// Held strictly inside `@State private var` so dismissal releases state immediately.
@Observable
@MainActor
final class BrewServicesSheetStore {
    var servicesState: LoadableState<[BrewLaunchdServiceRecord]> = .idle
    var selectedServiceID: String? {
        didSet {
            guard selectedServiceID != oldValue else { return }
            loadSelectedServiceEnv()
        }
    }
    var envRows: [EditableServiceEnvRow] = []
    var newEnvKey = ""
    var newEnvValue = ""
    var isPerformingAction = false
    var isSavingEnv = false
    var statusMessage: String?
    var errorMessage: String?

    @ObservationIgnored private let manager: BrewLaunchdServiceManager
    @ObservationIgnored private let router: CommandExecutionRouter
    @ObservationIgnored private let catalogStore: CatalogStore

    init(appState: AppShellState) {
        self.manager = BrewLaunchdServiceManager(
            paths: appState.paths,
            commandRunner: appState.commandRunner
        )
        self.router = CommandExecutionRouter(
            paths: appState.paths,
            pipeRunner: appState.commandRunner,
            coordinator: appState.engineCoordinator,
            eventBus: appState.eventBus
        )
        self.catalogStore = appState.catalogStore
    }

    var services: [BrewLaunchdServiceRecord] {
        servicesState.value ?? []
    }

    var selectedService: BrewLaunchdServiceRecord? {
        guard let selectedServiceID else { return nil }
        return services.first { $0.id == selectedServiceID }
    }

    func loadServices() async {
        servicesState.beginLoading()
        errorMessage = nil
        let details = loadCustomServiceDetails()
        let loaded = await manager.listServicesWithStatus(catalogDetails: details)
        servicesState.succeed(loaded)

        if let current = selectedServiceID, loaded.contains(where: { $0.id == current }) {
            loadSelectedServiceEnv()
        } else {
            selectedServiceID = loaded.first?.id
        }
    }

    func loadSelectedServiceEnv() {
        envRows = []
        statusMessage = nil
        guard let service = selectedService else { return }
        do {
            let entries = try manager.readServiceEnv(for: service.formula)
            envRows = entries.map { EditableServiceEnvRow(key: $0.key, value: $0.value) }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func addEnvRow() {
        let trimmedKey = newEnvKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }
        if let idx = envRows.firstIndex(where: { $0.key == trimmedKey }) {
            envRows[idx].value = newEnvValue
        } else {
            envRows.append(EditableServiceEnvRow(key: trimmedKey, value: newEnvValue))
        }
        newEnvKey = ""
        newEnvValue = ""
    }

    func removeEnvRow(id: UUID) {
        envRows.removeAll { $0.id == id }
    }

    func saveEnv() {
        guard let service = selectedService, !isSavingEnv else { return }
        isSavingEnv = true
        errorMessage = nil
        statusMessage = nil
        defer { isSavingEnv = false }

        do {
            let entries = envRows.compactMap { row -> BrewServiceEnvEntry? in
                let trimmedKey = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedKey.isEmpty else { return nil }
                return BrewServiceEnvEntry(key: trimmedKey, value: row.value)
            }
            try manager.writeServiceEnv(for: service.formula, entries: entries)
            statusMessage = String(
                localized: "brewops.services.env.saved",
                defaultValue: "Saved service .env with 0600 permissions.",
                table: "BrewOps"
            )
            let updated = services.map { rec -> BrewLaunchdServiceRecord in
                guard rec.id == service.id else { return rec }
                return BrewLaunchdServiceRecord(
                    formula: rec.formula, label: rec.label, plistURL: rec.plistURL,
                    plistKind: rec.plistKind, status: rec.status, pid: rec.pid, exitCode: rec.exitCode,
                    hasCustomEnv: !entries.isEmpty, envFileURL: rec.envFileURL
                )
            }
            servicesState.succeed(updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func performAction(_ action: BrewServiceAction, for formula: String) async {
        guard !isPerformingAction else { return }
        isPerformingAction = true
        errorMessage = nil
        statusMessage = nil
        defer { isPerformingAction = false }

        do {
            let descriptor = try manager.actionDescriptor(action: action, formula: formula)
            _ = try await router.execute(descriptor, taskTitle: "brew services \(action.rawValue) \(formula)")
            statusMessage = String(
                localized: "brewops.services.action.completed",
                defaultValue: "Service action completed.",
                table: "BrewOps"
            )
            await loadServices()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func copyCLICommand(action: BrewServiceAction, formula: String) {
        RackPasteboard.copy("brew services \(action.rawValue) \(formula)")
        statusMessage = String(
            localized: "brewops.common.copied",
            defaultValue: "Copied CLI command.",
            table: "BrewOps"
        )
    }

    private func loadCustomServiceDetails() -> [BrewCatalogDetailRecord] {
        guard let installed = try? catalogStore.listInstalledInventory() else { return [] }
        return installed.compactMap { rec in
            guard rec.hasService, rec.kind == .formula else { return nil }
            return try? catalogStore.brewCatalog.detail(forID: rec.id)
        }
    }
}
