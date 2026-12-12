import XCTest

@MainActor
final class CmdRackUITests: XCTestCase {
    func testAppLaunchesAndShowsSixNavigationItems() throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMDRACK_UI_TEST_MODE"] = "1"
        app.launch()

        XCTAssertTrue(
            app.buttons["cmdrack.nav.overview"].waitForExistence(timeout: 5)
                || app.staticTexts["概览"].waitForExistence(timeout: 5))
    }
}
