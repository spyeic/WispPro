import Foundation

/// Pulls `/v1/feed` into a TaskStore, downloads every asset of completed answers, and only then
/// acknowledges delivery for this device. Used by the watch (primary delivery path) and by the
/// phone (foreground reconcile, background refresh).
@MainActor
final class FeedSyncer {
    enum Device: String { case watch, phone }

    struct Report: Equatable {
        var changed: [String] = []          // task ids inserted or updated
        var newlyComplete: [String] = []    // completed tasks whose assets just became local
        var assetFailures: Int = 0
    }

    let store: TaskStore
    let device: Device
    let clientProvider: () -> APIClient?
    var pageLimit = 50
    var maxPages = 20

    private var running: Task<Report, Error>?

    init(store: TaskStore, device: Device, client: @escaping () -> APIClient?) {
        self.store = store
        self.device = device
        self.clientProvider = client
    }

    /// Runs one sync. Concurrent callers share the in-flight run.
    /// `full` also fetches the newest tasks with since=0, which repairs a server whose data was reset.
    @discardableResult
    func sync(full: Bool = false) async throws -> Report {
        if let running { return try await running.value }
        let t = Task { try await self.run(full: full) }
        running = t
        defer { running = nil }
        return try await t.value
    }

    private func run(full: Bool) async throws -> Report {
        guard let client = clientProvider() else {
            store.recordSync(error: APIError.notConfigured.errorDescription)
            throw APIError.notConfigured
        }
        store.isSyncing = true
        defer { store.isSyncing = false }
        var report = Report()
        do {
            if full && store.collection.cursor != 0 {
                let page = try await client.feed(since: 0, limit: min(pageLimit, 30))
                record(store.apply(feed: page, since: 0), page.tasks, into: &report)
            }
            var pages = 0
            while pages < maxPages {
                let since = store.collection.cursor
                let page = try await client.feed(since: since, limit: pageLimit)
                record(store.apply(feed: page, since: since), page.tasks, into: &report)
                pages += 1
                if !page.hasMore || page.cursor <= since { break }
            }
            try await completeDeliveries(client: client, report: &report)
            store.recordSync(error: nil)
        } catch {
            let e = APIError.from(error)
            store.recordSync(error: e.errorDescription)
            throw e
        }
        store.enforceLimits()
        return report
    }

    private func record(_ results: [UpsertResult], _ tasks: [WispTask], into report: inout Report) {
        for (r, t) in zip(results, tasks) where r == .inserted || r == .updated {
            if !report.changed.contains(t.taskId) { report.changed.append(t.taskId) }
        }
    }

    /// For completed tasks: fetch missing assets, then ack once everything is on disk.
    func completeDeliveries(client: APIClient, report: inout Report) async throws {
        let pending = store.collection.all.filter { $0.status == .completed && !store.isComplete($0.taskId) }
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        for task in pending {
            if try await fetchAssets(task, client: client) {
                store.markComplete(task.taskId)
                report.newlyComplete.append(task.taskId)
            } else {
                report.assetFailures += 1
            }
        }
        try await ackCompleted(client: client)
    }

    /// Downloads assets not yet on disk. Returns true when all are present.
    func fetchAssets(_ task: WispTask, client: APIClient) async throws -> Bool {
        var ok = true
        for asset in task.assets where !store.assets.has(asset.id) {
            do {
                let data = try await client.asset(asset)
                try store.assets.write(asset.id, data: data)
            } catch let e as APIError where e.isTransient {
                throw e // the Mac went away; stop this sync and report it
            } catch {
                ok = false // a single missing asset falls back to `plain`; retry next sync
            }
        }
        return ok && store.hasAllAssets(task)
    }

    /// Acks every locally complete task this device has not acked yet.
    func ackCompleted(client: APIClient) async throws {
        for task in store.collection.all where store.isComplete(task.taskId) && !store.flags.acked.contains(task.taskId) {
            let already: Bool = {
                switch device {
                case .watch: return task.delivery?.watchReceivedAt != nil
                case .phone: return task.delivery?.phoneReceivedAt != nil
                }
            }()
            if already { store.markAcked(task.taskId); continue }
            let updated = try await client.ack(task.taskId, device: device.rawValue)
            store.upsert(updated)
            store.markAcked(task.taskId)
        }
    }
}
