import XCTest

final class NotifyAndCacheTests: XCTestCase {
    func testNotifyGuardFiresOncePerTaskAcrossInstances() {
        let suite = "wisp-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let g = NotifyGuard(defaults: d)
        XCTAssertTrue(g.claim("t1"))
        XCTAssertFalse(g.claim("t1"), "second path (feed after wait) must not notify again")
        XCTAssertTrue(g.claim("t2"))
        // Persisted: a relaunch (new instance) still remembers.
        XCTAssertFalse(NotifyGuard(defaults: d).claim("t1"))
    }

    func testNotifyGuardIsBounded() {
        let suite = "wisp-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let g = NotifyGuard(defaults: d, capacity: 3)
        for i in 0..<5 { XCTAssertTrue(g.claim("t\(i)")) }
        XCTAssertFalse(g.claim("t4"))
        XCTAssertEqual(d.stringArray(forKey: "wisp.notifiedTaskIds")?.count, 3)
    }

    func testNotificationPolicy() throws {
        let done = try ContractSample.decodeTask(ContractSample.task())
        let finished = done.finishedAt!
        XCTAssertTrue(NotificationPolicy.shouldNotify(done, isMine: true, now: finished.addingTimeInterval(60)))
        XCTAssertFalse(NotificationPolicy.shouldNotify(done, isMine: false, now: finished), "not submitted from this phone")
        XCTAssertFalse(NotificationPolicy.shouldNotify(done, isMine: true, now: finished.addingTimeInterval(24 * 3600)),
                       "old history synced on a fresh install must not notify")
        let running = try ContractSample.decodeTask(ContractSample.task(status: "running"))
        XCTAssertFalse(NotificationPolicy.shouldNotify(running, isMine: true))
        XCTAssertEqual(NotificationPolicy.content(for: done)?.title, "1: x = 5 · 2: B", "notification text is the title only")
        XCTAssertEqual(NotificationPolicy.content(for: done)?.body, "")
    }

    func testCacheEvictionByCountBytesAndPin() {
        func e(_ id: String, _ day: Int, _ assets: [String]) -> CachePolicy.Entry {
            CachePolicy.Entry(taskId: id, createdAt: Date(timeIntervalSince1970: TimeInterval(day * 86400)), assetIds: assets)
        }
        let entries = [e("t1", 1, ["a", "shared"]), e("t2", 2, ["b"]), e("t3", 3, ["c", "shared"]), e("t4", 4, [])]
        let sizes = ["a": 100, "b": 100, "c": 100, "shared": 50, "orphan": 10]

        // Count: keep the 2 newest.
        var p = CachePolicy.plan(entries: entries, assetSizes: sizes, maxTasks: 2, maxBytes: .max, pinned: [])
        XCTAssertEqual(Set(p.evictTasks), ["t1", "t2"])
        XCTAssertEqual(p.deleteAssets, ["a", "b", "orphan"], "shared asset stays because t3 keeps it")

        // Pinned (on screen) survives even when it is the oldest.
        p = CachePolicy.plan(entries: entries, assetSizes: sizes, maxTasks: 2, maxBytes: .max, pinned: ["t1"])
        XCTAssertFalse(p.evictTasks.contains("t1"))
        XCTAssertFalse(p.deleteAssets.contains("a"))

        // Bytes: t4 (0) + t3 (150) fit in 200; t2 (100) does not; t1 (100 more, shared already kept) does not.
        p = CachePolicy.plan(entries: entries, assetSizes: sizes, maxTasks: 10, maxBytes: 200, pinned: [])
        XCTAssertEqual(Set(p.evictTasks), ["t1", "t2"])

        // Nothing over budget: nothing evicted except orphans.
        p = CachePolicy.plan(entries: entries, assetSizes: sizes, maxTasks: 10, maxBytes: 10_000, pinned: [])
        XCTAssertEqual(p, CachePolicy.Plan(evictTasks: [], deleteAssets: ["orphan"]))
    }

    @MainActor
    func testStoreEnforceLimitsDeletesFilesButNeverThePinnedTask() throws {
        let dir = tempDir()
        let assets = AssetStore(directory: dir.appendingPathComponent("A"))
        let store = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"), assets: assets, maxTasks: 1, maxBytes: .max)
        let old = try ContractSample.decodeTask(ContractSample.task(id: "old", seq: 1, created: "2026-11-01T00:00:00Z"))
        let new = try ContractSample.decodeTask(ContractSample.task(id: "new", seq: 2, created: "2026-11-02T00:00:00Z")
            .replacingOccurrences(of: "9f2c01", with: "ffff01").replacingOccurrences(of: "ab12cd", with: "ffff02"))
        store.upsert(old); store.upsert(new)
        for a in old.assets + new.assets { try assets.write(a.id, data: Data([1, 2, 3])) }
        store.pinned = ["old"]
        store.enforceLimits()
        XCTAssertNotNil(store.task("old"), "on screen: kept")
        XCTAssertNil(store.task("new"))
        XCTAssertTrue(assets.has("9f2c01"))
        XCTAssertFalse(assets.has("ffff01"))
        // Reload from disk.
        let reloaded = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"), assets: assets)
        XCTAssertEqual(reloaded.newestFirst.map(\.taskId), ["old"])
    }
}

/// The watch's primary path end to end against a mocked Mac: feed paging, asset download,
/// ack only after every asset is on disk, and re-syncing changes nothing.
@MainActor
final class FeedSyncerTests: XCTestCase {
    private var store: TaskStore!
    private var syncer: FeedSyncer!

    override func setUp() async throws {
        MockURLProtocol.reset()
        let dir = tempDir()
        store = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"), assets: AssetStore(directory: dir.appendingPathComponent("A")))
        let client = APIClient(config: PairingConfig(baseURL: URL(string: "http://mac:8787")!, pairingKey: "k"),
                               session: MockURLProtocol.session())
        syncer = FeedSyncer(store: store, device: .watch) { client }
    }

    private func serve(feedPages: [Int: String], assetStatus: Int = 200) {
        MockURLProtocol.handler = { req in
            let path = req.url!.path
            if path == "/v1/feed" {
                let since = Int(URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!
                    .first { $0.name == "since" }!.value!)!
                return (200, Data((feedPages[since] ?? ContractSample.feed([], cursor: since)).utf8))
            }
            if path.hasPrefix("/v1/assets/") { return (assetStatus, assetStatus == 200 ? Data([0x89, 0x50]) : Data()) }
            if path.hasSuffix("/ack") {
                let id = path.split(separator: "/")[2]
                return (200, Data(#"{"task": \#(ContractSample.task(id: String(id), seq: 99, watchReceived: "2026-11-19T12:05:00Z"))}"#.utf8))
            }
            return (404, Data())
        }
    }

    func testPagesFeedDownloadsAssetsThenAcks() async throws {
        serve(feedPages: [
            0: ContractSample.feed([ContractSample.task(id: "a", seq: 5, status: "running")], cursor: 5, hasMore: true),
            5: ContractSample.feed([ContractSample.task(id: "a", seq: 8)], cursor: 8, hasMore: true),
            8: ContractSample.feed([ContractSample.task(id: "b", seq: 9, status: "queued")], cursor: 9),
        ])
        let report = try await syncer.sync()
        XCTAssertEqual(store.collection.cursor, 9)
        XCTAssertEqual(store.newestFirst.count, 2)
        XCTAssertEqual(report.newlyComplete, ["a"])
        let paths = MockURLProtocol.paths
        let ackIndex = try XCTUnwrap(paths.firstIndex(of: "POST /v1/tasks/a/ack"))
        let lastAsset = try XCTUnwrap(paths.lastIndex { $0.hasPrefix("GET /v1/assets/") })
        XCTAssertLessThan(lastAsset, ackIndex, "ack only after every asset is stored")
        XCTAssertEqual(paths.filter { $0.hasPrefix("GET /v1/assets/") }.count, 2)
        XCTAssertFalse(paths.contains("POST /v1/tasks/b/ack"), "unfinished tasks are not acked")
        let body = try XCTUnwrap(MockURLProtocol.requests.first { $0.url!.path.hasSuffix("/ack") })
        XCTAssertEqual(String(decoding: body.httpBody ?? SubmissionTests.readStream(body.httpBodyStream), as: UTF8.self),
                       #"{"device":"watch"}"#)
        XCTAssertEqual(DisplayState.of(store.task("a")!), .receivedByWatch)
        XCTAssertTrue(store.assets.has("9f2c01") && store.assets.has("ab12cd"))
    }

    func testNoAckWhileAnAssetIsMissing() async throws {
        serve(feedPages: [0: ContractSample.feed([ContractSample.task(id: "a", seq: 5)], cursor: 5)], assetStatus: 404)
        let report = try await syncer.sync()
        XCTAssertEqual(report.assetFailures, 1)
        XCTAssertFalse(MockURLProtocol.paths.contains { $0.hasSuffix("/ack") })
        XCTAssertEqual(DisplayState.of(store.task("a")!), .completedOnMac)
    }

    func testResyncOfSameResultChangesNothing() async throws {
        serve(feedPages: [0: ContractSample.feed([ContractSample.task(id: "a", seq: 5)], cursor: 5)])
        try await syncer.sync()
        let snapshot = store.collection
        MockURLProtocol.reset()
        // The Mac sends the same (already acked) task again, e.g. a full refresh.
        serve(feedPages: [0: ContractSample.feed([ContractSample.task(id: "a", seq: 99, watchReceived: "2026-11-19T12:05:00Z")], cursor: 99),
                          99: ContractSample.feed([], cursor: 99)])
        let report = try await syncer.sync(full: true)
        XCTAssertEqual(report.changed, [])
        XCTAssertEqual(store.collection, snapshot)
        XCTAssertFalse(MockURLProtocol.paths.contains { $0.contains("/assets/") || $0.hasSuffix("/ack") }, "nothing downloaded or acked twice")
    }

    func testUnreachableMacIsReportedAndKeepsData() async throws {
        serve(feedPages: [0: ContractSample.feed([ContractSample.task(id: "a", seq: 5)], cursor: 5)])
        try await syncer.sync()
        MockURLProtocol.handler = { _ in (503, Data()) }
        do { try await syncer.sync(); XCTFail("should throw") } catch {}
        XCTAssertNotNil(store.flags.lastSyncError)
        XCTAssertNotNil(store.task("a"), "offline: cached answers stay readable")
    }

    func testPushedTaskAndFeedCopyDedupe() async throws {
        // The phone's WatchConnectivity push arrives first, then the feed delivers the same task.
        let pushed = try ContractSample.decodeTask(ContractSample.task(id: "a", seq: 6))
        store.upsert(pushed)
        serve(feedPages: [0: ContractSample.feed([ContractSample.task(id: "a", seq: 6)], cursor: 6)])
        try await syncer.sync()
        XCTAssertEqual(store.newestFirst.count, 1)
    }
}

/// Clear History: the history mark from the Mac purges local tasks on every device, and the
/// phone's own wipe after the Mac confirmed the clear.
@MainActor
final class HistoryMarkTests: XCTestCase {
    private var dir: URL!
    private var assets: AssetStore!
    private var store: TaskStore!

    override func setUp() async throws {
        MockURLProtocol.reset()
        dir = tempDir()
        assets = AssetStore(directory: dir.appendingPathComponent("A"))
        store = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"), assets: assets)
    }

    private func task(_ id: String, seq: Int, assetPrefix: String? = nil) throws -> WispTask {
        var json = ContractSample.task(id: id, seq: seq)
        if let p = assetPrefix {
            json = json.replacingOccurrences(of: "9f2c01", with: p + "01").replacingOccurrences(of: "ab12cd", with: p + "02")
        }
        return try ContractSample.decodeTask(json)
    }

    private func feed(_ tasks: [String], cursor: Int, mark: Int?) -> FeedResponse {
        var json = ContractSample.feed(tasks, cursor: cursor)
        if let mark { json = String(json.dropLast()) + #", "history_mark": \#(mark)}"# }
        return try! WispJSON.decoder.decode(FeedResponse.self, from: Data(json.utf8))
    }

    /// "old" (seq 3) is covered by a clear at mark 5; "new" (seq 9) was created after it.
    private func seedTwoTasks() throws -> (old: WispTask, new: WispTask) {
        let old = try task("old", seq: 3), new = try task("new", seq: 9, assetPrefix: "ffff")
        store.upsert(old); store.upsert(new)
        for a in old.assets + new.assets { try assets.write(a.id, data: Data([1, 2, 3])) }
        try assets.write("orphan", data: Data([4]))
        store.markComplete("old"); store.markOpened("old"); store.markAcked("old")
        return (old, new)
    }

    func testNewerMarkPurgesCoveredTasksAndOnlyTheirAssets() throws {
        let (old, new) = try seedTwoTasks()
        store.pinned = ["old"] // on screen: a purge removes it anyway
        var purged: [([String], Int)] = []
        store.onPurge = { purged.append(($0, $1)) }

        XCTAssertEqual(store.applyHistoryMark(5), ["old"])
        XCTAssertNil(store.task("old"))
        XCTAssertNotNil(store.task("new"), "created after the clear: kept")
        XCTAssertTrue(old.assets.allSatisfy { !assets.has($0.id) }, "the cleared answer's PNGs are deleted")
        XCTAssertTrue(new.assets.allSatisfy { assets.has($0.id) })
        XCTAssertFalse(assets.has("orphan"))
        XCTAssertFalse(store.isComplete("old") || store.isOpened("old") || store.flags.acked.contains("old"))
        XCTAssertFalse(store.pinned.contains("old"))
        XCTAssertEqual(store.purges, 1)
        XCTAssertEqual(purged.map(\.0), [["old"]])
        XCTAssertEqual(purged.map(\.1), [5])

        // A late copy of a cleared task (old feed page, wait reply, watch push) stays gone.
        XCTAssertEqual(store.upsert(try task("old", seq: 4)), .stale)
        XCTAssertNil(store.task("old"))

        // Persisted: a relaunch keeps the mark and does not purge again.
        let reloaded = TaskStore(fileURL: dir.appendingPathComponent("tasks.json"), assets: assets)
        XCTAssertEqual(reloaded.collection.historyMark, 5)
        XCTAssertEqual(reloaded.newestFirst.map(\.taskId), ["new"])
        XCTAssertNil(reloaded.applyHistoryMark(5))
    }

    func testEqualOrOlderMarkDoesNotPurge() throws {
        _ = try seedTwoTasks()
        store.applyHistoryMark(2) // covers nothing
        var calls = 0
        store.onPurge = { _, _ in calls += 1 }
        let before = store.collection
        XCTAssertNil(store.applyHistoryMark(2), "equal")
        XCTAssertNil(store.applyHistoryMark(1), "older")
        XCTAssertNil(store.applyHistoryMark(nil), "an older Mac without the field")
        XCTAssertEqual(store.collection, before)
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(store.newestFirst.count, 2)
        // The same through the feed.
        store.apply(feed: feed([], cursor: 9, mark: 2), since: 9)
        XCTAssertEqual(store.newestFirst.count, 2)
        XCTAssertEqual(calls, 0)
    }

    func testFeedWithNewerMarkPurgesThenAppliesNewTasksAndKeepsCursor() async throws {
        let client = APIClient(config: PairingConfig(baseURL: URL(string: "http://mac:8787")!, pairingKey: "k"),
                               session: MockURLProtocol.session())
        let syncer = FeedSyncer(store: store, device: .watch) { client }
        var mark: Int? = nil
        var pages: [Int: String] = [0: ContractSample.feed([ContractSample.task(id: "old", seq: 5, status: "failed")], cursor: 5)]
        MockURLProtocol.handler = { req in
            let since = Int(URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!
                .first { $0.name == "since" }!.value!)!
            var body = pages[since] ?? ContractSample.feed([], cursor: since)
            if let mark { body = String(body.dropLast()) + #", "history_mark": \#(mark)}"# }
            return (200, Data(body.utf8))
        }
        try await syncer.sync()
        XCTAssertEqual(store.collection.cursor, 5)
        XCTAssertNotNil(store.task("old"))

        // Another phone cleared at seq 6, then asked a new question (seq 8).
        mark = 6
        pages[5] = ContractSample.feed([ContractSample.task(id: "new", seq: 8, status: "failed")], cursor: 8)
        let report = try await syncer.sync()
        XCTAssertNil(store.task("old"))
        XCTAssertEqual(store.newestFirst.map(\.taskId), ["new"])
        XCTAssertEqual(report.changed, ["new"])
        XCTAssertEqual(store.collection.cursor, 8, "the cursor stays valid and moves on as usual")
        XCTAssertEqual(store.collection.historyMark, 6)

        // A full sync after the clear (since=0 returns only the new task) keeps it.
        try await syncer.sync(full: true)
        XCTAssertEqual(store.newestFirst.map(\.taskId), ["new"])
    }

    func testStatusMarkPurges() throws {
        _ = try seedTwoTasks()
        let json = #"{"service": "wisp", "data_leaves_lan": false, "history_mark": 5}"#
        let s = try WispJSON.decoder.decode(ServerStatus.self, from: Data(json.utf8))
        XCTAssertEqual(store.applyHistoryMark(s.historyMark), ["old"])
    }

    func testDecodingWithoutTheField() throws {
        // A Mac from before Clear History.
        let f = try WispJSON.decoder.decode(FeedResponse.self, from: Data(ContractSample.feed([ContractSample.task(seq: 3)], cursor: 3).utf8))
        XCTAssertNil(f.historyMark)
        store.apply(feed: f, since: 0)
        XCTAssertEqual(store.newestFirst.count, 1)
        XCTAssertEqual(store.collection.historyMark, 0)
        let s = try WispJSON.decoder.decode(ServerStatus.self, from: Data(#"{"data_leaves_lan": true}"#.utf8))
        XCTAssertNil(s.historyMark)
        // A snapshot written before the mark existed.
        let old = Data(#"{"tasks": {}, "cursor": 12}"#.utf8)
        let c = try WispJSON.decoder.decode(TaskCollection.self, from: old)
        XCTAssertEqual(c.cursor, 12)
        XCTAssertEqual(c.historyMark, 0)
        // And the reply of the clear itself.
        let r = try WispJSON.decoder.decode(ClearHistoryResponse.self, from: Data(#"{"cleared": true, "history_mark": 58}"#.utf8))
        XCTAssertEqual(r.historyMark, 58)
    }

    func testServerResetLowersTheMarkWithoutPurging() throws {
        var c = TaskCollection(tasks: [try task("x", seq: 20)], cursor: 20)
        c.applyHistoryMark(15)
        XCTAssertEqual(c.count, 1)
        // The Mac's data directory was deleted: seq and the mark start again from 0.
        let reset = feed([ContractSample.task(id: "y", seq: 2)], cursor: 2, mark: 0)
        XCTAssertNil(c.applyHistoryMark(from: reset, requestedSince: 0))
        XCTAssertEqual(c.historyMark, 0)
        c.apply(feed: reset, requestedSince: 0)
        XCTAssertNotNil(c["y"], "the reset Mac's tasks are accepted")
        // Its first clear is recognised.
        XCTAssertEqual(c.applyHistoryMark(3)?.sorted(), ["y"])
    }

    func testClearHistoryRequestAndBusyReply() async throws {
        let client = APIClient(config: PairingConfig(baseURL: URL(string: "http://mac:8787")!, pairingKey: "k"),
                               session: MockURLProtocol.session())
        MockURLProtocol.handler = { _ in (200, Data(#"{"cleared": true, "history_mark": 42}"#.utf8)) }
        let mark = try await client.clearHistory()
        XCTAssertEqual(mark, 42)
        XCTAssertEqual(MockURLProtocol.paths, ["POST /v1/history/clear"])
        XCTAssertEqual(MockURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        MockURLProtocol.handler = { _ in
            (409, Data(#"{"error": {"code": "history_busy", "message": "A question is still being solved. Try again when it finishes."}}"#.utf8))
        }
        do {
            _ = try await client.clearHistory()
            XCTFail("a busy Mac must not report success")
        } catch let e as APIError {
            XCTAssertEqual(e.code, "history_busy")
            XCTAssertFalse(e.isTransient)
        }
    }

    func testPhoneLocalWipe() throws {
        let suite = "wisp-tests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let guardSet = NotifyGuard(defaults: d)
        XCTAssertTrue(guardSet.claim("old"))

        let photos = dir.appendingPathComponent("Submissions"), uploads = dir.appendingPathComponent("Uploads")
        func rec(_ id: String, _ phase: SubmissionRecord.Phase) -> SubmissionRecord {
            SubmissionRecord(clientTaskId: id, conversationId: "v", text: nil, imageCount: 1, createdAt: Date(),
                             phase: phase, contentType: "multipart/form-data; boundary=b")
        }
        var book = SubmissionBook()
        book.register(rec("accepted", .accepted(taskId: "old")))
        book.register(rec("failed", .notSent(message: "x", retryable: false)))
        book.register(rec("sending", .uploading))
        for id in ["accepted", "failed", "sending", "stray"] {
            let folder = photos.appendingPathComponent(id, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("01.jpg"))
        }
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        for id in ["failed", "sending", "stray"] { try Data([1]).write(to: uploads.appendingPathComponent(id + ".body")) }
        XCTAssertTrue(book.hasSubmissionInFlight, "Clear History is disabled while one is uploading")
        _ = try seedTwoTasks()

        // What the phone does once the Mac answered the clear with mark 10.
        XCTAssertEqual(store.applyHistoryMark(10)?.sorted(), ["new", "old"])
        let removed = LocalHistoryWipe.wipeSubmissions(book: &book, photosDir: photos, uploadsDir: uploads, notifyGuard: guardSet)

        XCTAssertEqual(removed.sorted(), ["accepted", "failed"])
        XCTAssertEqual(book.all.map(\.clientTaskId), ["sending"], "a submission still uploading becomes a new task")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.path), ["sending"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: uploads.path), ["sending.body"])
        XCTAssertTrue(guardSet.claim("old"), "the notified-ids set is empty")
        XCTAssertTrue(store.newestFirst.isEmpty)
        XCTAssertTrue(assets.allIds().isEmpty, "every cached PNG is gone")
        XCTAssertEqual(store.collection.historyMark, 10)

        // Nothing in flight: the whole book goes.
        book.markAccepted("sending", taskId: "t")
        LocalHistoryWipe.wipeSubmissions(book: &book, photosDir: photos, uploadsDir: uploads, notifyGuard: guardSet)
        XCTAssertTrue(book.all.isEmpty)
        XCTAssertFalse(book.hasSubmissionInFlight)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: uploads.path), [])
    }

    func testOtherPhoneForgetsOnlyAcceptedSubmissionsOfPurgedTasks() throws {
        let photos = dir.appendingPathComponent("Submissions"), uploads = dir.appendingPathComponent("Uploads")
        var book = SubmissionBook()
        for (id, phase) in [("a", SubmissionRecord.Phase.accepted(taskId: "old")), ("b", .accepted(taskId: "new")),
                            ("c", .notSent(message: "x", retryable: true))] {
            book.register(SubmissionRecord(clientTaskId: id, conversationId: "v", text: nil, imageCount: 1, createdAt: Date(),
                                           phase: phase, contentType: ""))
            try FileManager.default.createDirectory(at: photos.appendingPathComponent(id), withIntermediateDirectories: true)
        }
        let removed = LocalHistoryWipe.forgetAccepted(taskIds: ["old"], book: &book, photosDir: photos, uploadsDir: uploads)
        XCTAssertEqual(removed, ["a"])
        XCTAssertEqual(book.all.map(\.clientTaskId).sorted(), ["b", "c"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.path).sorted(), ["b", "c"])
    }
}
