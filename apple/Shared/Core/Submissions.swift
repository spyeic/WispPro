import Foundation

/// A submission made on this phone: one tap on Send. Its `clientTaskId` is created once
/// and reused by every retry of the same upload, so the Mac never runs it twice.
struct SubmissionRecord: Codable, Equatable, Identifiable {
    enum Phase: Codable, Equatable {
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
    /// Content-Type header of the body file (carries the multipart boundary).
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
        case .uploading, .notSent: break
        }
        r.phase = .uploading
        r.attempts += 1
        r.lastAttemptAt = now
        records[clientTaskId] = r
        return r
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
