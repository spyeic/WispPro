import Foundation
import Combine

/// Launch options. `-WispDemo YES` loads the bundled fixtures with no server and no pairing.
enum DemoMode {
    static var isOn: Bool {
        UserDefaults.standard.bool(forKey: "WispDemo") || ProcessInfo.processInfo.arguments.contains("--demo")
    }

    /// Debug: open this task (or "newest") directly on launch.
    static var openTask: String? { UserDefaults.standard.string(forKey: "WispOpen") }
    /// Debug: scroll the opened answer to "item.block" (0-based), e.g. "0.3", or "end".
    static var scrollTarget: String? { UserDefaults.standard.string(forKey: "WispScroll") }
    /// Debug: open the zoom view for "item.block" on launch.
    static var zoomTarget: String? { UserDefaults.standard.string(forKey: "WispZoom") }
    /// Debug (watch): open the answer's "jump to question" list on launch.
    static var showsJumpList: Bool { UserDefaults.standard.bool(forKey: "WispJump") }
}

/// Device-local flags that are not part of the server's task.
struct LocalFlags: Codable, Equatable {
    /// Tasks the user has opened on this device (drives the "new" marker).
    var opened: Set<String> = []
    /// Tasks whose answer and every asset are stored locally.
    var complete: Set<String> = []
    /// Tasks this device acknowledged to the Mac.
    var acked: Set<String> = []
    var lastSync: Date?
    var lastSyncError: String?
}

/// Observable, persisted task store used by both apps.
@MainActor
final class TaskStore: ObservableObject {
    @Published private(set) var collection: TaskCollection
    @Published private(set) var flags: LocalFlags
    @Published var isSyncing = false
    /// Counts purges by a newer history mark, so screens showing a purged answer can go back.
    @Published private(set) var purges = 0

    /// Runs after a newer history mark removed tasks (their ids, possibly none) and was stored.
    var onPurge: ((_ removed: [String], _ mark: Int) -> Void)?

    /// Task ids currently on screen; eviction never removes them.
    var pinned: Set<String> = []

    let fileURL: URL
    let assets: AssetStore
    var maxTasks: Int
    var maxBytes: Int

    private struct Snapshot: Codable {
        var collection: TaskCollection
        var flags: LocalFlags
    }

    init(fileURL: URL, assets: AssetStore, maxTasks: Int = 60, maxBytes: Int = 100 * 1024 * 1024) {
        self.fileURL = fileURL
        self.assets = assets
        self.maxTasks = maxTasks
        self.maxBytes = maxBytes
        if let data = try? Data(contentsOf: fileURL),
           let snap = try? WispJSON.decoder.decode(Snapshot.self, from: data) {
            collection = snap.collection
            flags = snap.flags
        } else {
            collection = TaskCollection()
            flags = LocalFlags()
        }
    }

    // MARK: Queries

    var newestFirst: [WispTask] { collection.newestFirst }
    func task(_ id: String) -> WispTask? { collection[id] }
    func isOpened(_ id: String) -> Bool { flags.opened.contains(id) }
    func isComplete(_ id: String) -> Bool { flags.complete.contains(id) }

    // MARK: Mutations

    @discardableResult
    func upsert(_ task: WispTask) -> UpsertResult {
        var c = collection
        let r = c.upsert(task)
        if r == .inserted || r == .updated { collection = c; save() }
        return r
    }

    @discardableResult
    func apply(feed: FeedResponse, since: Int) -> [UpsertResult] {
        var c = collection
        // The mark first: a page after a clear carries only tasks newer than it.
        let purged = c.applyHistoryMark(from: feed, requestedSince: since)
        let r = c.apply(feed: feed, requestedSince: since)
        if let purged {
            commitPurge(c, removed: purged)
        } else if c != collection {
            collection = c; save()
        }
        return r
    }

    /// Applies a history mark from the Mac (status, feed, the clear reply, or the phone's message to
    /// the watch). A newer mark deletes every task it covers and the assets no remaining task uses.
    /// Returns the removed ids, or nil when the mark is not newer than the one stored.
    @discardableResult
    func applyHistoryMark(_ mark: Int?) -> [String]? {
        guard let mark else { return nil }
        var c = collection
        guard let removed = c.applyHistoryMark(mark) else { return nil }
        commitPurge(c, removed: removed)
        return removed
    }

    private func commitPurge(_ c: TaskCollection, removed: [String]) {
        collection = c
        for id in removed {
            flags.opened.remove(id); flags.complete.remove(id); flags.acked.remove(id)
        }
        pinned.subtract(removed)
        let kept = Set(c.all.flatMap { $0.assets.map(\.id) })
        for id in assets.allIds() where !kept.contains(id) { assets.delete(id) }
        save()
        purges += 1
        onPurge?(removed, c.historyMark)
    }

    func markOpened(_ id: String) {
        guard !flags.opened.contains(id) else { return }
        flags.opened.insert(id); save()
    }

    func markComplete(_ id: String) {
        guard !flags.complete.contains(id) else { return }
        flags.complete.insert(id); save()
    }

    func markAcked(_ id: String) {
        guard !flags.acked.contains(id) else { return }
        flags.acked.insert(id); save()
    }

    func recordSync(error: String?) {
        if error == nil { flags.lastSync = Date() }
        flags.lastSyncError = error
        save()
    }

    func remove(_ id: String) {
        var c = collection
        c.remove(id)
        collection = c
        flags.opened.remove(id); flags.complete.remove(id); flags.acked.remove(id)
        save()
    }

    func resetAll() {
        collection = TaskCollection()
        flags = LocalFlags()
        for id in assets.allIds() { assets.delete(id) }
        save()
    }

    /// Whether every asset of this task is on disk.
    func hasAllAssets(_ task: WispTask) -> Bool {
        task.assets.allSatisfy { assets.has($0.id) }
    }

    /// Applies the bounded-cache policy. Returns the evicted task ids.
    @discardableResult
    func enforceLimits() -> [String] {
        let entries = collection.all.map {
            CachePolicy.Entry(taskId: $0.taskId, createdAt: $0.createdAt ?? .distantPast, assetIds: $0.assets.map(\.id))
        }
        var sizes: [String: Int] = [:]
        for id in assets.allIds() { sizes[id] = assets.size(id) }
        let plan = CachePolicy.plan(entries: entries, assetSizes: sizes, maxTasks: maxTasks, maxBytes: maxBytes,
                                    pinned: pinned)
        guard !plan.evictTasks.isEmpty || !plan.deleteAssets.isEmpty else { return [] }
        var c = collection
        for id in plan.evictTasks {
            c.remove(id)
            flags.opened.remove(id); flags.complete.remove(id); flags.acked.remove(id)
        }
        collection = c
        for id in plan.deleteAssets { assets.delete(id) }
        save()
        return plan.evictTasks
    }

    func save() {
        let snap = Snapshot(collection: collection, flags: flags)
        guard let data = try? WispJSON.encoder.encode(snap) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
