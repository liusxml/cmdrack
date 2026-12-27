import Foundation
import Observation
import RackCore

extension BrewStore {
    // MARK: - Non-Proxy brew.env Settings

    func loadBrewEnvSettings() {
        guard let appState else { return }
        envSettingsStatusMessage = nil
        envSettingsValidationError = nil
        if let loaded = try? appState.brewService.readBrewEnvSettings() {
            envSettings = loaded
        } else {
            envSettings = BrewEnvironmentSettings()
        }
        syncEnvSettingsTextFields()
    }

    func applyRecommendedBrewEnvDefaults() {
        envSettingsValidationError = nil
        envSettings.noEnvHints = BrewEnvironmentSettings.recommendedDefaults.noEnvHints
        envSettings.cleanupMaxAgeDays = BrewEnvironmentSettings.recommendedDefaults.cleanupMaxAgeDays
        envSettings.autoUpdateSeconds = BrewEnvironmentSettings.recommendedDefaults.autoUpdateSeconds
        // Preserve unsaved advanced text fields (`downloadConcurrencyText`, `apiDomainText`).
        cleanupDaysText = envSettings.cleanupMaxAgeDays.map(String.init) ?? ""
        autoUpdateSecsText = envSettings.autoUpdateSeconds.map(String.init) ?? ""
    }

    func saveBrewEnvSettings() {
        guard let appState, !isSavingEnvSettings else { return }
        isSavingEnvSettings = true
        envSettingsStatusMessage = nil
        envSettingsValidationError = nil
        defer { isSavingEnvSettings = false }

        var updated = envSettings

        let trimmedDays = cleanupDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDays.isEmpty {
            updated.cleanupMaxAgeDays = nil
        } else {
            guard let parsedDays = Int(trimmedDays), (0...3_650).contains(parsedDays) else {
                envSettingsValidationError = String(
                    localized: "brew.env.error.invalid_cleanup_days",
                    defaultValue:
                        "HOMEBREW_CLEANUP_MAX_AGE_DAYS must be a whole number between 0 and 3650 (or blank to unset).",
                    table: "CoreViews"
                )
                return
            }
            updated.cleanupMaxAgeDays = parsedDays
        }

        let trimmedAutoSecs = autoUpdateSecsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAutoSecs.isEmpty {
            updated.autoUpdateSeconds = nil
        } else {
            guard let parsedSecs = Int(trimmedAutoSecs), (0...31_536_000).contains(parsedSecs) else {
                envSettingsValidationError = String(
                    localized: "brew.env.error.invalid_auto_update_secs",
                    defaultValue:
                        "HOMEBREW_AUTO_UPDATE_SECS must be a whole number between 0 and 31536000 (or blank to unset).",
                    table: "CoreViews"
                )
                return
            }
            updated.autoUpdateSeconds = parsedSecs
        }

        let trimmedConcurrency = downloadConcurrencyText.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.downloadConcurrency = trimmedConcurrency.isEmpty ? nil : trimmedConcurrency

        let trimmedDomain = apiDomainText.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.apiDomain = trimmedDomain.isEmpty ? nil : trimmedDomain

        do {
            let result = try appState.brewService.applyBrewEnvSettings(updated)
            envSettings = updated
            if !result.didModifyFile {
                envSettingsStatusMessage = String(
                    localized: "brew.env.no_changes",
                    defaultValue: "No changes to brew.env.",
                    table: "CoreViews"
                )
            } else if result.backupURL != nil {
                envSettingsStatusMessage = String(
                    localized: "brew.env.saved",
                    defaultValue: "Saved to brew.env with backup.",
                    table: "CoreViews"
                )
            } else {
                envSettingsStatusMessage = String(
                    localized: "brew.env.saved_no_backup",
                    defaultValue: "Saved to brew.env.",
                    table: "CoreViews"
                )
            }
        } catch {
            appState.errorCenter.present(error, context: "Save brew.env Settings")
        }
    }

    internal func syncEnvSettingsTextFields() {
        cleanupDaysText = envSettings.cleanupMaxAgeDays.map(String.init) ?? ""
        autoUpdateSecsText = envSettings.autoUpdateSeconds.map(String.init) ?? ""
        downloadConcurrencyText = envSettings.downloadConcurrency ?? ""
        apiDomainText = envSettings.apiDomain ?? ""
    }

}
