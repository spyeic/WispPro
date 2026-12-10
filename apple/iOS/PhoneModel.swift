import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// The phone's state and the submit / recover / notify / forward logic.
@MainActor
final class PhoneModel: ObservableObject {
    static let shared = PhoneModel()

    let pairing = PairingStore.shared
    let store: TaskStore
    let loader: AssetImageLoader
    private(set) var syncer: FeedSyncer!
    private(set) var uploads: UploadCoordinator!
    let notifyGuard = NotifyGuard()

    @Published private(set) var book: SubmissionBook
    @Published var serverStatus: ServerStatus?
    @Published var lastError: String?

    private let bookURL: URL
    let uploadsDir = AppPaths.dir("Uploads")
    let photosDir = AppPaths.dir("Submissions")

    private init() {
        let assets = AssetStore.shared
        store = TaskStore(fileURL: AppPaths.root.appendingPathComponent("tasks.json"), assets: assets,
                          maxTasks: 300, maxBytes: 300 * 1024 * 1024)
        loader = AssetImageLoader(store: assets)
        bookURL = AppPaths.root.appendingPathComponent("submissions.json")
        if let data = try? Data(contentsOf: bookURL), let b = try? WispJSON.decoder.decode(SubmissionBook.self, from: data) {
            book = b
        } else {
            book = SubmissionBook()
        }
        // New Question preparation runs only inside this process; anything still preparing at
        // launch was cut off by a kill and would otherwise show "Preparing…" forever.
        if !book.recoverInterruptedPreparations(message: Self.interruptedMessage).isEmpty { saveBook() }
        syncer = FeedSyncer(store: store, device: .phone) { [weak self] in self?.client() }
        uploads = UploadCoordinator(effects: .init(
            sendDirect: { request, bodyURL in try await DirectUpload.send(request, bodyURL: bodyURL) },
            startBackground: { id, request, bodyURL in
                BackgroundTransfer.shared.upload(clientTaskId: id, request: request, bodyURL: bodyURL)
            },
            cancelBackground: { id in BackgroundTransfer.shared.cancelUpload(clientTaskId: id) },
            beginAssertion: { name, onExpire in
                let assertion = BackgroundAssertion(name: name, onExpire: onExpire)
                return assertion.isActive ? { assertion.end() } : nil
            }))
        uploads.onAccepted = { [weak self] id, task in self?.uploadAccepted(clientTaskId: id, task: task) }
        uploads.onFailed = { [weak self] id, error in self?.uploadFailed(clientTaskId: id, error: error) }
        loader.fetcher = { [weak self] asset in
            guard let client = self?.client() else { return nil }
            return try? await client.asset(asset)
        }
        if let data = UserDefaults.standard.data(forKey: "wisp.lastStatus"),
           let s = try? WispJSON.decoder.decode(ServerStatus.self, from: data) {
            serverStatus = s
        }
        if DemoMode.isOn {
            FixtureLoader.loadDemo(into: store)
        }
        store.onPurge = { [weak self] removed, mark in self?.historyPurged(removed, mark: mark) }
    }

    var limits: Limits { serverStatus?.limits ?? .fallback }

    func client() -> APIClient? {
        guard !DemoMode.isOn, let config = pairing.config else { return nil }
        return APIClient(config: config)
    }

    var isPaired: Bool { pairing.config != nil }

    // MARK: Persistence

    private func saveBook() {
        guard let data = try? WispJSON.encoder.encode(book) else { return }
        try? data.write(to: bookURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func mutateBook(_ f: (inout SubmissionBook) -> Void) {
        var b = book
        f(&b)
        book = b
        saveBook()
    }

    // MARK: Submit

    /// One tap on Send. `clientTaskId` was created once for that tap; calling again with the same
    /// id (double tap) does nothing. `images` are JPEG data in the user's order.
    func submit(clientTaskId: String, conversationId: String?, text: String?, images: [Data]) throws {
        guard book[clientTaskId] == nil else { return }
        guard let client = client() else { throw APIError.notConfigured }
        let convo = conversationId ?? UUID().uuidString.lowercased()
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard note != nil || !images.isEmpty else { throw APIError.http(status: 400, code: "empty_request", message: "Add a photo or a question.") }

        let (bodyURL, contentType) = try writeUpload(clientTaskId: clientTaskId, conversationId: convo, text: note, images: images)
        let record = SubmissionRecord(clientTaskId: clientTaskId, conversationId: convo, text: note,
                                      imageCount: images.count, createdAt: Date(), phase: .uploading,
                                      contentType: contentType, attempts: 1, lastAttemptAt: Date())
        mutateBook { $0.register(record) }
        startUpload(record, bodyURL: bodyURL, client: client)
    }

    /// Sends the body directly now, with the background session as fallback (`UploadCoordinator`).
    private func startUpload(_ record: SubmissionRecord, bodyURL: URL, client: APIClient) {
        var request = client.request("/v1/tasks", method: "POST", timeout: 60)
        request.setValue(record.contentType, forHTTPHeaderField: "Content-Type")
        uploads.start(record.clientTaskId, request: request, bodyURL: bodyURL)
        ensurePolling()
    }

    /// Writes the local photo copies (for the thread view and for re-uploading after
    /// `attachments_expired`) and the multipart body. Returns the body file and its Content-Type.
    private func writeUpload(clientTaskId: String, conversationId: String, text: String?,
                             images: [Data]) throws -> (URL, String) {
        let dir = photosDir.appendingPathComponent(clientTaskId, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, data) in images.enumerated() {
            try data.write(to: dir.appendingPathComponent(String(format: "%02d.jpg", i + 1)), options: .atomic)
        }
        let form = MultipartForm.submission(clientTaskId: clientTaskId, conversationId: conversationId, text: text,
                                            images: images.map { ($0, "image/jpeg") })
        let bodyURL = bodyURL(clientTaskId)
        try form.encoded().write(to: bodyURL, options: .atomic)
        return (bodyURL, form.contentType)
    }

    private func bodyURL(_ clientTaskId: String) -> URL {
        uploadsDir.appendingPathComponent(clientTaskId + ".body")
    }

    // MARK: New Question: Send first, prepare afterwards

    static let interruptedMessage = "Wisp was closed before these photos were ready. Send them again."

    /// Loads one selected photo's original data, in whatever form the source gives it.
    typealias PhotoSource = () async throws -> Data

    /// Running preparations, so Discard can stop one.
    private var preparations: [String: Task<Void, Never>] = [:]

    /// New Question's Send. Registers the submission at once in the preparing phase (so the sheet
    /// can close and the conversation shows it), then loads and converts the photos in `sources`
    /// order (the upload order) and starts the upload, all under a UIKit background-task assertion
    /// so locking the phone right after Send still reaches the upload (which holds its own).
    /// Throws, without registering anything, only for what can be checked up front (not paired).
    /// A repeated call with the same `clientTaskId` (double tap) does nothing.
    func submitNewQuestion(clientTaskId: String, conversationId: String, sources: [PhotoSource]) throws {
        guard book[clientTaskId] == nil else { return }
        guard client() != nil else { throw APIError.notConfigured }
        guard !sources.isEmpty else { throw APIError.http(status: 400, code: "empty_request", message: "Add a photo or a question.") }
        let record = SubmissionRecord(clientTaskId: clientTaskId, conversationId: conversationId, text: nil,
                                      imageCount: sources.count, createdAt: Date(), phase: .preparing, contentType: "")
        mutateBook { $0.register(record) }

        let limits = self.limits
        let delay = DebugHooks.prepareDelay
        let assertion = BackgroundAssertion(name: "Prepare \(clientTaskId)")
        preparations[clientTaskId] = Task { [weak self] in
            defer { assertion.end() }
            do {
                let jpegs = try await Self.prepare(sources, limits: limits, debugDelay: delay)
                try self?.finishPreparing(clientTaskId, images: jpegs)
            } catch is CancellationError {
                // Discarded while preparing: the record is already gone.
            } catch {
                let message = (error as? PreparationError)?.message
                    ?? APIError.from(error).errorDescription ?? "The photos could not be prepared."
                self?.preparationFailed(clientTaskId, message: message)
            }
            self?.preparations[clientTaskId] = nil
        }
    }

    /// Loads and converts the photos one by one, in order. Runs off the main actor except for
    /// the loads themselves.
    private nonisolated static func prepare(_ sources: [PhotoSource], limits: Limits,
                                            debugDelay: TimeInterval) async throws -> [Data] {
        if debugDelay > 0 { try await Task.sleep(for: .seconds(debugDelay)) }
        var out: [Data] = []
        for (i, load) in sources.enumerated() {
            try Task.checkCancellation()
            let raw: Data
            do { raw = try await load() } catch {
                if error is CancellationError { throw error }
                throw PreparationError(message: "Photo \(i + 1) could not be loaded. Send the photos again.")
            }
            do {
                out.append(try await Task.detached(priority: .userInitiated) {
                    try ImagePrep.jpeg(from: raw, limits: limits)
                }.value)
            } catch {
                let why = (error as? LocalizedError)?.errorDescription ?? "It could not be converted."
                throw PreparationError(message: "Photo \(i + 1): \(why)")
            }
        }
        return out
    }

    private func finishPreparing(_ clientTaskId: String, images: [Data]) throws {
        // Discarded meanwhile, or already marked not sent: drop the work.
        guard let r = book[clientTaskId], r.phase == .preparing else { return }
        guard let client = client() else { throw APIError.notConfigured }
        let bodyURL: URL, contentType: String
        do {
            (bodyURL, contentType) = try writeUpload(clientTaskId: clientTaskId, conversationId: r.conversationId,
                                                     text: r.text, images: images)
        } catch {
            removeLocalFiles(clientTaskId)
            throw error
        }
        var updated: SubmissionRecord?
        mutateBook { updated = $0.finishPreparing(clientTaskId, imageCount: images.count, contentType: contentType) }
        guard let u = updated else { removeLocalFiles(clientTaskId); return }
        startUpload(u, bodyURL: bodyURL, client: client)
    }

    private func preparationFailed(_ clientTaskId: String, message: String) {
        mutateBook { $0.markNotSent(clientTaskId, message: message, retryable: false) }
    }

    /// Whether Retry can work: it re-sends the prepared body, which a submission whose preparation
    /// never finished does not have.
    func canRetryUpload(_ clientTaskId: String) -> Bool {
        FileManager.default.fileExists(atPath: bodyURL(clientTaskId).path)
    }

    /// Retries an upload that never reached the Mac: same clientTaskId and same body file.
    func retryUpload(_ clientTaskId: String) {
        // Still preparing: the preparation itself starts the upload.
        guard book[clientTaskId]?.phase != .preparing else { return }
        guard let client = client() else { lastError = APIError.notConfigured.errorDescription; return }
        let bodyURL = bodyURL(clientTaskId)
        guard FileManager.default.fileExists(atPath: bodyURL.path) else {
            mutateBook { $0.markNotSent(clientTaskId, message: "The prepared upload is gone. Send the photos again.", retryable: false) }
            return
        }
        var updated: SubmissionRecord?
        mutateBook { updated = $0.beginRetry(clientTaskId) }
        guard let r = updated else { return }
        startUpload(r, bodyURL: bodyURL, client: client)
    }

    /// Retries a task the Mac reported as failed. That task id is final, so this is a new
    /// submission (new client_task_id) in the same conversation with the local photo copies.
    func retryFailedTask(_ task: WispTask) throws {
        let original = book[task.clientTaskId ?? ""] ?? book.record(taskId: task.taskId)
        let images = original.map { localImages($0.clientTaskId) } ?? []
        let text = original?.text ?? task.request?.text
        try submit(clientTaskId: UUID().uuidString.lowercased(), conversationId: task.conversationId, text: text, images: images)
    }

    func localImageURLs(_ clientTaskId: String) -> [URL] {
        let dir = photosDir.appendingPathComponent(clientTaskId, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func localImages(_ clientTaskId: String) -> [Data] {
        localImageURLs(clientTaskId).compactMap { try? Data(contentsOf: $0) }
    }

    /// Drops a submission that never reached the Mac, with its body and local photo copies.
    func discard(_ clientTaskId: String) {
        preparations.removeValue(forKey: clientTaskId)?.cancel()
        uploads.cancel(clientTaskId)
        mutateBook { $0.remove(clientTaskId) }
        removeLocalFiles(clientTaskId)
    }

    private func removeLocalFiles(_ clientTaskId: String) {
        try? FileManager.default.removeItem(at: bodyURL(clientTaskId))
        try? FileManager.default.removeItem(at: photosDir.appendingPathComponent(clientTaskId, isDirectory: true))
    }

    // MARK: Upload outcomes (from UploadCoordinator, whichever path answered first)

    private func uploadAccepted(clientTaskId: String, task: WispTask) {
        mutateBook { $0.markAccepted(clientTaskId, taskId: task.taskId) }
        try? FileManager.default.removeItem(at: bodyURL(clientTaskId))
        received(task)
    }

    private func uploadFailed(clientTaskId: String, error: APIError) {
        let retryable = error.isTransient
        mutateBook { $0.markNotSent(clientTaskId, message: error.errorDescription ?? "Upload failed.", retryable: retryable) }
    }

    /// Any fresh copy of a task (wait reply, feed, upload reply).
    func received(_ task: WispTask) {
        store.upsert(task)
        if let cid = task.clientTaskId, book[cid] != nil, book[cid]?.taskId == nil {
            mutateBook { $0.markAccepted(cid, taskId: task.taskId) }
        }
        guard let current = store.task(task.taskId) else { return }
        if current.status.isTerminal {
            handleTerminal(current)
        } else if book.isMine(current), let client = client() {
            // Kept armed in the foreground too: it is what delivers the answer once the phone is
            // locked. The foreground poll below keeps the screen current meanwhile.
            BackgroundTransfer.shared.wait(taskId: current.taskId, client: client)
            ensurePolling()
        }
    }

    /// Notify once, push to the watch, fetch assets (which are forwarded as they land).
    func handleTerminal(_ task: WispTask) {
        Notifier.notifyIfNeeded(task, isMine: book.isMine(task), guard: notifyGuard)
        PhoneWatchLink.shared.forward(task: task)
        if task.status == .completed, let client = client() {
            for asset in task.assets {
                if store.assets.has(asset.id) {
                    PhoneWatchLink.shared.forward(assetId: asset.id)
                } else {
                    BackgroundTransfer.shared.downloadAsset(asset, client: client)
                }
            }
        }
    }

    func assetDownloaded(_ assetId: String) {
        PhoneWatchLink.shared.forward(assetId: assetId)
        loader.objectWillChange.send()
    }

    // MARK: Foreground reconcile

    /// Every foreground: refresh status, resume uploads, re-arm waits, reconcile from the feed.
    func reconcile(full: Bool = false) async {
        guard !DemoMode.isOn else { return }
        guard let client = client() else { return }
        PhoneWatchLink.shared.noteHistoryMark(store.collection.historyMark)
        PhoneWatchLink.shared.pushCredentials()
        // Resume uploads that never got an answer (relaunch after a kill, network loss), directly,
        // even when the background session still holds one: the system may be holding it back.
        // The Mac deduplicates by client_task_id, and whichever answers first wins.
        for r in book.pendingUploads where !uploads.isUploadingDirectly(r.clientTaskId) {
            retryUpload(r.clientTaskId)
        }
        for r in book.all {
            if case .notSent(_, true) = r.phase, r.attempts < 6 { retryUpload(r.clientTaskId) }
        }
        do {
            let report = try await syncer.sync(full: full)
            lastError = nil
            for id in report.changed { if let t = store.task(id) { received(t) } }
        } catch {
            lastError = APIError.from(error).errorDescription
        }
        // Re-arm waits for my unfinished tasks.
        for t in store.collection.all where !t.status.isTerminal && book.isMine(t) {
            BackgroundTransfer.shared.wait(taskId: t.taskId, client: client)
        }
        if let s = try? await client.status() { setStatus(s) }
    }

    // MARK: Foreground status

    static let pollWaitSeconds = 25

    /// The scene phase once it has been reported; before that (the first `.active` can come before
    /// `onChange(of: scenePhase)` observes), the application state.
    private var sceneActive: Bool?
    var isForeground: Bool { sceneActive ?? (UIApplication.shared.applicationState == .active) }
    private var poller: Task<Void, Never>?
    private var pollerId = 0

    /// Unsent uploads and my unfinished tasks: what the foreground poll keeps current.
    var hasUnfinishedWork: Bool {
        book.all.contains { r in
            switch r.phase {
            case .preparing, .uploading: return true
            case .accepted, .notSent: return false
            }
        } || store.collection.all.contains { !$0.status.isTerminal && book.isMine($0) }
    }

    func enterForeground() {
        sceneActive = true
        ensurePolling()
    }

    func leaveForeground() {
        sceneActive = false
        poller?.cancel()
        poller = nil
    }

    /// While the app is in the foreground and something of mine is unfinished, long-polls the feed
    /// over the ordinary session, so status never depends on the background session's scheduling.
    /// Stops by itself when nothing is left, and when the app leaves the foreground.
    func ensurePolling() {
        guard isForeground, poller == nil, !DemoMode.isOn, client() != nil, hasUnfinishedWork else { return }
        pollerId += 1
        let id = pollerId
        poller = Task { [weak self] in
            await self?.pollWhileUnfinished()
            if self?.pollerId == id { self?.poller = nil }
        }
    }

    private func pollWhileUnfinished() async {
        var failures = 0
        while !Task.isCancelled, isForeground, hasUnfinishedWork, let client = client() {
            do {
                let since = store.collection.cursor
                let page = try await client.feed(since: since, wait: Self.pollWaitSeconds)
                try Task.checkCancellation()
                var changed = zip(store.apply(feed: page, since: since), page.tasks)
                    .filter { $0.0 == .inserted || $0.0 == .updated }.map(\.1.taskId)
                if !page.tasks.isEmpty {
                    // Further pages, answer PNGs and the phone's ack, all over the ordinary session
                    // (also when the background wait stored this change first).
                    let report = try await syncer.sync()
                    changed += report.changed.filter { !changed.contains($0) }
                }
                for id in changed { if let t = store.task(id) { received(t) } }
                failures = 0
            } catch {
                if Task.isCancelled || error is CancellationError { return }
                failures += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(failures, 5))))
            }
        }
    }

    /// BGAppRefreshTask: a weak extra. Same reconcile, bounded in time by the system.
    func backgroundRefresh() async {
        guard let client = client() else { return }
        if let report = try? await syncer.sync() {
            for id in report.changed { if let t = store.task(id) { received(t) } }
        }
        _ = client
    }

    func setStatus(_ s: ServerStatus) {
        serverStatus = s
        if let data = try? WispJSON.encoder.encode(s) { UserDefaults.standard.set(data, forKey: "wisp.lastStatus") }
        // A clear made on another phone while this one was away.
        store.applyHistoryMark(s.historyMark)
    }

    // MARK: Clear History

    /// Clear History is offered only with a Mac (not in demo mode).
    var canOfferClearHistory: Bool { !DemoMode.isOn }

    /// A submission still preparing or uploading may yet become a task on the Mac: wait for it.
    var clearHistoryBlockedBySubmission: Bool { book.hasSubmissionInFlight }

    /// Deletes every question and answer on the Mac, then on this phone and its watch. Other devices
    /// with the same pairing key purge when they next see the new history mark. Nothing local is
    /// touched unless the Mac confirmed the clear; a busy Mac throws `APIError` `history_busy`.
    func clearHistory() async throws {
        guard !DemoMode.isOn, let client = client() else { throw APIError.notConfigured }
        guard !book.hasSubmissionInFlight else {
            throw APIError.http(status: 409, code: "submission_in_flight",
                                message: "Wait until the question you sent has finished uploading.")
        }
        let mark = try await client.clearHistory()
        wipeAfterClear(mark: mark)
    }

    /// The Mac confirmed the clear: wipe this phone and tell the watch.
    func wipeAfterClear(mark: Int) {
        let kept = Set(book.all.filter { $0.phase == .preparing || $0.phase == .uploading }.map(\.clientTaskId))
        for r in book.all where !kept.contains(r.clientTaskId) {
            preparations.removeValue(forKey: r.clientTaskId)?.cancel()
            uploads.cancel(r.clientTaskId)
        }
        BackgroundTransfer.shared.cancelAll(keepingUploads: kept)
        // Tasks and assets (runs `historyPurged` when the mark is new to this phone).
        store.applyHistoryMark(mark)
        var b = book
        LocalHistoryWipe.wipeSubmissions(book: &b, photosDir: photosDir, uploadsDir: uploadsDir, notifyGuard: notifyGuard)
        book = b
        saveBook()
        let center = UNUserNotificationCenter.current()
        center.removeAllDeliveredNotifications()
        center.removeAllPendingNotificationRequests()
        loader.resetFailures()
        lastError = nil
        PhoneWatchLink.shared.pushHistoryMark(store.collection.historyMark)
        Navigation.shared.composing = false
        Navigation.shared.path = []
    }

    /// A newer history mark removed tasks: from this phone's own clear, or a clear made on another
    /// phone seen in the feed or status. Drops what belonged to them and passes the mark on.
    private func historyPurged(_ removed: [String], mark: Int) {
        var b = book
        if !LocalHistoryWipe.forgetAccepted(taskIds: removed, book: &b, photosDir: photosDir, uploadsDir: uploadsDir).isEmpty {
            book = b
            saveBook()
        }
        BackgroundTransfer.shared.cancelWaits(taskIds: removed)
        if !removed.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: removed)
        }
        PhoneWatchLink.shared.pushHistoryMark(mark)
        // Leave a screen whose conversation or answer is gone.
        let nav = Navigation.shared
        let stale = nav.path.contains { route in
            switch route {
            case .conversation(let id): return thread(id).isEmpty
            case .answer(let id): return store.task(id) == nil
            case .settings: return false
            }
        }
        if stale { nav.path = [] }
    }

    // MARK: Settings

    func savePairing(address: String, key: String) {
        pairing.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        pairing.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        objectWillChange.send()
        PhoneWatchLink.shared.pushCredentials()
    }

    // MARK: Conversations

    struct ConversationSummary: Identifiable {
        var id: String
        var title: String
        var updatedAt: Date
        var state: DisplayState?
        var count: Int
    }

    var conversations: [ConversationSummary] {
        var byId: [String: [WispTask]] = [:]
        for t in store.collection.all { byId[t.conversationId, default: []].append(t) }
        var out: [ConversationSummary] = []
        var seen = Set<String>()
        for (cid, tasks) in byId {
            seen.insert(cid)
            let sorted = tasks.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }
            let first = sorted.first!, last = sorted.last!
            let pending = book.all.filter { $0.conversationId == cid && $0.taskId == nil }
            let title = first.answer?.title.nilIfEmpty ?? first.request?.text?.nilIfEmpty ?? "Photo question"
            out.append(ConversationSummary(id: cid, title: title,
                                           updatedAt: max(last.finishedAt ?? last.createdAt ?? .distantPast,
                                                          pending.last?.createdAt ?? .distantPast),
                                           state: pending.last?.displayState ?? DisplayState.of(last),
                                           count: tasks.count + pending.count))
        }
        for r in book.all where r.taskId == nil && !seen.contains(r.conversationId) {
            seen.insert(r.conversationId)
            out.append(ConversationSummary(id: r.conversationId, title: r.text ?? "Photo question",
                                           updatedAt: r.createdAt, state: r.displayState, count: 1))
        }
        return out.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Rows of one conversation in order: accepted tasks plus local submissions not accepted yet.
    enum ThreadEntry: Identifiable {
        case task(WispTask, SubmissionRecord?)
        case pending(SubmissionRecord)
        var id: String {
            switch self {
            case .task(let t, _): return t.taskId
            case .pending(let r): return r.clientTaskId
            }
        }
        var date: Date {
            switch self {
            case .task(let t, let r): return t.createdAt ?? r?.createdAt ?? .distantPast
            case .pending(let r): return r.createdAt
            }
        }
    }

    func thread(_ conversationId: String) -> [ThreadEntry] {
        var entries: [ThreadEntry] = store.collection.conversation(conversationId).map { t in
            .task(t, book[t.clientTaskId ?? ""] ?? book.record(taskId: t.taskId))
        }
        for r in book.all where r.conversationId == conversationId && r.taskId == nil {
            entries.append(.pending(r))
        }
        return entries.sorted { $0.date < $1.date }
    }
}

struct PreparationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// A UIKit background-task assertion: lets work started in the foreground finish after the app
/// is sent to the background or the phone is locked. Ends exactly once, either by `end()` or when
/// the system's time runs out (the work then simply continues the next time the app runs).
@MainActor
final class BackgroundAssertion {
    private var id: UIBackgroundTaskIdentifier = .invalid

    /// `onExpire` runs just before the assertion ends because the time ran out, not after `end()`.
    init(name: String, onExpire: (@MainActor () -> Void)? = nil) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [self] in
            MainActor.assumeIsolated {
                if self.isActive { onExpire?() }
                self.end()
            }
        }
    }

    /// False when the system refused the assertion (no background time left) or it has ended.
    var isActive: Bool { id != .invalid }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The direct upload: an ordinary (non-background) URLSession, so the request goes out now while
/// the app runs instead of whenever the system schedules a background transfer.
enum DirectUpload {
    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 300
        c.waitsForConnectivity = false // fail fast; the background session is the one that waits
        c.allowsCellularAccess = true
        c.allowsExpensiveNetworkAccess = true
        c.allowsConstrainedNetworkAccess = true // Low Data Mode must not block a question
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// Returns the body of a 2xx reply; throws `APIError.http` for an HTTP error and the URL error
    /// itself otherwise (so `UploadCoordinator.classify` sees its code).
    static func send(_ request: URLRequest, bodyURL: URL) async throws -> Data {
        let (data, response) = try await session.upload(for: request, fromFile: bodyURL)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else { throw APIError.from(status: http.statusCode, data: data) }
        return data
    }
}
