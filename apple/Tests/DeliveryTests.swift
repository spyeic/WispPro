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
