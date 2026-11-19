import Foundation

/// Loads the server's rendered fixtures (`shared/fixtures/` copied into `apple/Fixtures/`):
/// task JSON files and `assets/<id>.png`. Used by demo mode and by the unit tests.
enum FixtureLoader {
    /// Decodes a fixture file that is `{"task": Task}`, a feed page, a conversation, or a bare Task.
    /// Other files (sample_status.json) yield no tasks.
    static func tasks(in data: Data) -> [WispTask] {
        if let env = try? WispJSON.decoder.decode(TaskEnvelope.self, from: data) { return [env.task] }
        if let feed = try? WispJSON.decoder.decode(FeedResponse.self, from: data) { return feed.tasks }
        if let c = try? WispJSON.decoder.decode(ConversationEnvelope.self, from: data) { return c.conversation.tasks }
        if let task = try? WispJSON.decoder.decode(WispTask.self, from: data) { return [task] }
        return []
    }

    static func taskFiles(in dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func allTasks(in dir: URL) -> [WispTask] {
        var c = TaskCollection()
        for url in taskFiles(in: dir) {
            if let data = try? Data(contentsOf: url) { for t in tasks(in: data) { c.upsert(t) } }
        }
        return c.newestFirst
    }

    static func assetFiles(in dir: URL) -> [URL] {
        let assets = dir.appendingPathComponent("assets", isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "png" }
    }

    static var bundledDirectory: URL? { Bundle.main.url(forResource: "Fixtures", withExtension: nil) }

    /// Fills a store with the bundled fixtures (demo mode). Idempotent.
    @MainActor
    static func loadDemo(into store: TaskStore, from dir: URL? = bundledDirectory) {
        guard let dir else { return }
        for url in assetFiles(in: dir) {
            let id = url.deletingPathExtension().lastPathComponent
            if !store.assets.has(id), let data = try? Data(contentsOf: url) { try? store.assets.write(id, data: data) }
        }
        for t in allTasks(in: dir) {
            store.upsert(t)
            if t.status == .completed && store.hasAllAssets(t) { store.markComplete(t.taskId) }
        }
    }
}
