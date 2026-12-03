import XCTest

final class ErrandUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// Full human-path acceptance test against a live T3 Code server in a scratch project.
    /// Provide `ERRAND_TEST_PAIR_URL` and `ERRAND_TEST_PROJECT_ID` via `TEST_RUNNER_*` env vars.
    ///
    /// Also validates vertical ScrollView scrolling with 12 rows (review point #3) and cold-start
    /// persistence after force-quit and relaunch.
    @MainActor
    func testFullPullToAgentAndScrollAcceptance() throws {
        let env = ProcessInfo.processInfo.environment
        let pairURL = env["ERRAND_TEST_PAIR_URL"] ?? env["TEST_RUNNER_ERRAND_TEST_PAIR_URL"]
        let projectId = env["ERRAND_TEST_PROJECT_ID"] ?? env["TEST_RUNNER_ERRAND_TEST_PROJECT_ID"]

        let app = XCUIApplication()
        app.launchArguments = ["-uitest-reset", "-uitest-runtime-mode", "full-access"]
        if let projectId {
            app.launchArguments += ["-uitest-project-id", projectId]
        }
        app.launch()

        // 1. Pair via Settings UI if live test server env is provided
        if let pairURL {
            let settingsBtn = app.buttons["settings-button"]
            XCTAssertTrue(settingsBtn.waitForExistence(timeout: 5))
            settingsBtn.tap()

            let pairField = app.textFields["settings-pair-url-field"]
            XCTAssertTrue(pairField.waitForExistence(timeout: 5))
            pairField.tap()
            pairField.typeText(pairURL)

            let pairSubmit = app.buttons["settings-pair-submit-button"]
            XCTAssertTrue(pairSubmit.waitForExistence(timeout: 3))
            pairSubmit.tap()

            // Wait for Connected badge in Settings
            let connectedLabel = app.staticTexts["Connected"]
            XCTAssertTrue(connectedLabel.waitForExistence(timeout: 12), "Failed to connect to T3 server via pairing link")

            app.navigationBars["Settings"].buttons["Done"].tap()
        }

        // 2. Add 12 invented todos (first two drive real agents; 10 more verify scrollability)
        let todos = [
            "Check dinner options in dinner-options.txt",
            "Ask me whether to book indoor or patio seating",
            "Cancel the gym trial",
            "Return the running shoes",
            "Renew passport",
            "Call the dentist",
            "Book annual car service",
            "Compare home internet plans",
            "Order coffee beans",
            "Schedule boiler inspection",
            "Pick up dry cleaning",
            "Buy birthday card for Dana",
        ]

        let titleField = app.textFields["new-todo-title-field"]
        let addBtn = app.buttons["add-todo-button"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))

        for title in todos {
            titleField.tap()
            titleField.typeText(title)
            addBtn.tap()
        }

        let badge = app.staticTexts["unfinished-count-badge"]
        XCTAssertEqual(badge.label, "12")

        // 3. Scrollability check: vertical drags with 12 rows must scroll cleanly and NEVER open Agent pull surface
        let scrollView = app.scrollViews["todo-scroll-view"]
        XCTAssertTrue(scrollView.exists)

        let lastRowText = app.staticTexts["Buy birthday card for Dana"]
        scrollView.swipeUp()
        XCTAssertTrue(lastRowText.waitForExistence(timeout: 3), "ScrollView failed to scroll to bottom row")
        // Verify no pull surface accidentally got stuck open
        XCTAssertFalse(app.staticTexts["Agent"].exists, "Vertical scroll must not trigger Agent pull surface")

        scrollView.swipeDown()
        let row1Text = app.staticTexts["Check dinner options in dinner-options.txt"]
        XCTAssertTrue(row1Text.waitForExistence(timeout: 3), "ScrollView failed to scroll back to top row")

        // If no live server is configured, stop after local + scrollability verification
        guard pairURL != nil else { return }

        // 4. Pull right on Row 1 -> Working -> Done, counter decrements 12 -> 11
        pullRightToAgent(element: row1Text)

        let count11 = NSPredicate(format: "label == '11'")
        expectation(for: count11, evaluatedWith: badge)
        waitForExpectations(timeout: 60)

        // 5. Pull right on Row 2 -> Working -> Needs you (counter stays 11)
        let row2Text = app.staticTexts["Ask me whether to book indoor or patio seating"]
        pullRightToAgent(element: row2Text)

        let needsYouPredicate = NSPredicate(format: "label CONTAINS[c] 'Needs you'")
        let needsYouText = app.staticTexts.containing(needsYouPredicate).firstMatch
        XCTAssertTrue(needsYouText.waitForExistence(timeout: 60), "Row 2 did not transition to Needs you")
        XCTAssertEqual(badge.label, "11")

        // 6. Tap Row 2 -> verify agent message -> reply -> transitions to Done (11 -> 10)
        row2Text.tap()
        let replyField = app.textFields["detail-reply-field"]
        let replyInput = replyField.waitForExistence(timeout: 5) ? replyField : app.textViews["detail-reply-field"]
        XCTAssertTrue(replyInput.waitForExistence(timeout: 5))
        replyInput.tap()
        replyInput.typeText("Patio seating, please mark this done now.")
        app.buttons["detail-reply-send-button"].tap()

        // Close detail sheet and watch row complete
        app.buttons["Done"].firstMatch.tap()

        let count10 = NSPredicate(format: "label == '10'")
        expectation(for: count10, evaluatedWith: badge)
        waitForExpectations(timeout: 60)

        // 7. Force-quit and relaunch: verify cold-start persistence from T3 server
        app.terminate()
        let relaunched = XCUIApplication()
        relaunched.launchArguments = []
        relaunched.launch()

        let relaunchedBadge = relaunched.staticTexts["unfinished-count-badge"]
        XCTAssertTrue(relaunchedBadge.waitForExistence(timeout: 10))
        XCTAssertEqual(relaunchedBadge.label, "10")
    }

    /// Clean demo sequence for simulator video capture (only runs when ERRAND_DEMO_PAIR_URL is set).
    @MainActor
    func testDemoRecordingFlow() throws {
        let env = ProcessInfo.processInfo.environment
        guard let pairURL = env["ERRAND_DEMO_PAIR_URL"] ?? env["TEST_RUNNER_ERRAND_DEMO_PAIR_URL"],
              let projectId = env["ERRAND_TEST_PROJECT_ID"] ?? env["TEST_RUNNER_ERRAND_TEST_PROJECT_ID"] else {
            return
        }

        let app = XCUIApplication()
        app.launchArguments = [
            "-uitest-reset",
            "-uitest-seed-demo",
            "-uitest-pair-url", pairURL,
            "-uitest-project-id", projectId,
            "-uitest-runtime-mode", "full-access",
        ]
        app.launch()

        // Wait until connected pill turns into project menu
        XCTAssertTrue(app.buttons["project-picker-menu"].waitForExistence(timeout: 15))
        Thread.sleep(forTimeInterval: 1.0)

        let row1 = app.staticTexts["Book dinner for Dana's birthday"]
        let row2 = app.staticTexts["Cancel the gym trial"]
        let row4 = app.staticTexts["Renew passport"]
        let badge = app.staticTexts["unfinished-count-badge"]

        // Pull row 1 -> working -> done
        pullRightToAgent(element: row1, duration: 0.08, velocity: XCUIGestureVelocity(260), holdAfterDrag: 0.12)
        Thread.sleep(forTimeInterval: 1.5)

        // Pull row 2 -> working -> done
        pullRightToAgent(element: row2, duration: 0.08, velocity: XCUIGestureVelocity(260), holdAfterDrag: 0.12)
        Thread.sleep(forTimeInterval: 1.5)

        // Pull row 4 -> working -> needs you
        pullRightToAgent(element: row4, duration: 0.08, velocity: XCUIGestureVelocity(260), holdAfterDrag: 0.12)

        // Wait for both completions (badge drops 5 -> 3) and Needs you to appear
        let needsYou = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'Needs you'")).firstMatch
        XCTAssertTrue(needsYou.waitForExistence(timeout: 75), "Row 4 did not transition to Needs you")
        let count3 = NSPredicate(format: "label == '3'")
        expectation(for: count3, evaluatedWith: badge)
        waitForExpectations(timeout: 75)
        Thread.sleep(forTimeInterval: 2.5)
    }

    @MainActor
    private func pullRightToAgent(
        element: XCUIElement,
        duration: TimeInterval = 0.05,
        velocity: XCUIGestureVelocity = .default,
        holdAfterDrag: TimeInterval = 0
    ) {
        // Drag by a fixed point offset (> 88pt arm threshold) so short todo titles always arm reliably
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 165, dy: 0))
        start.press(forDuration: duration, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: holdAfterDrag)
    }
}
