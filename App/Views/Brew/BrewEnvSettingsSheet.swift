import RackCore
import SwiftUI

/// Non-proxy `brew.env` incremental editor sheet unified on `RackSheetScaffold`.
struct BrewEnvSettingsSheet: View {
    @Bindable var store: BrewStore
    let viewMode: UIViewMode
    let onOpenAppSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        RackSheetScaffold(
            title: String(
                localized: "brew.env.title",
                defaultValue: "Homebrew Non-Proxy Settings (brew.env)",
                table: "CoreViews"
            ),
            subtitle: String(
                localized: "brew.env.subtitle",
                defaultValue:
                    "In-place incremental edits with pre-write backup. Proxy settings remain managed exclusively in Settings.",
                table: "CoreViews"
            ),
            systemImage: "slider.horizontal.3",
            tone: .accent,
            scrollsBody: false,
            sizing: RackSheetSizing(minWidth: 540, idealWidth: 560, minHeight: 460, idealHeight: 500),
            cancel: RackSheetCancelAction(
                String(localized: "brew.env.close", defaultValue: "Close", table: "CoreViews"),
                action: { dismiss() }
            ),
            primary: RackSheetPrimaryAction(
                String(localized: "brew.env.save", defaultValue: "Save to brew.env", table: "CoreViews"),
                isSubmitting: store.isSavingEnvSettings,
                action: { store.saveBrewEnvSettings() }
            )
        ) {
            Form {
                Section(
                    String(
                        localized: "brew.env.section.recommended",
                        defaultValue: "Recommended Optimizations",
                        table: "CoreViews"
                    )
                ) {
                    Toggle(
                        String(
                            localized: "brew.env.no_env_hints",
                            defaultValue: "Hide repetitive environment hints (HOMEBREW_NO_ENV_HINTS=1)",
                            table: "CoreViews"
                        ),
                        isOn: $store.envSettings.noEnvHints
                    )

                    TextField(
                        String(
                            localized: "brew.env.cleanup_days",
                            defaultValue: "Cleanup max age in days (HOMEBREW_CLEANUP_MAX_AGE_DAYS)",
                            table: "CoreViews"
                        ),
                        text: $store.cleanupDaysText
                    )

                    TextField(
                        String(
                            localized: "brew.env.auto_update_secs",
                            defaultValue: "Auto-update interval in seconds (HOMEBREW_AUTO_UPDATE_SECS)",
                            table: "CoreViews"
                        ),
                        text: $store.autoUpdateSecsText
                    )

                    Button(
                        String(
                            localized: "brew.env.apply_recommended",
                            defaultValue: "Fill Recommended Defaults (14 days / 86400 s)",
                            table: "CoreViews"
                        )
                    ) {
                        store.applyRecommendedBrewEnvDefaults()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }

                if viewMode == .advanced {
                    Section(
                        String(
                            localized: "brew.env.section.advanced",
                            defaultValue: "Advanced Overrides (Use with Caution)",
                            table: "CoreViews"
                        )
                    ) {
                        Toggle(
                            String(
                                localized: "brew.env.no_ask",
                                defaultValue: "Skip interactive confirmation prompts (HOMEBREW_NO_ASK=1)",
                                table: "CoreViews"
                            ),
                            isOn: $store.envSettings.noAsk
                        )

                        Toggle(
                            String(
                                localized: "brew.env.no_auto_update",
                                defaultValue: "Disable automatic Homebrew updates (HOMEBREW_NO_AUTO_UPDATE=1)",
                                table: "CoreViews"
                            ),
                            isOn: $store.envSettings.noAutoUpdate
                        )

                        TextField(
                            String(
                                localized: "brew.env.download_concurrency",
                                defaultValue: "Download concurrency (HOMEBREW_DOWNLOAD_CONCURRENCY)",
                                table: "CoreViews"
                            ),
                            text: $store.downloadConcurrencyText
                        )

                        TextField(
                            String(
                                localized: "brew.env.api_domain",
                                defaultValue: "Custom API domain (HOMEBREW_API_DOMAIN)",
                                table: "CoreViews"
                            ),
                            text: $store.apiDomainText
                        )
                    }
                } else {
                    Section {
                        HStack(spacing: RackSpacing.sm) {
                            Text(
                                String(
                                    localized: "brew.env.advanced_hidden",
                                    defaultValue:
                                        "Switch to Advanced mode in Settings to reveal high-impact brew.env overrides.",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)

                            Spacer(minLength: RackSpacing.xs)

                            Button(
                                String(
                                    localized: "brew.env.open_settings",
                                    defaultValue: "Open Settings",
                                    table: "CoreViews"
                                ),
                                action: onOpenAppSettings
                            )
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        }
                    }
                }

                if let validationError = store.envSettingsValidationError {
                    Section {
                        RackInlineBanner(
                            severity: .error,
                            style: .insetCard,
                            message: validationError
                        )
                    }
                }

                if let status = store.envSettingsStatusMessage {
                    Section {
                        RackInlineBanner(
                            severity: .success,
                            style: .insetCard,
                            message: status
                        )
                    }
                }
            }
            .formStyle(.grouped)
            .padding(-RackSpacing.lg)
        }
    }
}
