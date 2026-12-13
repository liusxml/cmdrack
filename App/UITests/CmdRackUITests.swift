import AppKit
import Foundation
import XCTest

@MainActor
final class CmdRackUITests: XCTestCase {
    private var tempRootURL: URL?
    private var app: XCUIApplication?

    override func setUp() async throws {
        continueAfterFailure = false

        let baseTempURL = FileManager.default.temporaryDirectory
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let rootURL = baseTempURL.appendingPathComponent(
            "cmdrack-uitest-\(UUID().uuidString.lowercased())",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        tempRootURL = rootURL
    }

    override func tearDown() async throws {
        if let runningApp = app {
            runningApp.terminate()
            app = nil
        }

        if let rootURL = tempRootURL {
            try? FileManager.default.removeItem(at: rootURL)
            tempRootURL = nil
        }
    }

    // MARK: - CUJ 1: Navigation & Terminal Drawer

    func testCuj1NavigationAndTerminalDrawer() throws {
        let app = try launchApp()

        let sectionExpectations: [(navID: String, landmarkID: String)] = [
            ("cmdrack.nav.overview", "cmdrack.overview.refresh"),
            ("cmdrack.nav.brew", "cmdrack.brew.search"),
            ("cmdrack.nav.vfox", "cmdrack.vfox.search"),
            ("cmdrack.nav.quicklaunch", "cmdrack.quicklaunch.search"),
            ("cmdrack.nav.terminal", "cmdrack.terminal.save"),
            ("cmdrack.nav.mcp", "cmdrack.mcp.exportSkill"),
        ]

        for entry in sectionExpectations {
            let navItem = element(in: app, identifier: entry.navID)
            XCTAssertTrue(
                navItem.waitForExistence(timeout: 8),
                "Expected sidebar navigation item '\(entry.navID)' to exist."
            )
        }

        for entry in sectionExpectations {
            selectSidebarSection(entry.navID, in: app)
            let landmark = element(in: app, identifier: entry.landmarkID)
            XCTAssertTrue(
                landmark.waitForExistence(timeout: 5),
                "Expected section landmark '\(entry.landmarkID)' after selecting '\(entry.navID)'."
            )
        }

        let toolbarDrawerButton = element(in: app, identifier: "cmdrack.toolbar.drawer")
        XCTAssertTrue(
            toolbarDrawerButton.waitForExistence(timeout: 5),
            "Expected toolbar terminal drawer toggle 'cmdrack.toolbar.drawer' to exist."
        )

        let drawerToggleButton = element(in: app, identifier: "cmdrack.drawer.toggle")
        XCTAssertTrue(
            drawerToggleButton.waitForExistence(timeout: 5),
            "Expected bottom terminal drawer toggle 'cmdrack.drawer.toggle' to exist."
        )

        let drawerContent = element(in: app, identifier: "cmdrack.drawer.content")
        XCTAssertFalse(
            drawerContent.exists,
            "Expected terminal drawer content to start collapsed before toggling."
        )

        toolbarDrawerButton.click()
        XCTAssertTrue(
            drawerContent.waitForExistence(timeout: 5),
            "Expected expanded terminal drawer content 'cmdrack.drawer.content' after clicking toolbar toggle."
        )

        drawerToggleButton.click()
        XCTAssertTrue(
            waitForDisappearance(of: drawerContent, timeout: 5),
            "Expected terminal drawer content 'cmdrack.drawer.content' to disappear after collapsing."
        )
    }

    // MARK: - CUJ 2: Onboarding Flow

    func testCuj2OnboardingFlow() throws {
        let app = try launchApp(extraEnvironment: [
            "CMDRACK_UI_TEST_SHOW_ONBOARDING": "1"
        ])

        let skipButton = element(in: app, identifier: "cmdrack.onboarding.skip")
        XCTAssertTrue(
            skipButton.waitForExistence(timeout: 8),
            "Expected Onboarding skip button 'cmdrack.onboarding.skip' to appear."
        )

        let nextButton = element(in: app, identifier: "cmdrack.onboarding.next")
        let doneButton = element(in: app, identifier: "cmdrack.onboarding.done")
        XCTAssertTrue(
            nextButton.waitForExistence(timeout: 5) || doneButton.waitForExistence(timeout: 2),
            "Expected Onboarding primary step control ('cmdrack.onboarding.next' or 'cmdrack.onboarding.done')."
        )

        let retryButton = element(in: app, identifier: "cmdrack.onboarding.retry")
        XCTAssertTrue(
            retryButton.waitForExistence(timeout: 5),
            "Expected Onboarding retry probe control 'cmdrack.onboarding.retry'."
        )

        if doneButton.exists && doneButton.isHittable {
            doneButton.click()
        } else {
            skipButton.click()
        }

        XCTAssertTrue(
            waitForDisappearance(of: skipButton, timeout: 6),
            "Expected Onboarding sheet to dismiss cleanly."
        )

        let overviewNav = element(in: app, identifier: "cmdrack.nav.overview")
        XCTAssertTrue(
            overviewNav.waitForExistence(timeout: 5),
            "Expected main shell navigation to remain accessible after dismissing Onboarding."
        )
    }

    // MARK: - CUJ 3: Apps · brew Runtime Guardrail Redirect

    func testCuj3BrewRuntimeGuardrailRedirect() throws {
        let app = try launchApp()
        selectSidebarSection("cmdrack.nav.brew", in: app)

        let searchField = textField(in: app, identifier: "cmdrack.brew.search")
        XCTAssertTrue(
            searchField.waitForExistence(timeout: 5),
            "Expected Brew search field 'cmdrack.brew.search' to exist."
        )

        clearAndType("node", into: searchField)

        let guardrailCard = element(in: app, identifier: "cmdrack.brew.guardrailCard")
        XCTAssertTrue(
            guardrailCard.waitForExistence(timeout: 6),
            "Expected runtime guardrail redirect card 'cmdrack.brew.guardrailCard' when searching 'node'."
        )

        let escapeToggle = element(in: app, identifier: "cmdrack.brew.escapeToggle")
        XCTAssertTrue(
            escapeToggle.waitForExistence(timeout: 5),
            "Expected collapsed Homebrew override disclosure 'cmdrack.brew.escapeToggle'."
        )

        let bypassInstallButton = element(in: app, identifier: "cmdrack.brew.guardrailBypassInstall")
        XCTAssertFalse(
            bypassInstallButton.exists,
            "Expected Homebrew override install action to stay collapsed until explicitly expanded."
        )
    }

    // MARK: - CUJ 4: Quick Launch & Floating Panel

    func testCuj4QuickLaunchAndFloatingPanel() throws {
        let app = try launchApp()
        selectSidebarSection("cmdrack.nav.quicklaunch", in: app)

        let searchField = textField(in: app, identifier: "cmdrack.quicklaunch.search")
        XCTAssertTrue(
            searchField.waitForExistence(timeout: 5),
            "Expected Quick Launch filter field 'cmdrack.quicklaunch.search' to exist."
        )

        let testLauncherButton = element(in: app, identifier: "cmdrack.quicklaunch.testLauncher")
        XCTAssertTrue(
            testLauncherButton.waitForExistence(timeout: 5),
            "Expected 'cmdrack.quicklaunch.testLauncher' button to exist."
        )
        testLauncherButton.click()

        let panelInput = textField(in: app, identifier: "cmdrack.quicklaunch.panelInput")
        XCTAssertTrue(
            panelInput.waitForExistence(timeout: 6),
            "Expected floating Quick Launcher input 'cmdrack.quicklaunch.panelInput' to appear."
        )

        clearAndType("ce", into: panelInput)
        panelInput.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        XCTAssertTrue(
            waitForDisappearance(of: panelInput, timeout: 5),
            "Expected Escape to dismiss the floating Quick Launcher panel."
        )
    }

    // MARK: - CUJ 5: Terminal Tools Protected Env Guard

    func testCuj5TerminalToolsProtectedEnvGuard() throws {
        let app = try launchApp()
        selectSidebarSection("cmdrack.nav.terminal", in: app)

        let saveShellButton = element(in: app, identifier: "cmdrack.terminal.save")
        XCTAssertTrue(
            saveShellButton.waitForExistence(timeout: 6),
            "Expected Terminal Tools header action 'cmdrack.terminal.save' to load."
        )

        let addEnvButton = element(in: app, identifier: "cmdrack.terminal.addEnv")
        XCTAssertTrue(
            addEnvButton.waitForExistence(timeout: 6),
            "Expected 'cmdrack.terminal.addEnv' button to exist."
        )
        scrollUntilHittable(addEnvButton, in: app)
        addEnvButton.click()

        let envNameField = textField(in: app, identifier: "cmdrack.terminal.envNameField")
        XCTAssertTrue(
            envNameField.waitForExistence(timeout: 5),
            "Expected environment variable name field 'cmdrack.terminal.envNameField' to exist."
        )
        scrollUntilHittable(envNameField, in: app)
        clearAndType("PATH", into: envNameField)

        let validationError = element(in: app, identifier: "cmdrack.terminal.envValidationError")
        XCTAssertTrue(
            validationError.waitForExistence(timeout: 5),
            "Expected protected variable validation error 'cmdrack.terminal.envValidationError' for PATH."
        )

        let envSaveButton = element(in: app, identifier: "cmdrack.terminal.envSaveButton")
        XCTAssertTrue(envSaveButton.waitForExistence(timeout: 3))
        XCTAssertFalse(
            envSaveButton.isEnabled,
            "Expected saving a protected environment variable (PATH) to remain blocked."
        )
    }

    // MARK: - CUJ 6: Deep-Link PlanReviewSheet Approval Flow

    func testCuj6DeepLinkPlanReviewSheetApprovalFlow() throws {
        let rootURL = try XCTUnwrap(tempRootURL)
        let planUUID = UUID()
        let planFileURL = try writePureIntentPlanFile(
            rootURL: rootURL,
            planID: planUUID
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: planFileURL.path),
            "Expected staged 0600 ActionPlan JSON file to exist before launching."
        )

        let deepLink = "cmdrack://review-plan/\(planUUID.uuidString.lowercased())"
        let app = try launchApp(extraEnvironment: [
            "CMDRACK_UI_TEST_INITIAL_URL": deepLink
        ])

        let confirmButton = element(in: app, identifier: "cmdrack.plan.confirm")
        XCTAssertTrue(
            confirmButton.waitForExistence(timeout: 8),
            "Expected PlanReviewSheet confirm button 'cmdrack.plan.confirm' to appear."
        )

        let cancelButton = element(in: app, identifier: "cmdrack.plan.cancel")
        XCTAssertTrue(
            cancelButton.waitForExistence(timeout: 5),
            "Expected PlanReviewSheet cancel button 'cmdrack.plan.cancel' to appear."
        )

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: planFileURL.path),
            "Expected staged ActionPlan file to be single-use deleted immediately on consume."
        )

        cancelButton.click()

        XCTAssertTrue(
            waitForDisappearance(of: cancelButton, timeout: 6),
            "Expected cancelling PlanReviewSheet to dismiss the sheet cleanly."
        )

        let drawerCancelButton = element(in: app, identifier: "cmdrack.drawer.cancel")
        XCTAssertFalse(
            drawerCancelButton.exists,
            "Expected cancelling PlanReviewSheet not to start any execution task."
        )
    }

    // MARK: - Helpers

    private func launchApp(extraEnvironment: [String: String] = [:]) throws -> XCUIApplication {
        let rootURL = try XCTUnwrap(tempRootURL)
        let application = XCUIApplication()
        application.launchEnvironment["CMDRACK_UI_TEST_MODE"] = "1"
        application.launchEnvironment["CMDRACK_UI_TEST_ROOT"] = rootURL.path
        for (key, value) in extraEnvironment {
            application.launchEnvironment[key] = value
        }
        application.launch()
        application.activate()
        app = application
        return application
    }

    private func element(in application: XCUIApplication, identifier: String) -> XCUIElement {
        application.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func textField(in application: XCUIApplication, identifier: String) -> XCUIElement {
        application.textFields.matching(identifier: identifier).firstMatch
    }

    private func selectSidebarSection(_ identifier: String, in application: XCUIApplication) {
        let navItem = element(in: application, identifier: identifier)
        XCTAssertTrue(
            navItem.waitForExistence(timeout: 6),
            "Sidebar item '\(identifier)' should exist before clicking."
        )
        navItem.click()
    }

    private func clearAndType(_ text: String, into field: XCUIElement) {
        let pasteboard = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]]? =
            pasteboard.accessBehavior == .alwaysAllow
            ? snapshotPasteboardItems(from: pasteboard)
            : nil

        pasteboard.prepareForNewContents(with: .currentHostOnly)
        XCTAssertTrue(
            pasteboard.setString(text, forType: .string),
            "Expected local general pasteboard write to succeed."
        )
        let injectedChangeCount = pasteboard.changeCount

        defer {
            if pasteboard.changeCount == injectedChangeCount {
                restorePasteboard(savedItems, to: pasteboard)
            }
        }

        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeKey("v", modifierFlags: .command)
    }

    private func snapshotPasteboardItems(from pasteboard: NSPasteboard) -> [[(NSPasteboard.PasteboardType, Data)]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
        }
    }

    private func restorePasteboard(
        _ snapshot: [[(NSPasteboard.PasteboardType, Data)]]?,
        to pasteboard: NSPasteboard
    ) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard let snapshot, !snapshot.isEmpty else { return }

        let restoredItems: [NSPasteboardItem] = snapshot.compactMap { entries in
            guard !entries.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for (type, data) in entries {
                item.setData(data, forType: type)
            }
            return item
        }
        if !restoredItems.isEmpty {
            _ = pasteboard.writeObjects(restoredItems)
        }
    }

    private func scrollUntilHittable(
        _ target: XCUIElement,
        in application: XCUIApplication,
        maxAttempts: Int = 6
    ) {
        guard !target.isHittable else { return }

        let scrollViews = application.scrollViews.allElementsBoundByIndex
        let candidate =
            scrollViews.last(where: { $0.exists && $0.frame.width > 300 && $0.frame.height > 200 })
            ?? application.scrollViews.firstMatch

        guard candidate.exists else { return }

        for _ in 0..<maxAttempts {
            if target.isHittable {
                return
            }
            candidate.scroll(byDeltaX: 0, deltaY: -220)
        }
    }

    private func waitForDisappearance(of target: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: target)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func writePureIntentPlanFile(rootURL: URL, planID: UUID) throws -> URL {
        let plansDirURL =
            rootURL
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("CmdRack", isDirectory: true)
            .appendingPathComponent("plans", isDirectory: true)

        try FileManager.default.createDirectory(
            at: plansDirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: plansDirURL.path)

        let now = Date()
        let payload = StagedPureIntentPlan(
            schemaVersion: 1,
            planID: planID.uuidString.lowercased(),
            createdAt: now,
            expiresAt: now.addingTimeInterval(30 * 60),
            source: "mcp",
            operations: [
                StagedPureIntentOperation(
                    engine: "vfox",
                    action: "install",
                    target: "nodejs",
                    version: "22.14.0",
                    projectPath: nil
                )
            ]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)

        let fileURL = plansDirURL.appendingPathComponent(
            "\(planID.uuidString.lowercased()).json",
            isDirectory: false
        )
        let created = FileManager.default.createFile(
            atPath: fileURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        XCTAssertTrue(created, "Failed to create 0600 ActionPlan JSON file.")
        return fileURL
    }
}

private struct StagedPureIntentPlan: Encodable {
    let schemaVersion: Int
    let planID: String
    let createdAt: Date
    let expiresAt: Date
    let source: String
    let operations: [StagedPureIntentOperation]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case planID = "plan_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case source
        case operations
    }
}

private struct StagedPureIntentOperation: Encodable {
    let engine: String
    let action: String
    let target: String
    let version: String?
    let projectPath: String?

    enum CodingKeys: String, CodingKey {
        case engine
        case action
        case target
        case version
        case projectPath = "project_path"
    }
}
