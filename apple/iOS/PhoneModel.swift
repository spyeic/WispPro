import Foundation
import SwiftUI
import UIKit

/// The phone's state and the submit / recover / notify / forward logic.
@MainActor
final class PhoneModel: ObservableObject {
    static let shared = PhoneModel()

    let pairing = PairingStore.shared
    let store: TaskStore
    let loader: AssetImageLoader
    private(set) var syncer: FeedSyncer!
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
        syncer = FeedSyncer(store: store, device: .phone) { [weak self] in self?.client() }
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

        // Keep local copies for the thread view and for re-uploading after `attachments_expired`.
        let dir = photosDir.appendingPathComponent(clientTaskId, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, data) in images.enumerated() {
            try data.write(to: dir.appendingPathComponent(String(format: "%02d.jpg", i + 1)), options: .atomic)
        }

        let form = MultipartForm.submission(clientTaskId: clientTaskId, conversationId: convo, text: note,
                                            images: images.map { ($0, "image/jpeg") })
        let bodyURL = uploadsDir.appendingPathComponent(clientTaskId + ".body")
        try form.encoded().write(to: bodyURL, options: .atomic)

        let record = SubmissionRecord(clientTaskId: clientTaskId, conversationId: convo, text: note,
                                      imageCount: images.count, createdAt: Date(), phase: .uploading,
                                      contentType: form.contentType, attempts: 1, lastAttemptAt: Date())
        mutateBook { $0.register(record) }
        BackgroundTransfer.shared.upload(record: record, bodyURL: bodyURL, client: client)
    }

    /// Retries an upload that never reached the Mac: same clientTaskId and same body file.
    func retryUpload(_ clientTaskId: String) {
        guard let client = client() else { lastError = APIError.notConfigured.errorDescription; return }
        let bodyURL = uploadsDir.appendingPathComponent(clientTaskId + ".body")
        guard FileManager.default.fileExists(atPath: bodyURL.path) else {
            mutateBook { $0.markNotSent(clientTaskId, message: "The prepared upload is gone. Send the photos again.", retryable: false) }
            return
        }
        var updated: SubmissionRecord?
        mutateBook { updated = $0.beginRetry(clientTaskId) }
        guard let r = updated else { return }
        BackgroundTransfer.shared.upload(record: r, bodyURL: bodyURL, client: client)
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

    func discard(_ clientTaskId: String) {
        mutateBook { $0.remove(clientTaskId) }
        try? FileManager.default.removeItem(at: uploadsDir.appendingPathComponent(clientTaskId + ".body"))
    }

    // MARK: Background transfer callbacks

    func uploadAccepted(clientTaskId: String, task: WispTask) {
        mutateBook { $0.markAccepted(clientTaskId, taskId: task.taskId) }
        try? FileManager.default.removeItem(at: uploadsDir.appendingPathComponent(clientTaskId + ".body"))
        received(task)
    }

    func uploadFailed(clientTaskId: String, error: APIError) {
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
            BackgroundTransfer.shared.wait(taskId: current.taskId, client: client)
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
        PhoneWatchLink.shared.pushCredentials()
        // Resume uploads that never got an answer (relaunch after a kill, network loss).
        let active = await BackgroundTransfer.shared.activeDescriptions()
        for r in book.pendingUploads where !active.contains(BackgroundTransfer.uploadDescription(r.clientTaskId)) {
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

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
