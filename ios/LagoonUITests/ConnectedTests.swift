import XCTest

final class ConnectedTests: XCTestCase {
    private struct Fixture: Decodable {
        let host: String
        let port: Int
        let username: String
        let password: String
        let fingerprint: String
    }

    @MainActor
    func testConnectedJourney() throws {
        continueAfterFailure = false
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Loopback", withExtension: "json"))
        let values = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: fixture))
        guard values.host == "127.0.0.1", values.username == "lagoon", (1...65535).contains(values.port) else {
            return XCTFail("Expected a disposable loopback SSH endpoint")
        }
        let timeout: TimeInterval = 60
        let app = XCUIApplication()
        app.launch()
        defer { app.terminate() }

        func tap(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
            print("Lagoon check · \(identifier)")
            let button = app.buttons[identifier]
            XCTAssertTrue(button.waitForExistence(timeout: timeout), identifier, file: file, line: line)
            XCTAssertTrue(button.wait(for: \.isEnabled, toEqual: true, timeout: timeout), identifier, file: file, line: line)
            button.tap()
        }

        func expect(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
            let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
            let item = app.descendants(matching: .any).matching(predicate).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: timeout), text, file: file, line: line)
        }

        tap("addDevice")
        let host = app.textFields["host"]
        XCTAssertTrue(host.waitForExistence(timeout: timeout))
        host.tap()
        host.typeText(values.username + "@" + values.host + ":" + String(values.port))
        let password = app.secureTextFields["password"]
        XCTAssertTrue(password.waitForExistence(timeout: timeout))
        if !password.isHittable { app.swipeUp() }
        password.tap()
        password.typeText(values.password)
        tap("saveDevice")
        tap("connectHarness")

        let fingerprint = app.descendants(matching: .any).matching(identifier: "trustFingerprint").firstMatch
        guard fingerprint.waitForExistence(timeout: timeout),
              fingerprint.label == values.fingerprint || fingerprint.value as? String == values.fingerprint else {
            return XCTFail("Refusing an unexpected SSH fingerprint")
        }
        tap("confirmTrust")
        tap("session.ses_fixture")
        let prompt = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: timeout))
        prompt.tap()
        prompt.typeText("Review fixture")
        tap("send")
        expect("Preview ready")
        tap("changes")
        XCTAssertTrue(app.buttons["closeChanges"].waitForExistence(timeout: timeout), "Inspector presentation")
        let patch = app.descendants(matching: .any).matching(identifier: "plan.swift").firstMatch
        XCTAssertTrue(patch.waitForExistence(timeout: timeout), "Expected the fixture patch in Changes")
        tap("closeChanges")
        tap("review.per_fixture")
        tap("decision.once")
        expect("Fixture complete")

        // Reopen without a launch override and wait for the authenticated composer.
        app.terminate()
        app.launch()
        tap("session.ses_fixture")
        let reopened = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(reopened.waitForExistence(timeout: timeout), "Composer in the new process")
        expect("Fixture complete")
        XCTAssertFalse(app.buttons["review.per_fixture"].exists)
    }
}
