import Foundation

/// The background URLSession that survives the phone being locked right after Send:
/// - `upload|<client_task_id>`: the multipart body, uploaded from a file.
/// - `wait|<task_id>`: a download of `GET /v1/tasks/{id}?wait=600`; when it finishes the system
///   relaunches the app in the background, which stores the result, notifies and forwards it.
/// - `asset|<asset_id>`: a PNG of a finished answer, forwarded to the watch when it lands.
/// All of this is best effort; the watch's own pull from the Mac never depends on it.
final class BackgroundTransfer: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate {
    static let shared = BackgroundTransfer()
    static let waitSeconds = 600

    static var identifier: String { (Bundle.main.bundleIdentifier ?? "dev.wisp.Wisp") + ".transfer" }

    static func uploadDescription(_ clientTaskId: String) -> String { "upload|\(clientTaskId)" }
    static func waitDescription(_ taskId: String) -> String { "wait|\(taskId)" }
    static func assetDescription(_ assetId: String) -> String { "asset|\(assetId)" }

    /// Set by the app delegate when iOS relaunches the app for this session's events.
    var backgroundCompletionHandler: (() -> Void)?

    private let lock = NSLock()
    private var responseData: [Int: Data] = [:]
    private var waitFailures: [String: Int] = [:]
    private var known = Set<String>()

    lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        // The wait request legitimately sends nothing for up to 600 s.
        c.timeoutIntervalForRequest = TimeInterval(Self.waitSeconds + 90)
        c.timeoutIntervalForResource = 24 * 3600
        c.allowsCellularAccess = true
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    /// Recreates the session at launch so pending events are delivered, and learns what is in flight.
    func resume() {
        session.getAllTasks { tasks in
            self.lock.withLock { self.known = Set(tasks.compactMap(\.taskDescription)) }
        }
    }

    func activeDescriptions() async -> Set<String> {
        let tasks = await session.allTasks
        let set = Set(tasks.filter { $0.state == .running || $0.state == .suspended }.compactMap(\.taskDescription))
        lock.withLock { known = set }
        return set
    }

    private func claim(_ description: String) -> Bool {
        lock.withLock {
            if known.contains(description) { return false }
            known.insert(description)
            return true
        }
    }

    private func release(_ description: String?) {
        guard let description else { return }
        _ = lock.withLock { known.remove(description) }
    }

    // MARK: Start

    func upload(record: SubmissionRecord, bodyURL: URL, client: APIClient) {
        let d = Self.uploadDescription(record.clientTaskId)
        guard claim(d) else { return }
        var r = client.request("/v1/tasks", method: "POST", timeout: 120)
        r.setValue(record.contentType, forHTTPHeaderField: "Content-Type")
        let t = session.uploadTask(with: r, fromFile: bodyURL)
        t.taskDescription = d
        t.resume()
    }

    func wait(taskId: String, client: APIClient) {
        let d = Self.waitDescription(taskId)
        guard claim(d) else { return }
        let t = session.downloadTask(with: client.waitRequest(taskId: taskId, wait: Self.waitSeconds))
        t.taskDescription = d
        t.resume()
    }

    func downloadAsset(_ asset: Asset, client: APIClient) {
        let d = Self.assetDescription(asset.id)
        guard claim(d) else { return }
        let t = session.downloadTask(with: client.request(asset.path, timeout: 60))
        t.taskDescription = d
        t.resume()
    }

    // MARK: Delegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { responseData[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is removed when this returns: read it now.
        let data = (try? Data(contentsOf: location)) ?? Data()
        lock.withLock { responseData[downloadTask.taskIdentifier] = data }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let data = lock.withLock { responseData.removeValue(forKey: task.taskIdentifier) } ?? Data()
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let description = task.taskDescription ?? ""
        release(task.taskDescription)
        let parts = description.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let kind = parts[0], id = parts[1]

        let apiError: APIError? = {
            if let error { return APIError.from(error) }
            if !(200..<300).contains(status) { return APIError.from(status: status, data: data) }
            return nil
        }()

        Task { @MainActor in
            let model = PhoneModel.shared
            switch kind {
            case "upload":
                if let apiError {
                    model.uploadFailed(clientTaskId: id, error: apiError)
                } else if let env = try? WispJSON.decoder.decode(TaskEnvelope.self, from: data) {
                    model.uploadAccepted(clientTaskId: id, task: env.task)
                } else {
                    model.uploadFailed(clientTaskId: id, error: .decoding("upload reply"))
                }
            case "wait":
                if apiError == nil, let env = try? WispJSON.decoder.decode(TaskEnvelope.self, from: data) {
                    self.lock.withLock { self.waitFailures[id] = 0 }
                    model.received(env.task) // re-arms itself while not terminal
                } else if apiError?.code != "not_found" && apiError?.code != "unauthorized" {
                    let n = self.lock.withLock { () -> Int in
                        self.waitFailures[id, default: 0] += 1
                        return self.waitFailures[id]!
                    }
                    // Bounded re-arm; the next foreground reconcile covers anything beyond it.
                    if n <= 5, let client = model.client() {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Double(5 * n)) {
                            self.wait(taskId: id, client: client)
                        }
                    }
                }
            case "asset":
                if apiError == nil, !data.isEmpty {
                    try? model.store.assets.write(id, data: data)
                    model.assetDownloaded(id)
                    for t in model.store.collection.all where t.status == .completed && t.assets.contains(where: { $0.id == id }) {
                        if model.store.hasAllAssets(t) { model.store.markComplete(t.taskId) }
                    }
                }
            default:
                break
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            // Give the MainActor handlers above a moment to persist before iOS suspends us.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.backgroundCompletionHandler?()
                self.backgroundCompletionHandler = nil
            }
        }
    }
}
