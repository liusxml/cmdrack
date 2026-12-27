public import Foundation

/// Manages single-use, pure-intent `ActionPlan` files under `Application Support/CmdRack/plans/`.
/// Enforces strict UUID validation, `lstat` symlink & UID owner checks, `0o700` dir + `0o600`
/// atomic writes, 50-file LRU quota eviction, TTL expiry, and delete-on-consume anti-replay.
public struct PlanStore: Sendable {
    public static let maxStoredPlans = 50

    public let paths: AppPaths
    public let maxStoredPlans: Int
    private let currentUserIDProvider: @Sendable () -> UInt32

    public init(paths: AppPaths, maxStoredPlans: Int = PlanStore.maxStoredPlans) {
        self.init(
            paths: paths,
            maxStoredPlans: maxStoredPlans,
            currentUserIDProvider: UnsafeDarwinBridge.currentUserID
        )
    }

    internal init(
        paths: AppPaths,
        maxStoredPlans: Int = PlanStore.maxStoredPlans,
        currentUserIDProvider: @escaping @Sendable () -> UInt32
    ) {
        self.paths = paths
        self.maxStoredPlans = max(1, maxStoredPlans)
        self.currentUserIDProvider = currentUserIDProvider
    }

    @discardableResult
    public func save(_ plan: ActionPlan, now: Date = Date()) throws(RackError) -> URL {
        try validatePlanStructure(plan, rawID: plan.planID.uuidString.lowercased())

        let payload: Data
        do {
            payload = try Self.makePlanJSONEncoder().encode(plan)
        } catch {
            throw .jsonDecodeFailed(source: "ActionPlan", detail: error.localizedDescription)
        }

        let plansDirURL = paths.plansDirURL
        try ensureSecurePlansDirectory(at: plansDirURL)

        let lockURL = plansDirURL.appendingPathComponent(".plans.lock", isDirectory: false)
        let fileURL = planFileURL(for: plan.planID)

        try AdvisoryFileLock.withExclusiveLock(at: lockURL) { () throws(RackError) in
            let targetStatus = UnsafeDarwinBridge.inspectPath(fileURL.path)
            if targetStatus.exists && targetStatus.isSymlink {
                let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: fileURL.path)) ?? ""
                throw .configSymlinkDetected(path: fileURL.path, target: destination)
            }
            try UnsafeDarwinBridge.createSecureFileAtomically(
                atPath: fileURL.path,
                permissions: 0o600,
                contents: payload
            )
            pruneExpiredAndExcessPlans(
                in: plansDirURL,
                now: now,
                excluding: fileURL,
                keepOtherAtMost: maxStoredPlans - 1
            )
        }
        return fileURL
    }

    public func consume(planID rawPlanID: String, now: Date = Date()) throws(RackError) -> ActionPlan {
        let uuid = try parseStrictPlanUUID(rawPlanID)
        let canonicalID = uuid.uuidString.lowercased()

        let plansDirStatus = UnsafeDarwinBridge.inspectPath(paths.plansDirURL.path)
        if plansDirStatus.exists && plansDirStatus.isSymlink {
            let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: paths.plansDirURL.path)) ?? ""
            throw .configSymlinkDetected(path: paths.plansDirURL.path, target: destination)
        }

        let fileURL = planFileURL(for: uuid)
        let status = UnsafeDarwinBridge.inspectPath(fileURL.path)
        guard status.exists else { throw .planNotFoundOrExpired(planID: canonicalID) }
        if status.isSymlink {
            let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: fileURL.path)) ?? ""
            throw .configSymlinkDetected(path: fileURL.path, target: destination)
        }
        guard status.ownerUID == currentUserIDProvider() else {
            throw .planNotFoundOrExpired(planID: canonicalID)
        }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }

        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            throw .planNotFoundOrExpired(planID: canonicalID)
        } catch {
            throw .ioError(path: fileURL.path, detail: error.localizedDescription)
        }

        let plan: ActionPlan
        do {
            plan = try Self.makePlanJSONDecoder().decode(ActionPlan.self, from: data)
        } catch {
            throw .jsonDecodeFailed(source: "ActionPlan", detail: error.localizedDescription)
        }

        guard plan.planID == uuid else { throw .invalidPlanID(raw: rawPlanID) }
        try validatePlanStructure(plan, rawID: rawPlanID)
        guard !plan.isExpired(at: now) else { throw .planNotFoundOrExpired(planID: canonicalID) }
        return plan
    }

    private func planFileURL(for planID: UUID) -> URL {
        paths.plansDirURL.appendingPathComponent("\(planID.uuidString.lowercased()).json", isDirectory: false)
    }

    private func parseStrictPlanUUID(_ rawPlanID: String) throws(RackError) -> UUID {
        let trimmed = rawPlanID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == rawPlanID, rawPlanID.count == 36,
            !rawPlanID.contains("/"), !rawPlanID.contains("\\"), !rawPlanID.contains(".."),
            let uuid = UUID(uuidString: rawPlanID)
        else {
            throw .invalidPlanID(raw: rawPlanID)
        }
        return uuid
    }

    private func validatePlanStructure(_ plan: ActionPlan, rawID: String) throws(RackError) {
        guard plan.schemaVersion == ActionPlan.currentSchemaVersion, !plan.operations.isEmpty else {
            throw .invalidPlanID(raw: rawID)
        }
        for operation in plan.operations where !operation.hasValidTarget {
            throw .invalidPlanID(raw: operation.target)
        }
    }

    private func ensureSecurePlansDirectory(at url: URL) throws(RackError) {
        let status = UnsafeDarwinBridge.inspectPath(url.path)
        if status.exists && status.isSymlink {
            let destination = (try? UnsafeDarwinBridge.readSymlinkDestination(atPath: url.path)) ?? ""
            throw .configSymlinkDetected(path: url.path, target: destination)
        }
        if status.exists && status.ownerUID != currentUserIDProvider() {
            throw .ioError(path: url.path, detail: "Plans directory is not owned by the current user.")
        }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw .ioError(path: url.path, detail: error.localizedDescription)
        }
        try UnsafeDarwinBridge.setPermissionsOrThrow(0o700, atPath: url.path)
    }

    private static func makePlanJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, dateEncoder in
            var container = dateEncoder.singleValueContainer()
            try container.encode(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date))
        }
        return encoder
    }

    private static func makePlanJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dateDecoder in
            let container = try dateDecoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) { return date }
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 timestamp: '\(raw)'."
            )
        }
        return decoder
    }

    private func pruneExpiredAndExcessPlans(
        in dirURL: URL,
        now: Date,
        excluding protectedURL: URL,
        keepOtherAtMost: Int
    ) {
        let fileManager = FileManager.default
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
        else { return }

        let protectedPath = protectedURL.standardizedFileURL.path
        let decoder = Self.makePlanJSONDecoder()
        var validCandidates: [(url: URL, timestamp: Date, name: String)] = []

        for entryURL in entries where entryURL.pathExtension.lowercased() == "json" {
            if entryURL.standardizedFileURL.path == protectedPath { continue }
            let status = UnsafeDarwinBridge.inspectPath(entryURL.path)
            if !status.exists || status.isSymlink { continue }
            guard let data = try? Data(contentsOf: entryURL),
                let existing = try? decoder.decode(ActionPlan.self, from: data)
            else {
                try? fileManager.removeItem(at: entryURL)
                continue
            }
            if existing.isExpired(at: now) {
                try? fileManager.removeItem(at: entryURL)
                continue
            }
            validCandidates.append((url: entryURL, timestamp: existing.createdAt, name: entryURL.lastPathComponent))
        }

        let maxOthers = max(0, keepOtherAtMost)
        guard validCandidates.count > maxOthers else { return }
        validCandidates.sort { lhs, rhs in
            lhs.timestamp != rhs.timestamp ? lhs.timestamp < rhs.timestamp : lhs.name < rhs.name
        }
        for candidate in validCandidates.prefix(validCandidates.count - maxOthers) {
            try? fileManager.removeItem(at: candidate.url)
        }
    }
}
