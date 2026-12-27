import Foundation
import Testing

@testable import RackCore

private func makeTapTestRoot() throws -> (URL, AppPaths) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cmdrack-taps-\(UUID().uuidString.lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (root, AppPaths.isolated(root: root))
}

private func createFakeTap(
    paths: AppPaths, user: String, repo: String, gitConfig: String? = nil
) throws -> URL {
    let dir = paths.homebrewPrefixURL
        .appendingPathComponent("Library/Taps/\(user)/homebrew-\(repo)", isDirectory: true)
    try FileManager.default.createDirectory(
        at: dir.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
    if let gitConfig {
        try Data(gitConfig.utf8).write(to: dir.appendingPathComponent(".git/config"))
    }
    return dir
}

@Suite("BrewTapAndTrustManager Tests")
struct BrewTapAndTrustManagerTests {
    @Test("Missing trust.json returns empty manifest and parses exact Homebrew 7.0.22 keys")
    func trustManifestParsingAndGuards() throws {
        let (root, paths) = try makeTapTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = BrewTapAndTrustManager(paths: paths)
        let empty = try manager.loadTrustManifest()
        #expect(empty.isEmpty)

        try FileManager.default.createDirectory(
            at: paths.authoritativeBrewUserConfigDirURL, withIntermediateDirectories: true
        )
        let json = """
            {
              "trustedtaps": ["Acme/Tools"],
              "trustedformulae": ["Bob/Utils/jq-plus"],
              "trustedcasks": ["Bob/Utils/my-app"],
              "trustedcommands": ["Acme/Tools/brew-hello"]
            }
            """
        try Data(json.utf8).write(to: paths.brewTrustJSONURL)
        let manifest = try manager.loadTrustManifest()
        #expect(manifest.trustedTaps == ["acme/tools"])
        #expect(manifest.trustedFormulae == ["bob/utils/jq-plus"])
        #expect(manifest.trustedCasks == ["bob/utils/my-app"])
        #expect(manifest.trustedCommands == ["acme/tools/brew-hello"])

        // Round-trip encodes exact lowercase keys.
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest)) as? [String: [String]]
        #expect(encoded?["trustedtaps"] == ["acme/tools"])
        #expect(encoded?["trustedformulae"] == ["bob/utils/jq-plus"])
        #expect(encoded?["trustedcasks"] == ["bob/utils/my-app"])
        #expect(encoded?["trustedcommands"] == ["acme/tools/brew-hello"])

        // Malformed JSON throws typed error.
        try Data("{not-json".utf8).write(to: paths.brewTrustJSONURL)
        #expect(throws: RackError.self) { _ = try manager.loadTrustManifest() }

        // Symlinked trust.json hard-rejects.
        let outside = root.appendingPathComponent("evil-trust.json")
        try Data("{}".utf8).write(to: outside)
        try FileManager.default.removeItem(at: paths.brewTrustJSONURL)
        try FileManager.default.createSymbolicLink(
            atPath: paths.brewTrustJSONURL.path, withDestinationPath: outside.path)
        #expect(throws: RackError.self) { _ = try manager.loadTrustManifest() }
    }

    @Test("Scans installed taps, parses git remote & tap.reference, and computes partially_trusted_tap?")
    func scanInstalledTapsAndPartialTrust() throws {
        let (root, paths) = try makeTapTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try createFakeTap(
            paths: paths, user: "homebrew", repo: "core",
            gitConfig: """
                [remote "origin"]
                    url = https://github.com/Homebrew/homebrew-core
                """
        )
        _ = try createFakeTap(
            paths: paths, user: "acme", repo: "tools",
            gitConfig: """
                [remote "upstream"]
                    url = https://git.example.com/acme/homebrew-tools.git
                [tap]
                    reference = acme/tools-mirror
                """
        )
        _ = try createFakeTap(
            paths: paths, user: "bob", repo: "utils",
            gitConfig: """
                [remote "origin"]
                    url = https://github.com/bob/homebrew-utils.git
                """
        )
        _ = try createFakeTap(paths: paths, user: "carol", repo: "exp")

        let manifest = BrewTrustManifest(
            trustedTaps: ["acme/tools"],
            trustedFormulae: ["bob/utils/helper"],
            trustedCasks: ["bob/utils/desk"]
        )
        let taps = try BrewTapAndTrustManager(paths: paths).scanInstalledTaps(manifest: manifest)
        let byName = Dictionary(uniqueKeysWithValues: taps.map { ($0.name, $0) })

        #expect(taps.count == 4)
        #expect(byName["homebrew/core"]?.isOfficial == true)
        #expect(byName["homebrew/core"]?.isTrusted == true)
        #expect(byName["homebrew/core"]?.isPartiallyTrusted == false)

        #expect(byName["acme/tools"]?.isTrusted == true)
        #expect(byName["acme/tools"]?.remoteURL == "https://git.example.com/acme/homebrew-tools.git")
        #expect(byName["acme/tools"]?.tapReference == "acme/tools-mirror")

        #expect(byName["bob/utils"]?.isTrusted == false)
        #expect(byName["bob/utils"]?.isPartiallyTrusted == true)
        #expect(byName["bob/utils"]?.trustedFormulaeCount == 1)
        #expect(byName["bob/utils"]?.trustedCasksCount == 1)
        #expect(byName["bob/utils"]?.trustedItems == ["bob/utils/helper", "bob/utils/desk"])

        #expect(byName["carol/exp"]?.isTrusted == false)
        #expect(byName["carol/exp"]?.isPartiallyTrusted == false)
    }

    @Test("Builds validated official brew tap/untap/trust/untrust descriptors")
    func officialDescriptorsAndValidation() throws {
        let (root, paths) = try makeTapTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = BrewTapAndTrustManager(paths: paths)
        let tapDesc = try manager.tapDescriptor(tap: "acme/tools", remoteURL: "https://example.com/tools.git")
        #expect(tapDesc.arguments == ["tap", "acme/tools", "https://example.com/tools.git"])
        #expect(tapDesc.reconcileTargets == [.brewTapsAndTrust])
        #expect(tapDesc.externalLocks == [.brewUpdate])

        let untapDesc = try manager.untapDescriptor(tap: "acme/tools")
        #expect(untapDesc.arguments == ["untap", "acme/tools"])

        for kind in BrewTrustKind.allCases {
            let trustDesc = try manager.trustDescriptor(target: "acme/tools", kind: kind)
            #expect(trustDesc.arguments == ["trust", kind.cliFlag, "acme/tools"])
            let untrustDesc = try manager.untrustDescriptor(target: "acme/tools", kind: kind)
            #expect(untrustDesc.arguments == ["untrust", kind.cliFlag, "acme/tools"])
        }

        #expect(throws: RackError.self) { _ = try manager.tapDescriptor(tap: "invalid-no-slash") }
        #expect(throws: RackError.self) {
            _ = try manager.tapDescriptor(tap: "acme/tools", remoteURL: "file:///etc/passwd")
        }
        #expect(throws: RackError.self) { _ = try manager.trustDescriptor(target: "--evil", kind: .tap) }
    }

    @Test("Verifies canonical origin, tap.reference across 4 trust keys, .git symlink, and URL redaction")
    func canonicalOriginReferenceTrustAndURLRedaction() throws {
        let (root, paths) = try makeTapTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        // Spoofed homebrew/* origin must NOT be treated as official or auto-trusted.
        _ = try createFakeTap(
            paths: paths, user: "homebrew", repo: "spoof",
            gitConfig: """
                [remote "origin"]
                    url = https://evil.example.com/Homebrew/homebrew-spoof.git
                """
        )
        // Missing origin (only upstream) must NOT be treated as official.
        _ = try createFakeTap(
            paths: paths, user: "homebrew", repo: "upstreamonly",
            gitConfig: """
                [remote "upstream"]
                    url = https://github.com/Homebrew/homebrew-upstreamonly.git
                """
        )
        // Canonical SSH origin IS official.
        _ = try createFakeTap(
            paths: paths, user: "homebrew", repo: "cask",
            gitConfig: """
                [remote "origin"]
                    url = git@github.com:Homebrew/homebrew-cask.git
                """
        )
        // Symlinked .git directory must return nil metadata and never be official.
        let symTap = paths.homebrewPrefixURL.appendingPathComponent("Library/Taps/homebrew/homebrew-symgit")
        try FileManager.default.createDirectory(at: symTap, withIntermediateDirectories: true)
        let fakeGit = root.appendingPathComponent("fake-git", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeGit, withIntermediateDirectories: true)
        try Data("[remote \"origin\"]\n  url = https://github.com/Homebrew/homebrew-symgit.git\n".utf8)
            .write(to: fakeGit.appendingPathComponent("config"))
        try FileManager.default.createSymbolicLink(
            atPath: symTap.appendingPathComponent(".git").path, withDestinationPath: fakeGit.path
        )
        // Third-party tap trusted via tap.reference across trustedTaps and trustedCommands.
        _ = try createFakeTap(
            paths: paths, user: "dave", repo: "mirror",
            gitConfig: """
                [remote "origin"]
                    url = https://git.example.com/dave/homebrew-mirror.git
                [tap]
                    reference = dave/canonical
                """
        )
        _ = try createFakeTap(
            paths: paths, user: "eve", repo: "cmds",
            gitConfig: """
                [remote "origin"]
                    url = https://git.example.com/eve/homebrew-cmds.git
                [tap]
                    reference = eve/alt
                """
        )

        let manifest = BrewTrustManifest(
            trustedTaps: ["dave/canonical"],
            trustedCommands: ["eve/alt/brew-hello"]
        )
        let manager = BrewTapAndTrustManager(paths: paths)
        let byName = Dictionary(
            uniqueKeysWithValues: try manager.scanInstalledTaps(manifest: manifest).map { ($0.name, $0) }
        )

        #expect(byName["homebrew/spoof"]?.isOfficial == false)
        #expect(byName["homebrew/spoof"]?.isTrusted == false)
        #expect(byName["homebrew/upstreamonly"]?.isOfficial == false)
        #expect(byName["homebrew/cask"]?.isOfficial == true)
        #expect(byName["homebrew/cask"]?.isTrusted == true)
        #expect(byName["homebrew/symgit"]?.isOfficial == false)
        #expect(byName["homebrew/symgit"]?.remoteURL == nil)
        #expect(byName["dave/mirror"]?.isTrusted == true)
        #expect(byName["eve/cmds"]?.isTrusted == false)
        #expect(byName["eve/cmds"]?.isPartiallyTrusted == true)
        #expect(byName["eve/cmds"]?.trustedItems == ["eve/alt/brew-hello"])

        #expect(
            BrewTapAndTrustManager.isCanonicalHomebrewOrigin(
                "ssh://git@github.com/Homebrew/homebrew-core.git", repo: "core"
            )
        )
        #expect(
            BrewTapAndTrustManager.isCanonicalHomebrewOrigin(
                "git://github.com/Homebrew/homebrew-core.git", repo: "core"
            )
        )
        #expect(
            !BrewTapAndTrustManager.isCanonicalHomebrewOrigin(
                "http://github.com/Homebrew/homebrew-core.git", repo: "core"
            )
        )
        #expect(
            !BrewTapAndTrustManager.isCanonicalHomebrewOrigin(
                "https://github.com/Homebrew/homebrew-other.git", repo: "core"
            )
        )
        #expect(
            !BrewTapAndTrustManager.isCanonicalHomebrewOrigin(
                "https://user:pass@github.com/Homebrew/homebrew-core.git", repo: "core"
            )
        )

        // Hostless URLs rejected and embedded credentials redacted in error messages.
        #expect(throws: RackError.self) { _ = try manager.tapDescriptor(tap: "acme/tools", remoteURL: "https:///path") }
        do {
            _ = try manager.tapDescriptor(tap: "acme/tools", remoteURL: "file://alice:supersecret@/etc/passwd")
            Issue.record("Expected commandFailed for invalid tap URL.")
        } catch let error {
            let desc = String(describing: error)
            #expect(!desc.contains("supersecret"))
        }
    }
}
