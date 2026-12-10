import Foundation

enum APIError: Error, LocalizedError, Equatable {
    case notConfigured
    case badURL(String)
    case http(status: Int, code: String, message: String)
    case transport(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Not paired with a Mac yet."
        case .badURL(let s): return "The Mac address \"\(s)\" is not valid."
        case .http(let status, let code, let message):
            if code == "unauthorized" { return "The pairing key was rejected (401)." }
            return message.isEmpty ? "The Mac answered \(status) \(code)." : message
        case .transport(let m): return m
        case .decoding(let m): return "Unexpected reply from the Mac: \(m)"
        }
    }

    var code: String? {
        if case .http(_, let code, _) = self { return code }
        return nil
    }

    /// Whether sending the same request again later can succeed.
    var isTransient: Bool {
        switch self {
        case .transport: return true
        case .http(let status, _, _): return status >= 500 || status == 429 || status == 408
        default: return false
        }
    }

    static func from(status: Int, data: Data) -> APIError {
        if let env = try? WispJSON.decoder.decode(ErrorEnvelope.self, from: data) {
            return .http(status: status, code: env.error.code, message: env.error.message)
        }
        return .http(status: status, code: "http_\(status)", message: "")
    }

    static func from(_ error: Error) -> APIError {
        if let e = error as? APIError { return e }
        if let u = error as? URLError {
            switch u.code {
            case .timedOut: return .transport("The Mac did not answer in time.")
            case .notConnectedToInternet, .networkConnectionLost:
                return .transport("No network connection.")
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return .transport("Cannot reach the Mac. Is the Wisp service running and on the same network?")
            case .appTransportSecurityRequiresSecureConnection:
                return .transport("App Transport Security blocked the HTTP connection.")
            default: return .transport(u.localizedDescription)
            }
        }
        if error is DecodingError { return .decoding(String(describing: error)) }
        return .transport(error.localizedDescription)
    }
}

/// The Mac address and pairing key. The key lives in the Keychain.
struct PairingConfig: Equatable, Codable {
    var baseURL: URL
    var pairingKey: String

    static let defaultPort = 8787

    /// Accepts "192.168.1.20", "192.168.1.20:8787", "macbook.local", "http://host:port/".
    static func normalize(_ input: String) -> URL? {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        guard var comps = URLComponents(string: s), let host = comps.host, !host.isEmpty,
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        comps.scheme = scheme
        if comps.port == nil && scheme == "http" { comps.port = defaultPort }
        comps.path = ""
        comps.query = nil
        comps.fragment = nil
        return comps.url
    }
}

/// Thin async client for the v1 API. Used by both apps for foreground calls.
/// The phone uploads with its own `DirectUpload` session (falling back to `BackgroundTransfer`),
/// and arms its lock-safe wait requests through `BackgroundTransfer`, using the builders below.
final class APIClient {
    let config: PairingConfig
    let session: URLSession

    init(config: PairingConfig, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let c = URLSessionConfiguration.default
            c.timeoutIntervalForRequest = 30
            c.waitsForConnectivity = false
            // Defaults, stated: Low Data Mode or an expensive network must not refuse the phone's
            // foreground calls (status long poll, answer PNGs).
            c.allowsExpensiveNetworkAccess = true
            c.allowsConstrainedNetworkAccess = true
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: c)
        }
    }

    // MARK: Request builders

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: config.baseURL, resolvingAgainstBaseURL: false)!
        comps.path = path
        comps.queryItems = query.isEmpty ? nil : query
        return comps.url!
    }

    func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET",
                 timeout: TimeInterval = 30) -> URLRequest {
        var r = URLRequest(url: url(path, query: query))
        r.httpMethod = method
        r.timeoutInterval = timeout
        r.setValue("Bearer \(config.pairingKey)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }

    func createTaskRequest(form: MultipartForm) -> URLRequest {
        var r = request("/v1/tasks", method: "POST", timeout: 120)
        r.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        return r
    }

    func waitRequest(taskId: String, wait: Int) -> URLRequest {
        request("/v1/tasks/\(taskId)", query: [URLQueryItem(name: "wait", value: String(wait))],
                timeout: TimeInterval(wait + 60))
    }

    // MARK: Calls

    func send(_ r: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: r)
            guard let http = response as? HTTPURLResponse else { throw APIError.transport("No HTTP response") }
            guard (200..<300).contains(http.statusCode) else { throw APIError.from(status: http.statusCode, data: data) }
            return data
        } catch {
            throw APIError.from(error)
        }
    }

    func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try WispJSON.decoder.decode(type, from: data) } catch { throw APIError.from(error) }
    }

    func health() async throws -> HealthResponse {
        var r = request("/v1/health", timeout: 8)
        r.setValue(nil, forHTTPHeaderField: "Authorization")
        return try decode(HealthResponse.self, try await send(r))
    }

    func status() async throws -> ServerStatus {
        try decode(ServerStatus.self, try await send(request("/v1/status", timeout: 10)))
    }

    func feed(since: Int, limit: Int = 50, wait: Int = 0) async throws -> FeedResponse {
        var q = [URLQueryItem(name: "since", value: String(since)), URLQueryItem(name: "limit", value: String(limit))]
        if wait > 0 { q.append(URLQueryItem(name: "wait", value: String(wait))) }
        return try decode(FeedResponse.self, try await send(request("/v1/feed", query: q, timeout: TimeInterval(wait + 30))))
    }

    func task(_ id: String, wait: Int = 0) async throws -> WispTask {
        let r = wait > 0 ? waitRequest(taskId: id, wait: wait) : request("/v1/tasks/\(id)")
        return try decode(TaskEnvelope.self, try await send(r)).task
    }

    func ack(_ id: String, device: String) async throws -> WispTask {
        var r = request("/v1/tasks/\(id)/ack", method: "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["device": device])
        return try decode(TaskEnvelope.self, try await send(r)).task
    }

    func asset(_ asset: Asset) async throws -> Data {
        try await send(request(asset.path, timeout: 60))
    }

    func conversation(_ id: String) async throws -> Conversation {
        try decode(ConversationEnvelope.self, try await send(request("/v1/conversations/\(id)"))).conversation
    }

    /// Clears all history on the Mac (every device with this pairing key purges on the new mark).
    /// Returns the new history mark. A busy Mac answers 409 `history_busy`.
    func clearHistory() async throws -> Int {
        let r = request("/v1/history/clear", method: "POST", timeout: 30)
        return try decode(ClearHistoryResponse.self, try await send(r)).historyMark
    }

    /// Foreground fallback used by tests and when no background session is available.
    func createTask(form: MultipartForm) async throws -> WispTask {
        var r = createTaskRequest(form: form)
        r.httpBody = form.encoded()
        return try decode(TaskEnvelope.self, try await send(r)).task
    }
}
