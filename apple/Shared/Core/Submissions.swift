import Foundation

/// A submission made on this phone: one tap on Send. Its `clientTaskId` is created once
/// and reused by every retry of the same upload, so the Mac never runs it twice.
struct SubmissionRecord: Codable, Equatable, Identifiable {
    enum Phase: Codable, Equatable {
        /// New Question: registered on Send while its photos are still being loaded and converted
        /// on the phone. There is no body file yet, so there is nothing to upload or retry. This
        /// work lives only in the app process; a record still preparing at launch was cut off.
        case preparing
        /// Waiting for (or in) the upload. The multipart body file is on disk.
        case uploading
        /// The Mac accepted it; from here the TaskStore copy is authoritative.
        case accepted(taskId: String)
        /// The upload did not reach the Mac or was rejected before a task existed.
        case notSent(message: String, retryable: Bool)
    }

    var clientTaskId: String
    var conversationId: String
    var text: String?
    var imageCount: Int
    var createdAt: Date
    var phase: Phase
    /// Content-Type header of the body file (carries the multipart boundary). Empty while preparing.
    var contentType: String
    var attempts: Int = 0
    var lastAttemptAt: Date?

    var id: String { clientTaskId }

    var taskId: String? {
        if case .accepted(let id) = phase { return id }
        return nil
    }

    var displayState: DisplayState? {
        switch phase {
        case .preparing: return .preparing(imageCount: imageCount)
        case .uploading: return .uploading
        case .notSent(let m, _): return .uploadFailed(message: m)
        case .accepted: return nil
        }
    }
}

/// Pure bookkeeping of submissions (persisted by the phone).
struct SubmissionBook: Codable, Equatable {
    private(set) var records: [String: SubmissionRecord] = [:]

    /// Registers a new submission. A second call with the same clientTaskId (double tap,
    /// re-entrant send) returns the existing record and changes nothing.
    @discardableResult
    mutating func register(_ r: SubmissionRecord) -> (record: SubmissionRecord, isNew: Bool) {
        if let existing = records[r.clientTaskId] { return (existing, false) }
        records[r.clientTaskId] = r
        return (r, true)
    }

    /// Prepares a retry of an upload that did not reach the Mac: same clientTaskId, same body.
    mutating func beginRetry(_ clientTaskId: String, now: Date = Date()) -> SubmissionRecord? {
        guard var r = records[clientTaskId] else { return nil }
        switch r.phase {
        case .accepted: return nil // the Mac already has it; never send again
        case .preparing: return nil // no body yet; preparation moves it on with `finishPreparing`
        case .uploading, .notSent: break
        }
        r.phase = .uploading
        r.attempts += 1
        r.lastAttemptAt = now
        records[clientTaskId] = r
        return r
    }

    /// Preparation finished and the body file is on disk: the record continues as a normal upload.
    /// Only a record that is still preparing moves on; one discarded or marked not sent meanwhile
    /// returns nil and must not be uploaded.
    mutating func finishPreparing(_ clientTaskId: String, imageCount: Int, contentType: String,
                                  now: Date = Date()) -> SubmissionRecord? {
        guard var r = records[clientTaskId], r.phase == .preparing else { return nil }
        r.phase = .uploading
        r.imageCount = imageCount
        r.contentType = contentType
        r.attempts = 1
        r.lastAttemptAt = now
        records[clientTaskId] = r
        return r
    }

    /// At launch. Preparation runs only inside the app process, so a record still preparing when
    /// the book is loaded was cut off (the app was killed or crashed). It becomes not sent, without
    /// a retry: there is no body to retry with. Returns the ids it changed.
    @discardableResult
    mutating func recoverInterruptedPreparations(message: String) -> [String] {
        let stuck = records.values.filter { $0.phase == .preparing }.map(\.clientTaskId).sorted()
        for id in stuck { records[id]?.phase = .notSent(message: message, retryable: false) }
        return stuck
    }

    mutating func markAccepted(_ clientTaskId: String, taskId: String) {
        records[clientTaskId]?.phase = .accepted(taskId: taskId)
    }

    mutating func markNotSent(_ clientTaskId: String, message: String, retryable: Bool) {
        guard let r = records[clientTaskId] else { return }
        if case .accepted = r.phase { return }
        records[clientTaskId]?.phase = .notSent(message: message, retryable: retryable)
    }

    mutating func remove(_ clientTaskId: String) { records.removeValue(forKey: clientTaskId) }

    subscript(id: String) -> SubmissionRecord? { records[id] }

    var all: [SubmissionRecord] { records.values.sorted { $0.createdAt < $1.createdAt } }

    var pendingUploads: [SubmissionRecord] {
        all.filter { if case .uploading = $0.phase { return true } else { return false } }
    }

    func record(taskId: String) -> SubmissionRecord? {
        records.values.first { $0.taskId == taskId }
    }

    /// Whether this phone submitted the task (used to decide about notifications).
    func isMine(_ task: WispTask) -> Bool {
        if let c = task.clientTaskId, records[c] != nil { return true }
        return record(taskId: task.taskId) != nil
    }
}

/// Decides whether a terminal task deserves the single notification.
enum NotificationPolicy {
    /// Only answers this phone asked for, only if they finished recently (a fresh install
    /// syncing old history must not produce a burst), only once (the guard).
    static func shouldNotify(_ task: WispTask, isMine: Bool, now: Date = Date(), maxAge: TimeInterval = 6 * 3600) -> Bool {
        guard isMine, task.status.isTerminal else { return false }
        let finished = task.finishedAt ?? now
        return now.timeIntervalSince(finished) <= maxAge
    }

    static func content(for task: WispTask) -> (title: String, body: String)? {
        switch task.status {
        case .completed:
            let t = task.answer?.title ?? ""
            return (t.isEmpty ? "Answer ready" : t, "")
        case .failed:
            return ("Not solved", task.error?.message ?? "The task failed.")
        default:
            return nil
        }
    }
}
