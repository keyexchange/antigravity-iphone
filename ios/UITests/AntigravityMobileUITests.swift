// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import XCTest

/// Drives the real app in the iOS Simulator through a full turn against a
/// bridge that scripts/ui-test.sh starts with the bridge's test agent:
/// pair, start a session, send a message, approve the tool call, read the reply.
final class AntigravityMobileUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testPairStartSessionApproveAndReadTheReply() throws {
        // Product > Test in Xcode has no bridge to pair with, so the test is skipped
        // there. scripts/ui-test.sh fails if the test does not pass.
        guard let link = ProcessInfo.processInfo.environment["AGM_UITEST_PAIRING_LINK"], !link.isEmpty else {
            throw XCTSkip("Needs a bridge: run it with ios/scripts/ui-test.sh")
        }
        let app = XCUIApplication()
        app.launch()

        // A new Simulator asks once whether the app may send notifications.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowNotifications = springboard.alerts.buttons["Allow"].firstMatch
        if allowNotifications.waitForExistence(timeout: 10) {
            allowNotifications.tap()
        }

        // Pair with the link the bridge printed.
        let linkField = element(app, "pairing.link")
        XCTAssertTrue(linkField.waitForExistence(timeout: 20), "pairing screen")
        snapshot("1-pairing")
        linkField.tap()
        linkField.typeText(link)
        element(app, "pairing.connect").tap()

        // The session list of the paired computer.
        XCTAssertTrue(app.navigationBars["UI test"].waitForExistence(timeout: 20), "session list")
        XCTAssertTrue(app.staticTexts["No sessions yet"].waitForExistence(timeout: 10))
        snapshot("2-sessions")

        // Start a session in the bridge's workspace. Wait until the button is
        // enabled (the event stream is live and workspaces have arrived).
        let newSession = element(app, "sessions.empty.new")
        XCTAssertTrue(waitUntilEnabled(newSession, timeout: 20), "new session button enabled")
        newSession.tap()
        let start = app.buttons["Start"]
        XCTAssertTrue(start.waitForExistence(timeout: 10), "new session sheet")
        XCTAssertTrue(waitUntilEnabled(start, timeout: 10), "start button enabled")
        snapshot("3-new-session")
        start.tap()

        // Send a message.
        let composer = element(app, "composer.text")
        XCTAssertTrue(composer.waitForExistence(timeout: 20), "chat screen")
        composer.tap()
        composer.typeText("List the files here")
        app.buttons["Send"].tap()

        // The agent asks before running its tool; approve it.
        let allow = app.buttons["Allow"]
        XCTAssertTrue(allow.waitForExistence(timeout: 20), "approval card")
        XCTAssertTrue(app.staticTexts["Approval needed"].exists)
        snapshot("4-approval")
        allow.tap()

        // The agent's reply reports the answer it received.
        XCTAssertTrue(app.staticTexts["permission:allow"].waitForExistence(timeout: 20), "reply")
        XCTAssertFalse(app.buttons["Allow"].exists, "the card is gone once answered")
        snapshot("5-reply")
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func waitUntilEnabled(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == true AND isEnabled == true")
        let exp = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [exp], timeout: timeout) == .completed
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
