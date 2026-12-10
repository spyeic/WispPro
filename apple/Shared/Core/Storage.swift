import Foundation

enum AppPaths {
    /// Root of everything Wisp stores. Demo mode uses a separate root so fixture data never mixes
    /// with real answers.
    static var root: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(DemoMode.isOn ? "WispDemo" : "Wisp", isDirectory: true)
    }()

    static func dir(_ name: String) -> URL {
        let u = root.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

/// Persisted set of task ids that already produced a notification. Guarantees at most one
/// notification per answer even when the same completion arrives through several paths.
final class NotifyGuard {
    private let defaults: UserDefaults
    private let key = "wisp.notifiedTaskIds"
    private let capacity: Int
    private let lock = NSLock()

    init(defaults: UserDefaults = .standard, capacity: Int = 500) {
        self.defaults = defaults
        self.capacity = capacity
    }

    private var ids: [String] { defaults.stringArray(forKey: key) ?? [] }

    func hasNotified(_ taskId: String) -> Bool { lock.withLock { ids.contains(taskId) } }

    /// Forgets every id (Clear History).
    func reset() { lock.withLock { defaults.removeObject(forKey: key) } }

    /// Returns true exactly once per task id; the id is recorded before returning.
    func claim(_ taskId: String) -> Bool {
        lock.withLock {
            var list = ids
            if list.contains(taskId) { return false }
            list.append(taskId)
            if list.count > capacity { list.removeFirst(list.count - capacity) }
            defaults.set(list, forKey: key)
            return true
        }
    }
}

/// On-disk PNG cache keyed by asset id. Asset ids are content hashes, so a cached file never
/// needs refreshing.
final class AssetStore {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static let shared = AssetStore(directory: AppPaths.dir("Assets"))

    func fileURL(_ id: String) -> URL {
        // Ids are hex hashes; strip anything that could escape the directory.
        let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return directory.appendingPathComponent(safe + ".png")
    }

    func has(_ id: String) -> Bool { FileManager.default.fileExists(atPath: fileURL(id).path) }

    func data(_ id: String) -> Data? { try? Data(contentsOf: fileURL(id)) }

    func write(_ id: String, data: Data) throws {
        try data.write(to: fileURL(id), options: .atomic)
    }

    /// Moves a file in (used for WatchConnectivity transfers whose file disappears on return).
    func adopt(_ id: String, from url: URL) throws {
        let dest = fileURL(id)
        if FileManager.default.fileExists(atPath: dest.path) { return }
        try FileManager.default.moveItem(at: url, to: dest)
    }

    func size(_ id: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: fileURL(id).path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    func delete(_ id: String) { try? FileManager.default.removeItem(at: fileURL(id)) }

    func allIds() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasSuffix(".png") }.map { String($0.dropLast(4)) }
    }
}

/// Eviction for the bounded offline store: keep the newest tasks within a count and byte budget,
/// never evict pinned tasks (the one on screen), and delete only assets no kept task references.
enum CachePolicy {
    struct Entry {
        var taskId: String
        var createdAt: Date
        var assetIds: [String]
    }

    struct Plan: Equatable {
        var evictTasks: [String]
        var deleteAssets: [String]
    }

    static func plan(entries: [Entry], assetSizes: [String: Int], maxTasks: Int, maxBytes: Int,
                     pinned: Set<String>) -> Plan {
        let newestFirst = entries.sorted { $0.createdAt > $1.createdAt }
        var kept: [Entry] = []
        var evicted: [String] = []
        var keptAssets = Set<String>()
        var bytes = 0

        func cost(_ e: Entry) -> Int {
            Set(e.assetIds).subtracting(keptAssets).reduce(0) { $0 + (assetSizes[$1] ?? 0) }
        }

        // Pinned tasks are kept first so they always fit, whatever their age.
        for e in newestFirst where pinned.contains(e.taskId) {
            bytes += cost(e); keptAssets.formUnion(e.assetIds); kept.append(e)
        }
        for e in newestFirst where !pinned.contains(e.taskId) {
            let c = cost(e)
            if kept.count < maxTasks && bytes + c <= maxBytes {
                bytes += c; keptAssets.formUnion(e.assetIds); kept.append(e)
            } else {
                evicted.append(e.taskId)
            }
        }
        let allAssets = Set(assetSizes.keys).union(entries.flatMap(\.assetIds))
        let deleteAssets = allAssets.subtracting(keptAssets).sorted()
        return Plan(evictTasks: evicted, deleteAssets: deleteAssets)
    }
}
