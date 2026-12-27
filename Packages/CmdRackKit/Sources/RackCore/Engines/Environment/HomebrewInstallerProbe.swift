import CryptoKit
public import Foundation

extension EnvironmentProbeService {
    // MARK: - Homebrew .pkg Supply-Chain Download & Verification

    /// Validates that `url` uses HTTPS:443 on Homebrew's strict download host allowlist
    /// (`github.com` under `/Homebrew/brew/...*.pkg`, `objects.githubusercontent.com`,
    /// `release-assets.githubusercontent.com`, or `github-releases.githubusercontent.com`).
    public static func validateHomebrewInstallerURL(_ url: URL) throws(RackError) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" else {
            throw .pkgSignatureInvalid(
                detail: "Homebrew installer download must use HTTPS (got '\(url.scheme ?? "none")')."
            )
        }

        if url.user != nil || url.password != nil {
            throw .pkgSignatureInvalid(
                detail: "Homebrew installer URL must not embed credentials."
            )
        }

        if let port = url.port, port != 443 {
            throw .pkgSignatureInvalid(
                detail: "Homebrew installer URL must use standard HTTPS port 443 (got \(port))."
            )
        }

        guard let host = url.host?.lowercased(), !host.isEmpty else {
            throw .pkgSignatureInvalid(detail: "Homebrew installer URL is missing a host.")
        }

        let loweredRawPath = url.absoluteString.lowercased()
        if url.pathComponents.contains("..") || loweredRawPath.contains("%2e%2e") {
            throw .pkgSignatureInvalid(detail: "Homebrew installer URL contains forbidden path traversal.")
        }

        if host == allowedGitHubHost {
            let components = url.pathComponents
            guard components.count >= 4,
                components[0] == "/",
                components[1].lowercased() == "homebrew",
                components[2].lowercased() == "brew",
                url.lastPathComponent.lowercased().hasSuffix(".pkg")
            else {
                throw .pkgSignatureInvalid(
                    detail: "GitHub installer URL must reside under /Homebrew/brew/ and point to a .pkg asset."
                )
            }
        } else if allowedReleaseDeliveryHosts.contains(host) {
            guard url.path.count > 1 else {
                throw .pkgSignatureInvalid(
                    detail: "Homebrew release object URL is missing a valid asset path."
                )
            }
        } else {
            throw .pkgSignatureInvalid(
                detail: "Untrusted Homebrew installer host '\(host)'."
            )
        }
    }

    /// Streams a Homebrew `.pkg` installer into a private per-call `0o700` subdirectory under
    /// `paths.downloadsDirURL`, validates every HTTP redirect against the strict allowlist before
    /// following it, and verifies `CryptoKit.SHA256`, `pkgutil --check-signature`, and
    /// `spctl -a -vv --type install`.
    ///
    /// On ANY download or verification failure, removes the private per-call directory and surfaces
    /// both the original error and any cleanup error if removal fails.
    public func downloadAndVerifyHomebrewInstaller(
        from downloadURL: URL,
        expectedSHA256: String? = nil,
        proxyConfig: ProxyConfig? = nil,
        onProgress: (@Sendable (HTTPDownloadProgress) -> Void)? = nil
    ) async throws(RackError) -> VerifiedInstallerPackage {
        try Self.validateHomebrewInstallerURL(downloadURL)
        try ensureSecureDownloadsDirectory()

        let sessionDirURL = paths.downloadsDirURL.appendingPathComponent(
            UUID().uuidString.lowercased(),
            isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(at: sessionDirURL, withIntermediateDirectories: false)
        } catch {
            throw .ioError(path: sessionDirURL.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: sessionDirURL.path)

        let destinationURL = sessionDirURL.appendingPathComponent(
            Self.safeInstallerFilename(from: downloadURL),
            isDirectory: false
        )

        do {
            let downloadResult = try await httpFetcher.download(
                url: downloadURL,
                to: destinationURL,
                headers: [:],
                minimumRequiredBytes: minimumInstallerDiskSpaceBytes,
                timeoutTier: .largeDownload,
                proxyConfig: proxyConfig,
                redirectValidator: { redirectURL throws(RackError) in
                    try Self.validateHomebrewInstallerURL(redirectURL)
                },
                onProgress: onProgress
            )

            let (teamID, sha256) = try await verifyDownloadedHomebrewInstaller(
                at: downloadResult.fileURL,
                expectedSHA256: expectedSHA256
            )
            return VerifiedInstallerPackage(
                fileURL: downloadResult.fileURL,
                teamID: teamID,
                sha256: sha256,
                bytesWritten: downloadResult.bytesWritten
            )
        } catch {
            try cleanupFailedInstallerDirectory(sessionDirURL, originalError: error)
            throw error
        }
    }

    /// Computes the lowercase hex SHA-256 digest of a file using streaming `FileHandle` chunks
    /// and `CryptoKit.SHA256` with zero `unsafe` pointers.
    public static func computeSHA256Hex(of fileURL: URL) throws(RackError) -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }

        let digest = hasher.finalize()
        return hexString(from: digest)
    }

    // MARK: - Signature Verification Helpers

    internal func verifyDownloadedHomebrewInstaller(
        at pkgURL: URL,
        expectedSHA256: String?
    ) async throws(RackError) -> (teamID: String, sha256: String) {
        let fileStatus = try UnsafeDarwinBridge.inspectPathStrict(pkgURL.path)
        guard fileStatus.exists, !fileStatus.isSymlink else {
            throw .pkgSignatureInvalid(
                detail: "Downloaded installer is missing or is a symbolic link."
            )
        }

        let actualSHA256: String
        do {
            actualSHA256 = try Self.computeSHA256Hex(of: pkgURL)
        } catch {
            throw .pkgSignatureInvalid(
                detail: "Failed to hash downloaded installer: \(error.errorDescription ?? error.code)"
            )
        }

        if let expectedSHA256 {
            let normalizedExpected = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.isValidSHA256Hex(normalizedExpected) else {
                throw .pkgSignatureInvalid(detail: "Expected SHA-256 digest is malformed.")
            }
            guard actualSHA256 == normalizedExpected else {
                throw .pkgSignatureInvalid(
                    detail: "SHA-256 mismatch (expected \(normalizedExpected), got \(actualSHA256))."
                )
            }
        }

        let pkgutilSpec = CommandSpec(
            executablePath: "/usr/sbin/pkgutil",
            arguments: ["--check-signature", pkgURL.path],
            workingDirectory: pkgURL.deletingLastPathComponent().path,
            timeout: Self.signatureCommandTimeout
        )
        let pkgutilOutput: CommandOutput
        do {
            pkgutilOutput = try await commandRunner.run(pkgutilSpec)
        } catch {
            throw .pkgSignatureInvalid(
                detail: "pkgutil --check-signature failed: \(error.errorDescription ?? error.code)"
            )
        }

        let pkgutilCombined = pkgutilOutput.stdoutString + "\n" + pkgutilOutput.stderrString
        let teamID = try Self.validatePkgutilOutput(
            pkgutilCombined,
            allowedTeamIDs: allowedHomebrewTeamIDs
        )

        let spctlSpec = CommandSpec(
            executablePath: "/usr/sbin/spctl",
            arguments: ["-a", "-vv", "--type", "install", pkgURL.path],
            workingDirectory: pkgURL.deletingLastPathComponent().path,
            timeout: Self.signatureCommandTimeout
        )
        let spctlOutput: CommandOutput
        do {
            spctlOutput = try await commandRunner.run(spctlSpec)
        } catch {
            throw .pkgSignatureInvalid(
                detail: "spctl assessment failed: \(error.errorDescription ?? error.code)"
            )
        }

        let spctlCombined = spctlOutput.stdoutString + "\n" + spctlOutput.stderrString
        try Self.validateSpctlOutput(spctlCombined, allowedTeamIDs: allowedHomebrewTeamIDs)

        return (teamID: teamID, sha256: actualSHA256)
    }

    internal func cleanupFailedInstallerDirectory(
        _ sessionDirURL: URL,
        originalError: RackError
    ) throws(RackError) {
        let status: UnsafeDarwinBridge.SymlinkStatus
        do {
            status = try UnsafeDarwinBridge.inspectPathStrict(sessionDirURL.path)
        } catch let inspectError {
            throw Self.combineInstallerAndCleanupError(
                originalError: originalError,
                cleanupPath: sessionDirURL.path,
                cleanupDetail: inspectError.errorDescription ?? inspectError.code
            )
        }
        guard status.exists else { return }

        do {
            try itemRemover(sessionDirURL)
        } catch {
            throw Self.combineInstallerAndCleanupError(
                originalError: originalError,
                cleanupPath: sessionDirURL.path,
                cleanupDetail: error.localizedDescription
            )
        }
    }

    internal static func combineInstallerAndCleanupError(
        originalError: RackError,
        cleanupPath: String,
        cleanupDetail: String
    ) -> RackError {
        let redactedCleanup = CredentialRedactor.redact(cleanupDetail)
        if case let .pkgSignatureInvalid(detail) = originalError {
            return .pkgSignatureInvalid(
                detail:
                    "\(detail) (Cleanup of temporary installer directory '\(cleanupPath)' also failed: \(redactedCleanup))"
            )
        }
        let originalSummary = CredentialRedactor.redact(originalError.errorDescription ?? originalError.code)
        return .ioError(
            path: cleanupPath,
            detail: "Installer download failed (\(originalSummary)) and cleanup also failed: \(redactedCleanup)"
        )
    }

    internal static func validatePkgutilOutput(
        _ output: String,
        allowedTeamIDs: Set<String>
    ) throws(RackError) -> String {
        let lowered = output.lowercased()
        guard lowered.contains("signed by a developer certificate issued by apple"),
            !lowered.contains("not signed"),
            !lowered.contains("has since expired"),
            !lowered.contains("invalid")
        else {
            throw .pkgSignatureInvalid(
                detail: "pkgutil did not confirm a valid Apple-issued distribution signature."
            )
        }

        guard output.contains("Developer ID Certification Authority"),
            output.contains("Apple Root CA")
        else {
            throw .pkgSignatureInvalid(
                detail: "pkgutil certificate chain is missing Apple Developer ID root authorities."
            )
        }

        guard let teamID = extractDeveloperIDInstallerTeamID(from: output) else {
            throw .pkgSignatureInvalid(
                detail: "Could not locate Developer ID Installer Team ID in pkgutil output."
            )
        }

        guard allowedTeamIDs.contains(teamID) else {
            throw .pkgSignatureInvalid(
                detail: "Unexpected Homebrew installer Team ID '\(teamID)'."
            )
        }

        return teamID
    }

    internal static func validateSpctlOutput(
        _ output: String,
        allowedTeamIDs: Set<String>
    ) throws(RackError) {
        let lowered = output.lowercased()
        guard lowered.contains("accepted"), !lowered.contains("rejected") else {
            throw .pkgSignatureInvalid(detail: "Gatekeeper spctl did not accept the installer package.")
        }
        guard lowered.contains("notarized developer id") else {
            throw .pkgSignatureInvalid(detail: "Gatekeeper spctl did not confirm Notarized Developer ID.")
        }
        if let originLine = output.split(whereSeparator: \.isNewline).first(where: {
            $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("origin=")
        }) {
            guard let teamID = extractTeamIDInParentheses(from: String(originLine)),
                allowedTeamIDs.contains(teamID)
            else {
                throw .pkgSignatureInvalid(
                    detail: "Gatekeeper spctl origin Team ID does not match allowed Homebrew Team IDs."
                )
            }
        }
    }

    internal static func safeInstallerFilename(from url: URL) -> String {
        let candidate = url.lastPathComponent
        if candidate.lowercased().hasSuffix(".pkg"),
            !candidate.isEmpty,
            !candidate.contains("/"),
            !candidate.contains("..")
        {
            return candidate
        }
        return "Homebrew-\(UUID().uuidString.lowercased()).pkg"
    }

    internal static func extractDeveloperIDInstallerTeamID(from output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("Developer ID Installer:") else {
                continue
            }
            if let teamID = extractTeamIDInParentheses(from: line) {
                return teamID
            }
        }
        return nil
    }

    internal static func extractTeamIDInParentheses(from line: String) -> String? {
        guard let open = line.lastIndex(of: "("),
            let close = line.lastIndex(of: ")"),
            open < close
        else {
            return nil
        }
        let candidate = String(line[line.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        guard candidate.count == 10 else { return nil }
        for scalar in candidate.unicodeScalars {
            let v = scalar.value
            let isUpperOrDigit = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A)
            if !isUpperOrDigit {
                return nil
            }
        }
        return candidate
    }

    internal static func isValidSHA256Hex(_ hex: String) -> Bool {
        guard hex.count == 64 else { return false }
        for scalar in hex.unicodeScalars {
            let v = scalar.value
            let isHex =
                (v >= 0x30 && v <= 0x39)
                || (v >= 0x61 && v <= 0x66)
            if !isHex {
                return false
            }
        }
        return true
    }

    internal static func hexString(from digest: SHA256.Digest) -> String {
        var chars: [Character] = []
        chars.reserveCapacity(64)
        for byte in digest {
            chars.append(hexLookup[Int(byte >> 4)])
            chars.append(hexLookup[Int(byte & 0x0F)])
        }
        return String(chars)
    }

}
