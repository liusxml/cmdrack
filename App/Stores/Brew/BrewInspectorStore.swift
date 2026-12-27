import Foundation
import Observation
import RackCore

extension BrewStore {
    // MARK: - Selection & Package Detail Inspector

    internal func handleSelectionChanged() {
        detailLoadTask?.cancel()
        requiredByLoadTask?.cancel()
        detailErrorMessage = nil
        selectedRequiredBy = []
        isLoadingRequiredBy = false

        guard let result = selectedResult else {
            selectedDetail = nil
            selectedGuardrail = nil
            isLoadingDetail = false
            return
        }

        updateSelectedGuardrail(for: result)
        loadDetail(for: result)
    }

    internal func updateSelectedGuardrail(for result: BrewSearchResult?) {
        guard let appState, let result, result.record.kind == .formula else {
            selectedGuardrail = nil
            return
        }
        let classification = try? appState.runtimeGuardrail.classify(
            formulaToken: result.record.token,
            isDirectUserRequest: true
        )
        selectedGuardrail = classification?.shouldRedirectToVfox == true ? classification : nil
    }

    func loadDetail(for result: BrewSearchResult) {
        detailLoadTask?.cancel()
        requiredByLoadTask?.cancel()
        selectedRequiredBy = []
        isLoadingRequiredBy = false
        guard let appState else { return }

        let targetID = result.id
        if appState.isUITestMode || appState.isPreviewMode {
            isLoadingDetail = false
            detailErrorMessage = nil
            selectedDetail = makeOfflineDetail(for: result, appState: appState)
            if result.record.kind == .formula && result.isInstalled && result.record.token == "jq" {
                selectedRequiredBy = []
            }
            return
        }

        isLoadingDetail = true
        detailErrorMessage = nil
        selectedDetail = makeOfflineDetail(for: result, appState: appState)

        detailLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let liveDetail = try await appState.brewService.detail(
                    token: result.record.token,
                    kind: result.record.kind
                )
                guard !Task.isCancelled, self.selectedResultID == targetID else { return }
                self.selectedDetail = liveDetail
                self.isLoadingDetail = false
            } catch {
                guard !Task.isCancelled, self.selectedResultID == targetID else { return }
                self.isLoadingDetail = false
                self.detailErrorMessage = CredentialRedactor.redact(error.localizedDescription)
            }
        }

        if result.record.kind == .formula && result.isInstalled {
            loadRequiredBy(for: result, targetID: targetID, appState: appState)
        }
    }

    internal func loadRequiredBy(for result: BrewSearchResult, targetID: String, appState: AppShellState) {
        requiredByLoadTask?.cancel()
        isLoadingRequiredBy = true
        let token = result.record.token
        requiredByLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let dependents = (try? await appState.brewService.usesInstalled(formula: token)) ?? []
            guard !Task.isCancelled, self.selectedResultID == targetID else { return }
            self.selectedRequiredBy = dependents
            self.isLoadingRequiredBy = false
        }
    }

    internal func makeOfflineDetail(for result: BrewSearchResult, appState: AppShellState) -> BrewPackageDetail {
        let installed = try? appState.catalogStore.installedRecord(kind: result.record.kind, token: result.record.token)
        let installedVersions = [result.installedVersion ?? installed?.installedVersion].compactMap { $0 }
        let sampleCaveats: String? =
            if result.record.hasPkgArtifact {
                String(
                    localized: "brew.caveat.fallback_pkg_elevation",
                    defaultValue:
                        "This Cask installs a .pkg system installer and requires administrator authentication in the terminal drawer.",
                    table: "CoreViews"
                )
            } else if result.record.runtimeOwner == "vfox" {
                String(
                    localized: "brew.caveat.fallback_runtime_vfox",
                    defaultValue:
                        "Managed language runtime: CmdRack recommends installing this runtime via SDKs · vfox to avoid PATH shadowing.",
                    table: "CoreViews"
                )
            } else {
                nil
            }

        return BrewPackageDetail(
            kind: result.record.kind,
            token: result.record.token,
            fullName: result.record.fullName,
            displayName: result.record.displayName,
            desc: result.record.desc,
            homepage: "",
            version: result.record.version,
            tap: result.record.tap,
            installedVersions: installedVersions,
            outdated: result.outdated,
            pinned: result.pinned || installed?.pinned == true,
            pinnedVersion: result.pinnedVersion ?? installed?.pinnedVersion,
            installedOnRequest: result.installedOnRequest ?? installed?.installedOnRequest,
            hasService: result.hasService || installed?.hasService == true,
            kegOnly: result.kegOnly || installed?.kegOnly == true,
            autoUpdates: result.autoUpdates || installed?.autoUpdates == true,
            dependencies: [],
            caveats: sampleCaveats,
            appPaths: installed?.appPaths ?? [],
            hasPkgArtifact: result.record.hasPkgArtifact,
            requiresElevation: result.record.hasPkgArtifact,
            deprecated: result.record.deprecated,
            disabled: result.record.disabled
        )
    }

    // MARK: - Text Sanitization Helper

    static func sanitizeMultilineUntrustedText(_ text: String, maxLength: Int = 2000) -> String {
        let redacted = CredentialRedactor.redact(text)
        let lines = redacted.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let sanitizedLines = lines.map { line -> String in
            let raw = String(line)
            if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                return ""
            }
            return CredentialRedactor.sanitizeUntrustedText(raw, maxLength: 400)
        }
        let joined = sanitizedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard joined.count > maxLength else { return joined }
        return String(joined.prefix(maxLength - 1)) + "…"
    }

}
