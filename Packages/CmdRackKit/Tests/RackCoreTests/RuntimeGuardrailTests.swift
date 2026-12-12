import Foundation
import Testing

@testable import RackCore

private func makeGuardrailTempDir(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("RuntimeGuardrail")
struct RuntimeGuardrailTests {
    @Test("builtin mapping intercepts all managed language runtimes including versioned and tap-qualified tokens")
    func builtinMappingInterceptsManagedRuntimes() {
        let expectedMappings: [(token: String, plugin: String, version: String?)] = [
            ("node", "nodejs", nil),
            ("nodejs", "nodejs", nil),
            ("node@22", "nodejs", "22"),
            ("homebrew/core/node@20", "nodejs", "20"),
            ("  NODE@22  ", "nodejs", "22"),
            ("python", "python", nil),
            ("python3", "python", nil),
            ("python@3.13", "python", "3.13"),
            ("openjdk", "java", nil),
            ("java", "java", nil),
            ("openjdk@21", "java", "21"),
            ("go", "golang", nil),
            ("golang", "golang", nil),
            ("go@1.24", "golang", "1.24"),
            ("rust", "rust", nil),
            ("bun", "bun", nil),
            ("oven-sh/bun/bun", "bun", nil),
            ("maven", "maven", nil),
            ("maven@3.5", "maven", "3.5"),
            ("gradle", "gradle", nil),
            ("gradle@8", "gradle", "8"),
            ("ruby", "ruby", nil),
            ("ruby@3.3", "ruby", "3.3"),
            ("php", "php", nil),
            ("php@8.4", "php", "8.4"),
            ("zig", "zig", nil),
            ("elixir", "elixir", nil),
            ("elixir@1.17", "elixir", "1.17"),
            ("dotnet", "dotnet", nil),
            ("dotnet@8", "dotnet", "8"),
        ]

        for entry in expectedMappings {
            let result = RuntimeGuardrail.classify(formulaToken: entry.token)
            #expect(result.owner == .vfox, "Expected vfox for \(entry.token)")
            #expect(result.shouldRedirectToVfox)
            #expect(result.vfoxPlugin == entry.plugin)
            #expect(result.suggestedVersion == entry.version)
            #expect(result.reason == .managedLanguageRuntime)
            #expect(result.isCatalogVerified == false)
            #expect(RuntimeGuardrail.runtimeOwnerTag(forFormulaToken: entry.token) == "vfox")
        }
    }

    @Test("derived developer tools, regular CLI packages, and malformed tokens stay on Homebrew")
    func derivedToolsAndNonRuntimesAllowed() {
        let allowedOnBrew: [String] = [
            "node_exporter",
            "node-build",
            "nodemon",
            "rust-analyzer",
            "rustup",
            "rustfmt",
            "gojq",
            "golangci-lint",
            "goreleaser",
            "gopls",
            "pyenv",
            "pyenv-virtualenv",
            "python-lsp-server",
            "python-tk@3.13",
            "maven-completion",
            "gradle-completion",
            "php-cs-fixer",
            "phpstan",
            "ruby-build",
            "rubocop",
            "zls",
            "elixir-ls",
            "jq",
            "ripgrep",
            "eza",
            "starship",
            "",
            "   ",
            "node@",
            "node@latest",
            "node@22!bad",
            "python@3.13@extra",
        ]

        for token in allowedOnBrew {
            let result = RuntimeGuardrail.classify(formulaToken: token)
            #expect(result.owner == .brew, "Expected brew for \(token)")
            #expect(!result.shouldRedirectToVfox)
            #expect(result.vfoxPlugin == nil)
            #expect(result.suggestedVersion == nil)
            #expect(result.reason == .notLanguageRuntime)
            #expect(RuntimeGuardrail.runtimeOwnerTag(forFormulaToken: token) == nil)
        }
    }

    @Test("indirect formula dependencies are never intercepted by either static or instance guardrail")
    func indirectDependenciesNeverIntercepted() throws {
        let guardrail = RuntimeGuardrail(catalogStore: nil)
        for token in ["node@22", "python@3.13", "openjdk@21", "go@1.24", "jq"] {
            let staticResult = RuntimeGuardrail.classify(
                formulaToken: token,
                availablePlugins: ["nodejs", "python", "java", "golang"],
                isDirectUserRequest: false
            )
            #expect(staticResult.owner == .brew)
            #expect(!staticResult.shouldRedirectToVfox)
            #expect(staticResult.reason == .indirectDependency)

            let instanceResult = try guardrail.classify(
                formulaToken: token,
                isDirectUserRequest: false
            )
            #expect(instanceResult.owner == .brew)
            #expect(!instanceResult.shouldRedirectToVfox)
            #expect(instanceResult.reason == .indirectDependency)
        }
    }

    @Test("static classify verifies populated availablePlugins set and falls back when plugin is absent")
    func staticClassifyWithPopulatedPlugins() {
        let available: Set<String> = ["NodeJS", "python", "golang"]

        let matched = RuntimeGuardrail.classify(formulaToken: "node@22", availablePlugins: available)
        #expect(matched.owner == .vfox)
        #expect(matched.vfoxPlugin == "nodejs")
        #expect(matched.suggestedVersion == "22")
        #expect(matched.reason == .managedLanguageRuntime)
        #expect(matched.isCatalogVerified)

        let unavailable = RuntimeGuardrail.classify(formulaToken: "zig", availablePlugins: available)
        #expect(unavailable.owner == .brew)
        #expect(!unavailable.shouldRedirectToVfox)
        #expect(unavailable.vfoxPlugin == nil)
        #expect(unavailable.reason == .vfoxPluginUnavailableInCatalog)
        #expect(unavailable.isCatalogVerified)
    }

    @Test("instance classify cross-checks CatalogStore and falls back cleanly when catalog is empty or nil")
    func instanceClassifyWithCatalogStore() throws {
        let nilStoreGuardrail = RuntimeGuardrail(catalogStore: nil)
        let nilResult = try nilStoreGuardrail.classify(formulaToken: "python@3.13")
        #expect(nilResult.owner == .vfox)
        #expect(nilResult.vfoxPlugin == "python")
        #expect(nilResult.suggestedVersion == "3.13")
        #expect(!nilResult.isCatalogVerified)

        let derivedWithNil = try nilStoreGuardrail.classify(formulaToken: "gojq")
        #expect(derivedWithNil.owner == .brew)
        #expect(derivedWithNil.reason == .notLanguageRuntime)

        let tempDir = try makeGuardrailTempDir(prefix: "guardrail")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppPaths.isolated(root: tempDir)
        let dbManager = try DatabaseManager(paths: paths, readonly: false)
        defer { try? dbManager.closeAll() }
        let catalogStore = CatalogStore(databaseManager: dbManager)
        let guardrail = RuntimeGuardrail(catalogStore: catalogStore)

        // Empty vfox_plugins_catalog -> graceful fallback to built-in mapping.
        let emptyCatalogResult = try guardrail.classify(formulaToken: "openjdk@21")
        #expect(emptyCatalogResult.owner == .vfox)
        #expect(emptyCatalogResult.vfoxPlugin == "java")
        #expect(emptyCatalogResult.suggestedVersion == "21")
        #expect(emptyCatalogResult.reason == .managedLanguageRuntime)
        #expect(!emptyCatalogResult.isCatalogVerified)

        // Populate catalog with a subset of official plugins.
        try catalogStore.replaceVfoxPlugins([
            VfoxPluginRecord(name: "nodejs", description: "Node.js", registryURL: "https://example.test/index.json"),
            VfoxPluginRecord(name: "java", description: "Java", registryURL: "https://example.test/index.json"),
        ])

        let verifiedHit = try guardrail.classify(formulaToken: "node@22")
        #expect(verifiedHit.owner == .vfox)
        #expect(verifiedHit.vfoxPlugin == "nodejs")
        #expect(verifiedHit.suggestedVersion == "22")
        #expect(verifiedHit.reason == .managedLanguageRuntime)
        #expect(verifiedHit.isCatalogVerified)

        let missingInCatalog = try guardrail.classify(formulaToken: "elixir")
        #expect(missingInCatalog.owner == .brew)
        #expect(!missingInCatalog.shouldRedirectToVfox)
        #expect(missingInCatalog.reason == .vfoxPluginUnavailableInCatalog)
        #expect(missingInCatalog.isCatalogVerified)

        // Direct verification of single-transaction atomic CatalogStore.vfoxPluginLookupSnapshot(named:).
        let hitSnapshot = try catalogStore.vfoxPluginLookupSnapshot(named: "nodejs")
        #expect(hitSnapshot.plugin?.name == "nodejs")
        #expect(!hitSnapshot.isCatalogEmpty)

        // Case-insensitive plugin lookup matches mixed-case catalog entries (e.g. "NodeJS" -> "node").
        try catalogStore.replaceVfoxPlugins([
            VfoxPluginRecord(name: "NodeJS", description: "Node.js", registryURL: "https://example.test/index.json")
        ])
        let mixedCaseResult = try guardrail.classify(formulaToken: "node")
        #expect(mixedCaseResult.owner == .vfox)
        #expect(mixedCaseResult.shouldRedirectToVfox)
        #expect(mixedCaseResult.vfoxPlugin == "NodeJS")
        #expect(mixedCaseResult.isCatalogVerified)
        #expect(try catalogStore.vfoxPlugin(named: "nodejs")?.name == "NodeJS")

        let missSnapshot = try catalogStore.vfoxPluginLookupSnapshot(named: "elixir")
        #expect(missSnapshot.plugin == nil)
        #expect(!missSnapshot.isCatalogEmpty)

        try catalogStore.replaceVfoxPlugins([])
        let emptySnapshot = try catalogStore.vfoxPluginLookupSnapshot(named: "nodejs")
        #expect(emptySnapshot.plugin == nil)
        #expect(emptySnapshot.isCatalogEmpty)

        // Read-only missing catalog.db degrades cleanly to empty snapshot.
        let coldPaths = AppPaths.isolated(root: tempDir.appendingPathComponent("cold-ro"))
        let coldDB = try DatabaseManager(paths: coldPaths, readonly: true)
        let coldStore = CatalogStore(databaseManager: coldDB)
        let coldSnapshot = try coldStore.vfoxPluginLookupSnapshot(named: "nodejs")
        #expect(coldSnapshot.plugin == nil)
        #expect(coldSnapshot.isCatalogEmpty)
    }
}
