import Foundation

/// The states the UI shows, kept distinct as the requirements ask.
enum DisplayState: Equatable, Hashable {
    /// Client only: New Question's photos are being loaded and converted on the phone.
    case preparing(imageCount: Int)
    /// Client only: the request has not been accepted by the Mac yet.
    case uploading
    /// Client only: the upload did not reach the Mac. Retrying reuses the same client_task_id.
    case uploadFailed(message: String)
    case queued
    case running
    /// The Mac finished; the watch has not confirmed it stored the answer yet.
    case completedOnMac
    /// The watch acknowledged it stored the answer and every asset (`delivery.watch_received_at`).
    case receivedByWatch
    case failed(code: String, message: String)
    case unknown(String)

    static func of(_ task: WispTask) -> DisplayState {
        switch task.status {
        case .queued: return .queued
        case .running: return .running
        case .completed:
            return task.delivery?.watchReceivedAt != nil ? .receivedByWatch : .completedOnMac
        case .failed:
            return .failed(code: task.error?.code ?? "internal_error",
                           message: task.error?.message ?? "The task failed.")
        case .unknown(let raw): return .unknown(raw)
        }
    }

    var label: String {
        switch self {
        case .preparing(let n): return n == 1 ? "Preparing 1 photo…" : "Preparing \(n) photos…"
        case .uploading: return "Uploading"
        case .uploadFailed: return "Not sent"
        case .queued: return "Waiting"
        case .running: return "Solving"
        case .completedOnMac: return "Done on Mac"
        case .receivedByWatch: return "On watch"
        case .failed: return "Failed"
        case .unknown(let s): return s.capitalized
        }
    }

    var symbol: String {
        switch self {
        case .preparing: return "photo.stack"
        case .uploading: return "arrow.up.circle"
        case .uploadFailed: return "exclamationmark.arrow.circlepath"
        case .queued: return "hourglass"
        case .running: return "gearshape.2"
        case .completedOnMac: return "checkmark.circle"
        case .receivedByWatch: return "applewatch"
        case .failed: return "xmark.octagon"
        case .unknown: return "questionmark.circle"
        }
    }

    var isInProgress: Bool {
        switch self {
        case .preparing, .uploading, .queued, .running: return true
        default: return false
        }
    }

    var isAttachmentsExpired: Bool {
        if case .failed(let code, _) = self { return code == TaskError.attachmentsExpired }
        return false
    }
}

enum UpsertResult: Equatable {
    case inserted
    case updated
    case unchanged
    /// The incoming copy is older (lower seq) than what is stored; nothing changed.
    case stale
}

/// Pure task bookkeeping shared by the phone and the watch. Tasks are keyed by `task_id`,
/// so receiving the same task any number of times, from the feed, a wait request or
/// WatchConnectivity, never creates a second entry.
struct TaskCollection: Codable, Equatable {
    private(set) var tasks: [String: WispTask] = [:]
    /// Highest feed `seq` this device has consumed. Persisted.
    private(set) var cursor: Int = 0

    init(tasks: [WispTask] = [], cursor: Int = 0) {
        for t in tasks { _ = upsert(t) }
        self.cursor = cursor
    }

    @discardableResult
    mutating func upsert(_ incoming: WispTask) -> UpsertResult {
        guard let existing = tasks[incoming.taskId] else {
            tasks[incoming.taskId] = incoming
            return .inserted
        }
        if incoming.seq < existing.seq { return .stale }
        if incoming == existing { return .unchanged }
        tasks[incoming.taskId] = incoming
        return .updated
    }

    /// Applies one feed page that was requested with `since`.
    @discardableResult
    mutating func apply(feed: FeedResponse, requestedSince since: Int) -> [UpsertResult] {
        let results = feed.tasks.map { upsert($0) }
        if since == 0 {
            // A since=0 page is "the most recent tasks", not a continuation.
            // - A device with no cursor yet starts from it (older history is not wanted).
            // - A device with a cursor only learns that the server's seq went backwards (its data
            //   was reset); it must never jump forward past tasks it has not seen.
            if cursor == 0 || feed.cursor < cursor { cursor = feed.cursor }
        } else {
            cursor = max(cursor, feed.cursor)
        }
        return results
    }

    mutating func resetCursor() { cursor = 0 }

    mutating func remove(_ taskId: String) { tasks.removeValue(forKey: taskId) }

    subscript(id: String) -> WispTask? { tasks[id] }

    var all: [WispTask] { Array(tasks.values) }

    var count: Int { tasks.count }

    /// Newest first by creation time, then by seq.
    var newestFirst: [WispTask] {
        tasks.values.sorted { a, b in
            let da = a.createdAt ?? .distantPast, db = b.createdAt ?? .distantPast
            if da != db { return da > db }
            return a.seq > b.seq
        }
    }

    func task(clientTaskId: String) -> WispTask? {
        tasks.values.first { $0.clientTaskId == clientTaskId }
    }

    func conversation(_ id: String) -> [WispTask] {
        tasks.values.filter { $0.conversationId == id }.sorted { a, b in
            let da = a.createdAt ?? .distantPast, db = b.createdAt ?? .distantPast
            if da != db { return da < db }
            return a.seq < b.seq
        }
    }
}
