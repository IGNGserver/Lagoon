import XCTest

final class AccessibilityTests: XCTestCase {
    @MainActor
    func testLaunchHasAccessiblePrimaryAction() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        app.launch()
        defer { app.terminate() }
        // This test also runs when the connected journey has already saved a device.
        let primary = app.buttons.matching(NSPredicate(
            format: "identifier == %@ OR identifier == %@", "addDevice", "session.ses_fixture"
        )).firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 30))
        XCTAssertFalse(primary.label.isEmpty)
        XCTAssertTrue(primary.isEnabled)
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait])
    }
}
