import XCTest

final class TaskStateTests: XCTestCase {
    private func task(_ id: String = "t1", seq: Int, status: String = "completed", created: String = "2026-11-19T12:00:00Z",
                      watch: String? = nil) throws -> WispTask {
        try ContractSample.decodeTask(ContractSample.task(id: id, seq: seq, status: status, created: created, watchReceived: watch))
    }

    func testUpsertDedupesByTaskId() throws {
        var c = TaskCollection()
        XCTAssertEqual(c.upsert(try task(seq: 1, status: "queued")), .inserted)
        XCTAssertEqual(c.upsert(try task(seq: 1, status: "queued")), .unchanged)
        XCTAssertEqual(c.upsert(try task(seq: 3, status: "completed")), .updated)
        XCTAssertEqual(c.count, 1)
        XCTAssertEqual(c["t1"]?.status, .completed)
    }

    func testOlderCopyNeverOverwritesNewer() throws {
        var c = TaskCollection()
        c.upsert(try task(seq: 5, status: "completed"))
        // A late WatchConnectivity push or a slow wait reply with an older state.
        XCTAssertEqual(c.upsert(try task(seq: 2, status: "running")), .stale)
        XCTAssertEqual(c["t1"]?.status, .completed)
    }

    func testFeedCursorAdvancesAndPersists() throws {
        var c = TaskCollection()
        let page1 = FeedResponse(tasks: [try task("a", seq: 3), try task("b", seq: 4)], cursor: 4, hasMore: true)
        c.apply(feed: page1, requestedSince: 0)
        XCTAssertEqual(c.cursor, 4, "a device without a cursor starts from the newest page")
        let page2 = FeedResponse(tasks: [try task("c", seq: 7)], cursor: 7, hasMore: false)
        c.apply(feed: page2, requestedSince: 4)
        XCTAssertEqual(c.cursor, 7)
        // Empty page: cursor == since; never moves backwards on since=N.
        c.apply(feed: FeedResponse(tasks: [], cursor: 7, hasMore: false), requestedSince: 7)
        XCTAssertEqual(c.cursor, 7)
        c.apply(feed: FeedResponse(tasks: [], cursor: 5, hasMore: false), requestedSince: 7)
        XCTAssertEqual(c.cursor, 7)
        // Persisted with the collection.
        let back = try WispJSON.decoder.decode(TaskCollection.self, from: WispJSON.encoder.encode(c))
        XCTAssertEqual(back.cursor, 7)
        XCTAssertEqual(back.count, 3)
    }

    func testSinceZeroNeverSkipsUnseenTasksButDetectsServerReset() throws {
        var c = TaskCollection(tasks: [], cursor: 10)
        // since=0 shows the newest tasks; the server is at seq 40 and we have only seen up to 10.
        c.apply(feed: FeedResponse(tasks: [try task("x", seq: 40)], cursor: 40, hasMore: false), requestedSince: 0)
        XCTAssertEqual(c.cursor, 10, "must keep paging from 10, not jump to 40")
        // Server data was reset: its newest seq is below our cursor.
        c.apply(feed: FeedResponse(tasks: [try task("y", seq: 2)], cursor: 2, hasMore: false), requestedSince: 0)
        XCTAssertEqual(c.cursor, 2)
    }

    func testSameFeedTwiceChangesNothing() throws {
        var c = TaskCollection()
        let page = FeedResponse(tasks: [try task("a", seq: 3), try task("b", seq: 4)], cursor: 4, hasMore: false)
        XCTAssertEqual(c.apply(feed: page, requestedSince: 0), [.inserted, .inserted])
        let snapshot = c
        XCTAssertEqual(c.apply(feed: page, requestedSince: 4), [.unchanged, .unchanged])
        XCTAssertEqual(c, snapshot)
    }

    func testNewestFirstOrdering() throws {
        var c = TaskCollection()
        c.upsert(try task("old", seq: 9, created: "2026-11-18T12:00:00Z"))
        c.upsert(try task("new", seq: 2, created: "2026-11-19T12:00:00Z"))
        XCTAssertEqual(c.newestFirst.map(\.taskId), ["new", "old"])
    }

    func testDisplayStateMapping() throws {
        XCTAssertEqual(DisplayState.of(try task(seq: 1, status: "queued")), .queued)
        XCTAssertEqual(DisplayState.of(try task(seq: 1, status: "running")), .running)
        XCTAssertEqual(DisplayState.of(try task(seq: 1, status: "completed")), .completedOnMac)
        XCTAssertEqual(DisplayState.of(try task(seq: 1, status: "completed", watch: "2026-11-19T12:03:00Z")), .receivedByWatch)
        XCTAssertEqual(DisplayState.of(try task(seq: 1, status: "failed")),
                       .failed(code: "cli_timeout", message: "The solver did not finish within 300 s."))
        XCTAssertNotEqual(DisplayState.completedOnMac.label, DisplayState.receivedByWatch.label)
        XCTAssertTrue(DisplayState.failed(code: "attachments_expired", message: "").isAttachmentsExpired)
        let pending = SubmissionRecord(clientTaskId: "c", conversationId: "v", text: nil, imageCount: 1, createdAt: Date(),
                                       phase: .uploading, contentType: "x")
        XCTAssertEqual(pending.displayState, .uploading)
    }

    func testPreparingDisplayState() {
        var r = SubmissionRecord(clientTaskId: "c", conversationId: "v", text: nil, imageCount: 3, createdAt: Date(),
                                 phase: .preparing, contentType: "")
        XCTAssertEqual(r.displayState, .preparing(imageCount: 3))
        XCTAssertEqual(DisplayState.preparing(imageCount: 3).label, "Preparing 3 photos…")
        XCTAssertEqual(DisplayState.preparing(imageCount: 1).label, "Preparing 1 photo…")
        XCTAssertTrue(DisplayState.preparing(imageCount: 3).isInProgress)
        XCTAssertNotEqual(DisplayState.preparing(imageCount: 3).label, DisplayState.uploading.label)
        XCTAssertNil(r.taskId)
        r.phase = .notSent(message: "Photo 2 could not be loaded.", retryable: false)
        XCTAssertEqual(r.displayState, .uploadFailed(message: "Photo 2 could not be loaded."))
        XCTAssertFalse(r.displayState!.isInProgress)
    }

    func testPairingAddressNormalization() {
        XCTAssertEqual(PairingConfig.normalize("192.168.1.20")?.absoluteString, "http://192.168.1.20:8787")
        XCTAssertEqual(PairingConfig.normalize(" 192.168.1.20:9000 ")?.absoluteString, "http://192.168.1.20:9000")
        XCTAssertEqual(PairingConfig.normalize("http://mac.local:8787/")?.absoluteString, "http://mac.local:8787")
        XCTAssertEqual(PairingConfig.normalize("HTTP://Mac.local")?.absoluteString, "http://Mac.local:8787")
        XCTAssertNil(PairingConfig.normalize(""))
        XCTAssertNil(PairingConfig.normalize("ftp://mac"))
    }
}
