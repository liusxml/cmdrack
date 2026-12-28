import RackCore
import SwiftUI

/// Non-proxy `vfox config` settings sheet unified on `RackSheetScaffold`.
///
/// Reserves a bottom advanced section slot for v0.2 `Migrate SDK Storage…`.
struct VfoxConfigSettingsSheet: View {
    @Bindable var store: VfoxStore
    let viewMode: UIViewMode
    let onOpenAppSettings: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let isEditable = store.hasLoadedVfoxConfig && !store.isLoadingVfoxConfig && !store.isSavingVfoxConfig

        RackSheetScaffold(
            title: String(
                localized: "vfox.config.title",
                defaultValue: "vfox Non-Proxy Settings (vfox config)",
                table: "CoreViews"
            ),
            subtitle: String(
                localized: "vfox.config.subtitle",
                defaultValue:
                    "Applied via native vfox config CLI. Proxy configuration remains exclusively managed in Settings.",
                table: "CoreViews"
            ),
            systemImage: "slider.horizontal.3",
            tone: .accent,
            scrollsBody: false,
            sizing: RackSheetSizing(minWidth: 500, idealWidth: 540, minHeight: 400, idealHeight: 440),
            cancel: RackSheetCancelAction(
                String(localized: "vfox.config.close", defaultValue: "Close", table: "CoreViews"),
                action: { dismiss() }
            ),
            primary: RackSheetPrimaryAction(
                String(localized: "vfox.config.save", defaultValue: "Save vfox Config", table: "CoreViews"),
                isDisabled: !isEditable,
                isSubmitting: store.isSavingVfoxConfig,
                action: {
                    Task { await store.saveVfoxConfig(includeAdvanced: viewMode == .advanced) }
                }
            )
        ) {
            Form {
                if store.isLoadingVfoxConfig {
                    Section {
                        HStack(spacing: RackSpacing.sm) {
                            ProgressView()
                                .controlSize(.small)
                            Text(
                                String(
                                    localized: "vfox.config.loading",
                                    defaultValue: "Loading current vfox configuration…",
                                    table: "CoreViews"
                                )
                            )
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                if let loadError = store.vfoxConfigLoadError {
                    Section {
                        VStack(alignment: .leading, spacing: RackSpacing.xs) {
                            RackInlineBanner(
                                severity: .warning,
                                style: .insetCard,
                                title: String(
                                    localized: "vfox.config.load_failed_title",
                                    defaultValue: "Unable to Read Current vfox Configuration",
                                    table: "CoreViews"
                                ),
                                message: loadError,
                                actionTitle: String(
                                    localized: "vfox.action.retry",
                                    defaultValue: "Retry",
                                    table: "CoreViews"
                                ),
                                onAction: { Task { await store.loadVfoxConfig() } }
                            )

                            Text(
                                String(
                                    localized: "vfox.config.load_failed_note",
                                    defaultValue:
                                        "Saving is disabled until the current configuration loads so existing settings are not overwritten.",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                Section(
                    String(
                        localized: "vfox.config.section.recommended",
                        defaultValue: "Recommended Settings",
                        table: "CoreViews"
                    )
                ) {
                    Toggle(
                        String(
                            localized: "vfox.config.legacy_file",
                            defaultValue: "Parse legacy version files (.nvmrc, .python-version)",
                            table: "CoreViews"
                        ),
                        isOn: $store.configLegacyVersionFileEnabled
                    )

                    Picker(
                        String(
                            localized: "vfox.config.legacy_strategy",
                            defaultValue: "Legacy file strategy",
                            table: "CoreViews"
                        ),
                        selection: $store.configLegacyVersionFileStrategy
                    ) {
                        Text(verbatim: "specified").tag("specified")
                        Text(verbatim: "latest_installed").tag("latest_installed")
                        Text(verbatim: "latest_available").tag("latest_available")
                    }
                }
                .disabled(!isEditable)

                if viewMode == .advanced {
                    Section(
                        String(
                            localized: "vfox.config.section.advanced",
                            defaultValue: "Advanced Settings",
                            table: "CoreViews"
                        )
                    ) {
                        Picker(
                            String(
                                localized: "vfox.config.path_mode",
                                defaultValue: "PATH activation mode (path.mode)",
                                table: "CoreViews"
                            ),
                            selection: $store.configPathMode
                        ) {
                            Text(verbatim: "baseline").tag("baseline")
                            Text(verbatim: "legacy").tag("legacy")
                            Text(verbatim: "aggressive").tag("aggressive")
                        }

                        TextField(
                            String(
                                localized: "vfox.config.sdk_path",
                                defaultValue: "Custom SDK storage path (storage.sdkPath)",
                                table: "CoreViews"
                            ),
                            text: $store.configSDKPath
                        )

                        // Reserved slot (v0.2): high-risk `Migrate SDK Storage…` (`vfox migrate <path>`).
                    }
                    .disabled(!isEditable)
                } else {
                    Section {
                        HStack(spacing: RackSpacing.sm) {
                            Text(
                                String(
                                    localized: "vfox.config.advanced_hidden",
                                    defaultValue:
                                        "Switch to Advanced mode in Settings to configure path.mode and storage.sdkPath.",
                                    table: "CoreViews"
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)

                            Spacer(minLength: RackSpacing.xs)

                            Button(
                                String(
                                    localized: "vfox.config.open_settings",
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

                if let status = store.vfoxConfigStatusMessage {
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
