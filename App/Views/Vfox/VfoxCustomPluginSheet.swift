import SwiftUI

/// Advanced-mode custom `--source` vfox plugin sheet unified on `RackSheetScaffold`.
struct VfoxCustomPluginSheet: View {
    @Bindable var store: VfoxStore
    @Environment(\.dismiss) private var dismiss

    private var validatedInput: (alias: String, url: URL)? {
        let alias = store.customPluginAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlText = store.customPluginSourceURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty,
            let url = URL(string: urlText),
            url.scheme?.lowercased() == "https",
            let host = url.host,
            !host.isEmpty
        else {
            return nil
        }
        return (alias, url)
    }

    var body: some View {
        RackSheetScaffold(
            title: String(
                localized: "vfox.custom.title",
                defaultValue: "Add Custom --source vfox Plugin",
                table: "CoreViews"
            ),
            systemImage: "plus.circle",
            tone: .warning,
            sizing: .compact,
            cancel: RackSheetCancelAction(
                String(localized: "vfox.custom.cancel", defaultValue: "Cancel", table: "CoreViews"),
                action: { dismiss() }
            ),
            primary: RackSheetPrimaryAction(
                String(localized: "vfox.custom.add", defaultValue: "Add Plugin", table: "CoreViews"),
                isDisabled: validatedInput == nil,
                action: {
                    guard let input = validatedInput else { return }
                    dismiss()
                    Task {
                        await store.addPlugin(name: input.alias, sourceURL: input.url, alias: input.alias)
                    }
                }
            )
        ) {
            VStack(alignment: .leading, spacing: RackSpacing.md) {
                RackInlineBanner(
                    severity: .warning,
                    style: .insetCard,
                    message: String(
                        localized: "vfox.custom.warning",
                        defaultValue:
                            "Third-party --source plugins disable background version auto-refresh for security. Only add URLs you trust.",
                        table: "CoreViews"
                    )
                )

                VStack(alignment: .leading, spacing: RackSpacing.sm) {
                    TextField(
                        String(
                            localized: "vfox.custom.alias_placeholder",
                            defaultValue: "Plugin alias (e.g. my-sdk)",
                            table: "CoreViews"
                        ),
                        text: $store.customPluginAlias
                    )
                    .textFieldStyle(.roundedBorder)

                    TextField(
                        String(
                            localized: "vfox.custom.url_placeholder",
                            defaultValue: "https://example.com/plugin.zip",
                            table: "CoreViews"
                        ),
                        text: $store.customPluginSourceURLText
                    )
                    .textFieldStyle(.roundedBorder)
                }
            }
        }
    }
}
