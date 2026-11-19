import Foundation
import XCTest

/// The contract's example task (shared/contract.md), with every Answer field populated.
enum ContractSample {
    static let asset = #"{"id": "9f2c01", "url": "/v1/assets/9f2c01", "width": 96.0, "height": 31.5, "scale": 3, "baseline": 9.0, "template": true, "bytes": 2143}"#
    static let figureAsset = #"{"id": "ab12cd", "url": "/v1/assets/ab12cd", "width": 300.0, "height": 200.0, "scale": 2, "baseline": 0, "template": false, "bytes": 30000}"#

    static func task(id: String = "11111111-1111-1111-1111-111111111111", seq: Int = 57, status: String = "completed",
                     created: String = "2026-11-19T12:00:00Z", watchReceived: String? = nil,
                     clientTaskId: String = "22222222-2222-2222-2222-222222222222",
                     conversationId: String = "33333333-3333-3333-3333-333333333333",
                     extraTaskField: String = "") -> String {
        let answer = status == "completed" ? """
        {
          "schema_version": 1, "language": "en", "title": "1: x = 5 · 2: B", "notice": null,
          "model": "gpt-5.5", "inference_mode": "codex_chatgpt",
          "items": [
            {"label": "1",
             "conclusion": [{"type": "math", "latex": "x = \\\\frac{5}{2}", "plain": "x = 5/2", "asset": \(asset)}],
             "blocks": [
               {"type": "paragraph", "step": 1, "inlines": [
                 {"type": "text", "text": "Subtract 3 from both sides: "},
                 {"type": "math", "latex": "2x = 5", "plain": "2x = 5", "asset": \(asset)}]},
               {"type": "math", "latex": "x = \\\\frac{-b \\\\pm \\\\sqrt{b^2-4ac}}{2a}", "plain": "x = (-b ± sqrt(b^2 - 4ac)) / (2a)", "asset": null},
               {"type": "code", "language": "python", "code": "def f(n):\\n    return n * 2\\n"},
               {"type": "figure", "asset": \(figureAsset), "caption": "Demand and supply cross at Q = 40.", "alt": "Line chart."}
             ]}
          ]
        }
        """ : "null"
        let error = status == "failed" ? #"{"code": "cli_timeout", "message": "The solver did not finish within 300 s.", "retryable": true}"# : "null"
        let watch = watchReceived.map { "\"\($0)\"" } ?? "null"
        return """
        {"task_id": "\(id)", "client_task_id": "\(clientTaskId)", "conversation_id": "\(conversationId)",
         "seq": \(seq), "status": "\(status)", \(extraTaskField)
         "created_at": "\(created)", "started_at": "2026-11-19T12:00:01Z", "finished_at": \(status == "completed" || status == "failed" ? "\"2026-11-19T12:01:00Z\"" : "null"),
         "request": {"text": "Solve all.", "image_count": 3},
         "error": \(error),
         "answer": \(answer),
         "delivery": {"phone_received_at": null, "watch_received_at": \(watch)}}
        """
    }

    static func decodeTask(_ json: String) throws -> WispTask {
        try WispJSON.decoder.decode(WispTask.self, from: Data(json.utf8))
    }

    static func feed(_ tasks: [String], cursor: Int, hasMore: Bool = false) -> String {
        #"{"tasks": [\#(tasks.joined(separator: ","))], "cursor": \#(cursor), "has_more": \#(hasMore)}"#
    }
}

enum FixtureFiles {
    /// apple/Fixtures (copies of shared/fixtures) bundled into the test target.
    static var directory: URL? {
        Bundle(for: MockURLProtocol.self).url(forResource: "Fixtures", withExtension: nil)
    }
}

/// Routes requests of a test URLSession to a handler and records them.
final class MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Int, Data))?
    static var requests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset() {
        lock.withLock { requests = [] }
        handler = nil
    }

    static var paths: [String] {
        lock.withLock { requests.map { r in
            var s = r.httpMethod! + " " + r.url!.path
            if let q = r.url!.query { s += "?" + q }
            return s
        } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self.requests.append(request) }
        let (status, data) = Self.handler?(request) ?? (500, Data())
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: c)
    }
}

func tempDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("wisp-tests-" + UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
