import XCTest

/// Drives the iPhone app against a running Mac service (fake mode). Not part of the default
/// unit-test run: use the `WispE2E` scheme and pass the service through the environment:
///   TEST_RUNNER_WISP_ADDRESS=http://127.0.0.1:8799 TEST_RUNNER_WISP_KEY=<key>
///   TEST_RUNNER_WISP_SHOTS=/absolute/folder/for/screenshots   (optional)
/// The newest three photos of the simulator's library are loaded into New Question by the
/// `-WispComposeLibrary` debug hook (the system photo picker runs out of process); everything
/// after that is driven through the UI: reorder by drag, Send, status, answer, follow-up.
final class PhoneFlowUITests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard env["WISP_ADDRESS"] != nil, env["WISP_KEY"] != nil else {
            throw XCTSkip("WISP_ADDRESS / WISP_KEY not set; start the Mac service in fake mode first")
        }
    }

    private func launch(_ extra: [String], reset: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-WispAddress", env["WISP_ADDRESS"]!, "-WispKey", env["WISP_KEY"]!] + extra
        if reset { app.launchArguments += ["-WispReset", "YES"] }
        app.launch()
        return app
    }

    private func shot(_ name: String) {
        let s = XCUIScreen.main.screenshot()
        let a = XCTAttachment(screenshot: s)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
        if let dir = env["WISP_SHOTS"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? s.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    /// Answers the system permission alerts (notifications, photo library) if they appear.
    private func answerSystemAlerts() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Allow Full Access", "Allow"] {
            let b = springboard.buttons[label]
            if b.waitForExistence(timeout: 2) { b.tap() }
        }
    }

    func testA_SubmitThreePhotosInChangedOrderThenFollowUp() throws {
        let app = launch(["-WispComposeLibrary", "1,2,3"], reset: true)
        // Three numbered photos, oldest first: 1 = stem, 2 = chart, 3 = options.
        var loaded = false
        for _ in 0..<6 where !loaded {
            answerSystemAlerts()
            loaded = app.buttons["Photo 3, preview"].waitForExistence(timeout: 4)
        }
        XCTAssertTrue(loaded, "library photos did not load")
        shot("ios-01-compose-initial")

        // Drag photo 3 (options) to the top: final order options, stem, chart.
        let reorder = NSPredicate(format: "label BEGINSWITH 'Reorder'")
        let handles = app.buttons.matching(reorder)
        XCTAssertEqual(handles.count, 3, "three reorder handles")
        handles.element(boundBy: 2).press(forDuration: 0.6, thenDragTo: handles.element(boundBy: 0))
        sleep(1)
        shot("ios-02-compose-reordered")

        let note = app.textViews["note"].exists ? app.textViews["note"] : app.textFields["note"]
        note.tap()
        note.typeText("Solve all.")

        // Double tap Send: must still create one task.
        let send = app.buttons["send"]
        send.tap()
        if send.exists && send.isHittable { send.tap() }

        // Status progression ends at "Done on Mac" (or "On watch" when a watch already acked).
        let done = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["state-Done on Mac", "state-On watch"])).firstMatch
        shot("ios-03-thread-progress")
        XCTAssertTrue(done.waitForExistence(timeout: 120), "task did not complete")
        shot("ios-04-thread-completed")

        // The answer view: same renderer, bigger figures, full code view.
        app.buttons["openAnswer"].firstMatch.tap()
        sleep(2)
        shot("ios-05-answer-top")
        app.swipeUp(); app.swipeUp()
        sleep(1)
        shot("ios-06-answer-scrolled")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Text-only follow-up in the same conversation.
        let field = app.textFields["followUpField"].exists ? app.textFields["followUpField"] : app.textViews["followUpField"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Explain step 2.")
        app.buttons["sendFollowUp"].tap()
        let openButtons = app.buttons.matching(identifier: "openAnswer")
        let deadline = Date().addingTimeInterval(120)
        while openButtons.count < 2 && Date() < deadline { sleep(2) }
        XCTAssertEqual(openButtons.count, 2, "follow-up answer did not arrive")
        sleep(1)
        shot("ios-07-followup-answer")
    }

    func testB_RelaunchRecoversThread() throws {
        // No reset: the conversation from test A must come back from disk + feed.
        let app = launch(["-WispOpen", "newest"], reset: false)
        let answers = app.buttons.matching(identifier: "openAnswer")
        XCTAssertTrue(answers.firstMatch.waitForExistence(timeout: 20), "relaunch lost the conversation")
        shot("ios-08-relaunch-recovered")
    }

    func testC_OfflineShowsCachedAnswers() throws {
        // Run with the Mac service stopped: cached answers still open.
        let app = launch(["-WispOpen", "newest"], reset: false)
        let answers = app.buttons.matching(identifier: "openAnswer")
        XCTAssertTrue(answers.firstMatch.waitForExistence(timeout: 20), "cached conversation missing offline")
        answers.firstMatch.tap()
        sleep(2)
        shot("ios-09-offline-answer")
    }

    func testD_SendThenLeaveAppNotifiesFromBackground() throws {
        // Send, then immediately go to the home screen (the closest the simulator gets to
        // locking). The background wait request must finish while Wisp is suspended and post
        // the single notification.
        let app = launch(["-WispCompose", "YES"], reset: false)
        answerSystemAlerts()
        let note = app.textViews["note"].exists ? app.textViews["note"] : app.textFields["note"]
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        note.tap()
        note.typeText("[fake:delay=15] Background delivery check")
        app.buttons["send"].tap()
        sleep(2)
        XCUIDevice.shared.press(.home)
        shot("ios-10-home-after-send")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let banner = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Not solved' OR label CONTAINS[c] 'WISP,' OR identifier == 'NotificationShortLookView'")).firstMatch
        let arrived = banner.waitForExistence(timeout: 90)
        shot("ios-11-notification-while-backgrounded")
        XCTAssertTrue(arrived, "no notification while Wisp was in the background")
    }
}
