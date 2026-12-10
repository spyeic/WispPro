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

    /// Whether a submission is still being prepared or uploaded on this phone. Clear History waits
    /// for these: they may still become tasks on the Mac.
    var hasSubmissionInFlight: Bool {
        records.values.contains { $0.phase == .preparing || $0.phase == .uploading }
    }
}

/// The phone's local side of Clear History, after the Mac confirmed the clear (the tasks themselves
/// go through `TaskStore.applyHistoryMark`).
enum LocalHistoryWipe {
    /// Removes every submission that is not still preparing or uploading, together with its local
    /// photo copies (`photosDir/<client_task_id>/`) and upload body (`uploadsDir/<client_task_id>.body`),
    /// any file in those folders that belongs to no kept submission, and the notified-ids set.
    /// Returns the removed client task ids.
    @discardableResult
    static func wipeSubmissions(book: inout SubmissionBook, photosDir: URL, uploadsDir: URL,
                                notifyGuard: NotifyGuard) -> [String] {
        let inFlight = Set(book.all.filter { $0.phase == .preparing || $0.phase == .uploading }.map(\.clientTaskId))
        let removed = book.all.map(\.clientTaskId).filter { !inFlight.contains($0) }
        for id in removed { book.remove(id) }
        removeFiles(in: photosDir) { !inFlight.contains($0) }
        removeFiles(in: uploadsDir) { name in
            !inFlight.contains(name.hasSuffix(".body") ? String(name.dropLast(5)) : name)
        }
        notifyGuard.reset()
        return removed
    }

    /// Another device cleared the history: drops this phone's accepted submissions of the removed
    /// tasks with their local photo copies. Submissions that never reached the Mac stay.
    /// Returns the removed client task ids.
    @discardableResult
    static func forgetAccepted(taskIds: [String], book: inout SubmissionBook, photosDir: URL,
                               uploadsDir: URL) -> [String] {
        let gone = Set(taskIds)
        let removed = book.all.filter { $0.taskId.map(gone.contains) ?? false }.map(\.clientTaskId)
        for id in removed {
            book.remove(id)
            try? FileManager.default.removeItem(at: photosDir.appendingPathComponent(id, isDirectory: true))
            try? FileManager.default.removeItem(at: uploadsDir.appendingPathComponent(id + ".body"))
        }
        return removed
    }

    private static func removeFiles(in dir: URL, where shouldRemove: (String) -> Bool) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        for name in names where shouldRemove(name) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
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

/// How one submission's multipart body reaches the Mac: first directly, with an ordinary
/// URLSession while the app runs (under a keep-running assertion), and only as a fallback through
/// the background URLSession, whose transfers the system may hold back (Low Data Mode, tasks
/// created while the app is in the background).
///
/// - Direct success: accepted. A background upload of the same body still in flight is cancelled.
/// - Direct failure with a network problem (timeout, connection lost, offline): the same body file
///   goes to the background session, which waits for connectivity and survives suspension.
/// - Direct failure the background session would meet the same way (the Mac answered with an HTTP
///   error, App Transport Security, unreachable host, bad address, missing body): not sent, with
///   the reason. Any background upload of it is cancelled.
/// - The assertion is about to expire: the direct upload is cancelled and the background session
///   takes over.
/// - The first answer wins. A later answer for the same submission from the other path (the Mac
///   deduplicates by client_task_id, so it is the same task) is dropped.
///
/// Pure bookkeeping around injected effects, so the transitions are unit-tested.
@MainActor
final class UploadCoordinator {
    enum Route: Equatable { case direct, background }

    /// What a failed direct upload means for the submission.
    enum FailureKind: Equatable {
        /// The background session would fail the same way: show "not sent".
        case definite
        /// The network let us down; the background session can still get it through.
        case network
        /// Cancelled by us (expiry handover, discard, a win of the other path).
        case cancelled
    }

    struct Effects {
        /// Sends `request` with the body file over an ordinary URLSession. Returns the body of a
        /// 2xx reply; throws `APIError.http` for an HTTP error and the URL error otherwise.
        var sendDirect: (URLRequest, URL) async throws -> Data
        var startBackground: (_ clientTaskId: String, URLRequest, URL) -> Void
        var cancelBackground: (_ clientTaskId: String) -> Void
        /// Begins a keep-running assertion and returns its end function, or nil when the app has
        /// no time left. `onExpire` runs shortly before the system's time runs out.
        var beginAssertion: (_ name: String, _ onExpire: @escaping @MainActor () -> Void) -> (() -> Void)?
    }

    var onAccepted: (_ clientTaskId: String, WispTask) -> Void = { _, _ in }
    var onFailed: (_ clientTaskId: String, APIError) -> Void = { _, _ in }

    private struct Attempt {
        var id: Int
        var request: URLRequest
        var bodyURL: URL
        var task: Task<Void, Never>?
        var end: (() -> Void)?
    }

    private let effects: Effects
    private var direct: [String: Attempt] = [:]
    private var routes: [String: Route] = [:]
    private var accepted = Set<String>()
    private var nextAttempt = 0

    init(effects: Effects) {
        self.effects = effects
    }

    /// Where the submission's upload currently is, if anywhere this process knows of.
    func route(_ clientTaskId: String) -> Route? { routes[clientTaskId] }

    func isUploadingDirectly(_ clientTaskId: String) -> Bool { direct[clientTaskId] != nil }

    /// Starts a direct upload, unless one is already running for this submission. A background
    /// upload already in flight is left alone until one of the two answers.
    func start(_ clientTaskId: String, request: URLRequest, bodyURL: URL) {
        guard direct[clientTaskId] == nil, !accepted.contains(clientTaskId) else { return }
        nextAttempt += 1
        let id = nextAttempt
        guard let end = effects.beginAssertion("Upload \(clientTaskId)", { [weak self] in
            self?.expire(clientTaskId, attempt: id)
        }) else {
            // No time left to run anything ourselves: the system has to do it.
            handOver(clientTaskId, request: request, bodyURL: bodyURL)
            return
        }
        routes[clientTaskId] = .direct
        direct[clientTaskId] = Attempt(id: id, request: request, bodyURL: bodyURL, task: nil, end: end)
        let send = effects.sendDirect
        direct[clientTaskId]?.task = Task { [weak self] in
            let outcome: Result<Data, Error>
            do { outcome = .success(try await send(request, bodyURL)) } catch { outcome = .failure(error) }
            self?.directFinished(clientTaskId, attempt: id, outcome)
        }
    }

    /// Discard: stop every path.
    func cancel(_ clientTaskId: String) {
        if let a = direct.removeValue(forKey: clientTaskId) {
            a.task?.cancel()
            a.end?()
        }
        routes[clientTaskId] = nil
        effects.cancelBackground(clientTaskId)
    }

    /// The background session's upload of this submission finished (possibly after a relaunch).
    func backgroundFinished(_ clientTaskId: String, _ result: Result<WispTask, Error>) {
        guard !accepted.contains(clientTaskId) else { return } // the other path already answered
        switch result {
        case .success(let task):
            let running = direct.removeValue(forKey: clientTaskId)
            running?.task?.cancel()
            accept(clientTaskId, task, cancelBackground: false)
            running?.end?()
        case .failure(let error):
            // A running direct attempt decides; a cancellation is ours.
            guard direct[clientTaskId] == nil, Self.classify(error) != .cancelled else { return }
            routes[clientTaskId] = nil
            onFailed(clientTaskId, APIError.from(error))
        }
    }

    // MARK: Transitions

    private func directFinished(_ clientTaskId: String, attempt id: Int, _ outcome: Result<Data, Error>) {
        // Stale: handed over at expiry, cancelled, or answered by the background session.
        guard let a = direct[clientTaskId], a.id == id else { return }
        direct[clientTaskId] = nil
        defer { a.end?() } // after the outcome is recorded
        switch outcome {
        case .success(let data):
            if let env = try? WispJSON.decoder.decode(TaskEnvelope.self, from: data) {
                accept(clientTaskId, env.task, cancelBackground: true)
            } else {
                fail(clientTaskId, .decoding("upload reply"))
            }
        case .failure(let error):
            switch Self.classify(error) {
            case .definite:
                fail(clientTaskId, APIError.from(error))
            case .network, .cancelled:
                // A cancellation we did not ask for (ours always removes the attempt first).
                handOver(clientTaskId, request: a.request, bodyURL: a.bodyURL)
            }
        }
    }

    private func expire(_ clientTaskId: String, attempt id: Int) {
        guard let a = direct[clientTaskId], a.id == id else { return }
        direct[clientTaskId] = nil
        a.task?.cancel()
        handOver(clientTaskId, request: a.request, bodyURL: a.bodyURL)
        a.end?()
    }

    private func handOver(_ clientTaskId: String, request: URLRequest, bodyURL: URL) {
        routes[clientTaskId] = .background
        effects.startBackground(clientTaskId, request, bodyURL)
    }

    private func accept(_ clientTaskId: String, _ task: WispTask, cancelBackground: Bool) {
        accepted.insert(clientTaskId)
        routes[clientTaskId] = nil
        if cancelBackground { effects.cancelBackground(clientTaskId) }
        onAccepted(clientTaskId, task)
    }

    private func fail(_ clientTaskId: String, _ error: APIError) {
        routes[clientTaskId] = nil
        effects.cancelBackground(clientTaskId)
        onFailed(clientTaskId, error)
    }

    nonisolated static func classify(_ error: Error) -> FailureKind {
        if error is CancellationError { return .cancelled }
        if let api = error as? APIError {
            switch api {
            case .transport: return .network
            case .http, .decoding, .badURL, .notConfigured: return .definite
            }
        }
        if let u = error as? URLError {
            switch u.code {
            case .cancelled:
                return .cancelled
            case .appTransportSecurityRequiresSecureConnection, .badURL, .unsupportedURL,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
                 .clientCertificateRejected, .clientCertificateRequired, .userAuthenticationRequired,
                 .fileDoesNotExist, .noPermissionsToReadFile, .cannotOpenFile:
                return .definite
            default:
                return .network
            }
        }
        return .network
    }
}
