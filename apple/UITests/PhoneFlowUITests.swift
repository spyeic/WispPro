import XCTest

/// Drives the iPhone app against a running Mac service (fake mode). Not part of the default
/// unit-test run: use the `WispE2E` scheme and pass the service through the environment:
///   TEST_RUNNER_WISP_ADDRESS=http://127.0.0.1:8799 TEST_RUNNER_WISP_KEY=<key>
///   TEST_RUNNER_WISP_SHOTS=/absolute/folder/for/screenshots   (optional)
/// The three photos last added to the simulator's library are selected in New Question's inline
/// picker by the `-WispComposeLibrary` debug hook, in a chosen order (the system photo picker runs
/// out of process and cannot be driven here); everything after that is driven through the UI:
/// Send (which closes the sheet at once; photos are prepared in the conversation), status, answer,
/// follow-up.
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

    private func badge(_ app: XCUIApplication, prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
    }

    /// Tasks the Mac created since `since`, read straight from its feed.
    private func macTasks(createdSince since: Date) throws -> [[String: Any]] {
        var req = URLRequest(url: URL(string: env["WISP_ADDRESS"]! + "/v1/feed?since=0&limit=50")!)
        req.setValue("Bearer \(env["WISP_KEY"]!)", forHTTPHeaderField: "Authorization")
        let done = expectation(description: "feed")
        var tasks: [[String: Any]]?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                tasks = obj["tasks"] as? [[String: Any]]
            }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 15)
        let all = try XCTUnwrap(tasks, "could not read the Mac's feed")
        let cutoff = since.addingTimeInterval(-1) // created_at has whole seconds
        return all.filter { t in
            guard let s = t["created_at"] as? String, let d = ISO8601DateFormatter().date(from: s) else { return false }
            return d >= cutoff
        }
    }

    /// Share of dark pixels and of strongly coloured pixels in an image (a thumbnail of a page).
    static func ink(_ image: UIImage) -> (dark: Double, colour: Double) {
        // At full resolution: downscaled, the thin text of a thumbnail washes out to background.
        guard let cg = image.cgImage else { return (0, 0) }
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return (0, 0) }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var dark = 0, colour = 0, counted = 0
        for y in 0..<h {
            for x in 0..<w {
                // Skip the number badge in the top-left corner (the same on every thumbnail).
                if x < w / 2 && y < h / 2 { continue }
                let i = (y * w + x) * 4
                let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
                counted += 1
                if (r + g + b) / 3 < 200 { dark += 1 }
                if max(r, g, b) - min(r, g, b) > 60 { colour += 1 }
            }
        }
        return (Double(dark) / Double(counted), Double(colour) / Double(counted))
    }

    /// Answers the system permission alerts (notifications, photo library) if they appear.
    private func answerSystemAlerts() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for label in ["Allow Full Access", "Allow"] {
            let b = springboard.buttons[label]
            if b.waitForExistence(timeout: 2) { b.tap() }
        }
    }

    func testA_SubmitThreePhotosInChosenOrderThenFollowUp() throws {
        // Oldest first: 1 = stem, 2 = chart, 3 = options. Selected as options, stem, chart; the
        // picker's order is the upload order.
        let started = Date()
        // -WispPrepareDelay (Debug only) holds preparation for a few seconds so the
        // "Preparing…" state after Send can be seen and checked.
        let app = launch(["-WispComposeLibrary", "3,1,2", "-WispPrepareDelay", "4"], reset: true)
        let send = app.buttons["send"]
        var ready = false
        for _ in 0..<6 where !ready {
            answerSystemAlerts()
            ready = send.waitForExistence(timeout: 4) && send.isEnabled
        }
        XCTAssertTrue(ready, "library photos were not preselected")
        sleep(2) // let the picker draw its order badges
        shot("ios-01-picker-preselected")

        // Double tap Send: must still create one task.
        send.tap()
        if send.exists && send.isHittable { send.tap() }

        // Send closes the sheet at once and the conversation shows the submission while its
        // photos are still being prepared, before anything was uploaded.
        let sheetGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: send)
        wait(for: [sheetGone], timeout: 3)
        XCTAssertFalse(app.navigationBars["New Question"].exists, "the New Question sheet is still open")
        XCTAssertTrue(app.navigationBars["Conversation"].waitForExistence(timeout: 2), "conversation not shown after Send")
        let preparing = badge(app, prefix: "state-Preparing 3 photos")
        XCTAssertTrue(preparing.waitForExistence(timeout: 2), "no preparing state right after Send")
        shot("ios-02-thread-preparing")

        // Preparation finished: the upload goes out directly, so the Mac has the task within
        // seconds, not whenever the system gets round to a background transfer.
        let preparingGone = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: preparing)
        wait(for: [preparingGone], timeout: 30)
        let prepared = Date()
        var reachedAfter: TimeInterval?
        while reachedAfter == nil && Date().timeIntervalSince(prepared) < 20 {
            if try !macTasks(createdSince: started).isEmpty {
                reachedAfter = Date().timeIntervalSince(prepared)
            } else {
                usleep(250_000)
            }
        }
        let reached = try XCTUnwrap(reachedAfter, "the task did not reach the Mac within 20 s of preparation finishing")
        XCTAssertLessThan(reached, 5, "the task reached the Mac \(reached) s after preparation finished")

        // Status progression: preparing → uploading / waiting / solving → "Done on Mac" (or "On
        // watch" when a watch already acked).
        let progress = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["state-Uploading", "state-Waiting", "state-Solving"])).firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 30), "preparation did not continue into the upload")
        shot("ios-03-thread-progress")
        let done = app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@", ["state-Done on Mac", "state-On watch"])).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 120), "task did not complete")
        shot("ios-04-thread-completed")

        // Exactly one task reached the Mac, with all three photos.
        let created = try macTasks(createdSince: started)
        XCTAssertEqual(created.count, 1, "the double tap created \(created.count) tasks")
        XCTAssertEqual((created.first?["request"] as? [String: Any])?["image_count"] as? Int, 3)

        // Selection order is upload order: options (4 short lines), stem (6 lines), chart (the
        // only page in colour). The local copies are the uploaded JPEGs, shown in upload order.
        let thumbs = (1...3).map { app.descendants(matching: .any)["localPhoto-\($0)"] }
        XCTAssertTrue(thumbs.allSatisfy { $0.waitForExistence(timeout: 5) }, "local photos missing")
        XCTAssertFalse(app.descendants(matching: .any)["localPhoto-4"].exists)
        let looks = thumbs.map { Self.ink($0.screenshot().image) }
        XCTAssertGreaterThan(looks[2].colour, 2 * max(looks[0].colour, looks[1].colour), "photo 3 should be the chart: \(looks)")
        XCTAssertGreaterThan(looks[1].dark, looks[0].dark, "photo 2 should be the stem, photo 1 the options: \(looks)")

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
        // A new question has no text field, so the text goes in as a follow-up in the newest
        // conversation (from test A).
        let app = launch(["-WispOpen", "newest"], reset: false)
        answerSystemAlerts()
        let field = app.textFields["followUpField"].exists ? app.textFields["followUpField"] : app.textViews["followUpField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("[fake:delay=15] Background delivery check")
        app.buttons["sendFollowUp"].tap()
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
