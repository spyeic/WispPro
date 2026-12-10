import XCTest
import ImageIO
import UniformTypeIdentifiers

final class SubmissionTests: XCTestCase {
    private func record(_ id: String = "c1") -> SubmissionRecord {
        SubmissionRecord(clientTaskId: id, conversationId: "v1", text: "Solve", imageCount: 3, createdAt: Date(),
                         phase: .uploading, contentType: "multipart/form-data; boundary=b")
    }

    func testDoubleTapRegistersOnce() {
        var book = SubmissionBook()
        XCTAssertTrue(book.register(record()).isNew)
        var again = record()
        again.text = "changed"
        let second = book.register(again)
        XCTAssertFalse(second.isNew)
        XCTAssertEqual(second.record.text, "Solve")
        XCTAssertEqual(book.all.count, 1)
    }

    func testRetryReusesClientTaskIdAndStopsOnceAccepted() {
        var book = SubmissionBook()
        book.register(record())
        book.markNotSent("c1", message: "offline", retryable: true)
        let retry = book.beginRetry("c1")
        XCTAssertEqual(retry?.clientTaskId, "c1", "the same idempotency key is sent again")
        XCTAssertEqual(retry?.attempts, 1)
        XCTAssertEqual(retry?.phase, .uploading)
        book.markAccepted("c1", taskId: "t1")
        XCTAssertNil(book.beginRetry("c1"), "never re-send once the Mac has the task")
        book.markNotSent("c1", message: "late failure", retryable: true)
        XCTAssertEqual(book["c1"]?.taskId, "t1", "a late transport error cannot un-accept")
    }

    func testPreparingRecordMovesOnToUploadingOnce() {
        var book = SubmissionBook()
        var r = record()
        r.phase = .preparing
        r.contentType = ""
        book.register(r)
        XCTAssertNil(book.beginRetry("c1"), "nothing to retry before the body exists")
        XCTAssertTrue(book.pendingUploads.isEmpty, "a preparing record is not resumed as an upload")
        let done = book.finishPreparing("c1", imageCount: 3, contentType: "multipart/form-data; boundary=b")
        XCTAssertEqual(done?.phase, .uploading)
        XCTAssertEqual(done?.contentType, "multipart/form-data; boundary=b")
        XCTAssertEqual(done?.attempts, 1)
        XCTAssertEqual(book.pendingUploads.map(\.clientTaskId), ["c1"])
        XCTAssertNil(book.finishPreparing("c1", imageCount: 3, contentType: "x"), "only a preparing record moves on")
    }

    func testPreparationFailureAndDiscard() {
        var book = SubmissionBook()
        var r = record()
        r.phase = .preparing
        book.register(r)
        book.markNotSent("c1", message: "Photo 2 could not be loaded.", retryable: false)
        XCTAssertEqual(book["c1"]?.phase, .notSent(message: "Photo 2 could not be loaded.", retryable: false))
        XCTAssertNil(book.finishPreparing("c1", imageCount: 3, contentType: "x"), "a failed preparation is never uploaded")
        // Discarded while preparing: the finished work is dropped.
        var other = record("c2")
        other.phase = .preparing
        book.register(other)
        book.remove("c2")
        XCTAssertNil(book.finishPreparing("c2", imageCount: 3, contentType: "x"))
    }

    func testLeftoverPreparingRecordBecomesNotSentOnRecovery() throws {
        var book = SubmissionBook()
        var stuck = record("c1")
        stuck.phase = .preparing
        book.register(stuck)
        book.register(record("c2")) // uploading: left to the background session
        var accepted = record("c3")
        accepted.phase = .accepted(taskId: "t3")
        book.register(accepted)
        // Persisted and reloaded, as after the app was killed during preparation.
        var reloaded = try WispJSON.decoder.decode(SubmissionBook.self, from: WispJSON.encoder.encode(book))
        XCTAssertEqual(reloaded["c1"]?.phase, .preparing)
        XCTAssertEqual(reloaded.recoverInterruptedPreparations(message: "Send them again."), ["c1"])
        XCTAssertEqual(reloaded["c1"]?.phase, .notSent(message: "Send them again.", retryable: false))
        XCTAssertEqual(reloaded["c1"]?.displayState, .uploadFailed(message: "Send them again."))
        XCTAssertEqual(reloaded["c2"]?.phase, .uploading)
        XCTAssertEqual(reloaded["c3"]?.phase, .accepted(taskId: "t3"))
        XCTAssertTrue(reloaded.recoverInterruptedPreparations(message: "x").isEmpty, "nothing left to recover")
    }

    func testPreparingPhaseRoundTripsAndOldRecordsStillDecode() throws {
        var r = record()
        r.phase = .preparing
        var book = SubmissionBook()
        book.register(r)
        let back = try WispJSON.decoder.decode(SubmissionBook.self, from: WispJSON.encoder.encode(book))
        XCTAssertEqual(back["c1"]?.phase, .preparing)
        // A book written by the previous build (no preparing phase), byte for byte.
        let old = #"""
        {"records":{"a":{"attempts":1,"client_task_id":"a","content_type":"multipart/form-data; boundary=x","conversation_id":"v","created_at":"2026-12-01T10:00:00Z","image_count":2,"last_attempt_at":"2026-12-01T10:00:00Z","phase":{"uploading":{}}},"b":{"attempts":2,"client_task_id":"b","content_type":"m","conversation_id":"v","created_at":"2026-12-01T10:01:00Z","image_count":1,"phase":{"not_sent":{"message":"offline","retryable":true}},"text":"Solve"},"c":{"attempts":1,"client_task_id":"c","content_type":"m","conversation_id":"w","created_at":"2026-12-01T10:02:00Z","image_count":0,"phase":{"accepted":{"task_id":"t1"}},"text":"Explain"}}}
        """#
        let decoded = try WispJSON.decoder.decode(SubmissionBook.self, from: Data(old.utf8))
        XCTAssertEqual(decoded["a"]?.phase, .uploading)
        XCTAssertEqual(decoded["b"]?.phase, .notSent(message: "offline", retryable: true))
        XCTAssertEqual(decoded["c"]?.phase, .accepted(taskId: "t1"))
        XCTAssertEqual(decoded.all.map(\.clientTaskId), ["a", "b", "c"])
    }

    func testRetriedUploadSendsIdenticalBody() async throws {
        // Two attempts of one submission: the Mac sees the same client_task_id and answers 201 then 200.
        let dir = tempDir()
        let body = MultipartForm.submission(clientTaskId: "c1", conversationId: "v1", text: "Solve all.",
                                            images: [(Data([1]), "image/jpeg")], boundary: "B")
        let url = dir.appendingPathComponent("c1.body")
        try body.encoded().write(to: url)
        var seen: [String: String] = [:]
        MockURLProtocol.reset()
        MockURLProtocol.handler = { req in
            let data = req.httpBody ?? Self.readStream(req.httpBodyStream)
            let s = String(decoding: data, as: UTF8.self)
            let cid = s.components(separatedBy: "name=\"client_task_id\"\r\n\r\n")[1].components(separatedBy: "\r\n")[0]
            let isNew = seen[cid] == nil
            seen[cid] = "t1"
            return (isNew ? 201 : 200, Data(#"{"task": \#(ContractSample.task(id: "t1", seq: 1, status: "queued", clientTaskId: cid))}"#.utf8))
        }
        let client = APIClient(config: PairingConfig(baseURL: URL(string: "http://mac:8787")!, pairingKey: "k"),
                               session: MockURLProtocol.session())
        let first = try await client.createTask(form: body)
        let second = try await client.createTask(form: body)
        XCTAssertEqual(first.taskId, second.taskId)
        XCTAssertEqual(seen.count, 1)
        let auth = MockURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization")
        XCTAssertEqual(auth, "Bearer k")
    }

    static func readStream(_ s: InputStream?) -> Data {
        guard let s else { return Data() }
        s.open(); defer { s.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while s.hasBytesAvailable {
            let n = s.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    func testMultipartKeepsImageOrder() throws {
        let images: [(data: Data, mimeType: String)] = [
            (Data("THIRD-PAGE".utf8), "image/jpeg"),
            (Data("FIRST-PAGE".utf8), "image/jpeg"),
            (Data("CHART".utf8), "image/png"),
        ]
        let form = MultipartForm.submission(clientTaskId: "c1", conversationId: "v1", text: "  Solve all. ", images: images,
                                            boundary: "BOUNDARY")
        let body = String(decoding: form.encoded(), as: UTF8.self)
        XCTAssertEqual(form.contentType, "multipart/form-data; boundary=BOUNDARY")
        let parts = body.components(separatedBy: "--BOUNDARY").dropFirst().dropLast()
        XCTAssertEqual(parts.count, 6)
        let names = parts.map { p -> String in
            let r = p.range(of: "name=\"")!
            return String(p[r.upperBound...].prefix { $0 != "\"" })
        }
        XCTAssertEqual(names, ["client_task_id", "conversation_id", "text", "images", "images", "images"])
        let imageParts = parts.filter { $0.contains("name=\"images\"") }
        XCTAssertTrue(imageParts[0].contains("THIRD-PAGE") && imageParts[0].contains("image-01.jpg"))
        XCTAssertTrue(imageParts[1].contains("FIRST-PAGE") && imageParts[1].contains("image-02.jpg"))
        XCTAssertTrue(imageParts[2].contains("CHART") && imageParts[2].contains("image-03.png")
                      && imageParts[2].contains("Content-Type: image/png"))
        XCTAssertTrue(body.hasSuffix("--BOUNDARY--\r\n"))
    }

    func testTextOnlyFollowUpHasNoImageParts() {
        let form = MultipartForm.submission(clientTaskId: "c2", conversationId: "v1", text: "Explain step 2.", images: [])
        XCTAssertEqual(form.parts.map(\.name), ["client_task_id", "conversation_id", "text"])
        XCTAssertEqual(String(decoding: form.parts[2].data, as: UTF8.self), "Explain step 2.")
    }

    func testImagePrepConvertsAndRespectsLimits() throws {
        // A 4000x3000 PNG must become an upright JPEG within both the pixel and byte budget.
        let w = 4000, h = 3000
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 100, y: 100, width: 800, height: 400))
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let limits = Limits(maxImages: 8, maxImageBytes: 400_000, maxImagePixels: 2_000_000, maxTextChars: 4000, taskTimeoutSeconds: nil)
        let jpeg = try ImagePrep.jpeg(from: out as Data, limits: limits)
        XCTAssertLessThanOrEqual(jpeg.count, 400_000)
        let size = try XCTUnwrap(ImagePrep.pixelSize(of: jpeg))
        XCTAssertLessThanOrEqual(Int(size.width * size.height), 2_000_000)
        XCTAssertEqual(size.width / size.height, 4.0 / 3.0, accuracy: 0.01, "aspect preserved")
        let src = CGImageSourceCreateWithData(jpeg as CFData, nil)!
        XCTAssertEqual(CGImageSourceGetType(src) as String?, UTType.jpeg.identifier)
    }
}

/// A direct upload the test answers by hand.
private final class DirectGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Data, Error>] = []
    private var cancelledFlags: [Bool] = []

    var calls: Int { lock.withLock { waiting.count } }
    func wasCancelled(_ i: Int) -> Bool { lock.withLock { cancelledFlags[i] } }

    func send() async throws -> Data {
        let index = lock.withLock { () -> Int in cancelledFlags.append(false); return cancelledFlags.count - 1 }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in lock.withLock { waiting.append(c) } }
        } onCancel: {
            lock.withLock { cancelledFlags[index] = true }
        }
    }

    /// Answers call `i` (the test always answers every call, also cancelled ones, as a late reply).
    func answer(_ i: Int, _ result: Result<Data, Error>) {
        let c = lock.withLock { waiting[i] }
        c.resume(with: result)
    }
}

@MainActor
final class UploadCoordinatorTests: XCTestCase {
    private var gate = DirectGate()
    private var started: [String] = []
    private var cancelledBackground: [String] = []
    private var expire: (@MainActor () -> Void)?
    private var assertionsBegun = 0
    private var assertionsEnded = 0
    private var refuseAssertion = false
    private var book = SubmissionBook()
    private var accepted: [String] = []
    private var failed: [APIError] = []
    private var coordinator: UploadCoordinator!

    private let request = URLRequest(url: URL(string: "http://127.0.0.1:8799/v1/tasks")!)
    private let body = URL(fileURLWithPath: "/tmp/c1.body")

    override func setUp() async throws {
        let gate = self.gate
        coordinator = UploadCoordinator(effects: .init(
            sendDirect: { _, _ in try await gate.send() },
            startBackground: { [unowned self] id, _, _ in started.append(id) },
            cancelBackground: { [unowned self] id in cancelledBackground.append(id) },
            beginAssertion: { [unowned self] _, onExpire in
                guard !refuseAssertion else { return nil }
                assertionsBegun += 1
                expire = onExpire
                var ended = false
                return { [unowned self] in
                    if !ended { ended = true; assertionsEnded += 1 }
                }
            }))
        // The same bookkeeping PhoneModel does with the outcomes.
        coordinator.onAccepted = { [unowned self] id, task in
            accepted.append(task.taskId)
            book.markAccepted(id, taskId: task.taskId)
        }
        coordinator.onFailed = { [unowned self] id, error in
            failed.append(error)
            book.markNotSent(id, message: error.errorDescription ?? "", retryable: error.isTransient)
        }
        book.register(SubmissionRecord(clientTaskId: "c1", conversationId: "v1", text: nil, imageCount: 1,
                                       createdAt: Date(), phase: .uploading, contentType: "multipart/form-data; boundary=b"))
    }

    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    /// Lets queued main-actor work run, for checking that something did NOT happen.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(30))
    }

    private func reply(taskId: String = "t1") -> Data {
        Data(#"{"task": \#(ContractSample.task(id: taskId, status: "queued", clientTaskId: "c1"))}"#.utf8)
    }

    private func task(_ id: String = "t1") throws -> WispTask {
        try ContractSample.decodeTask(ContractSample.task(id: id, status: "queued", clientTaskId: "c1"))
    }

    private func startDirect() async {
        coordinator.start("c1", request: request, bodyURL: body)
        await until("the direct upload") { gate.calls == 1 }
    }

    func testDirectSuccessIsAcceptedWithoutTheBackgroundSession() async throws {
        await startDirect()
        coordinator.start("c1", request: request, bodyURL: body) // double tap / reconcile meanwhile
        XCTAssertEqual(coordinator.route("c1"), .direct)
        XCTAssertTrue(coordinator.isUploadingDirectly("c1"))
        gate.answer(0, .success(reply()))
        await until("acceptance") { !accepted.isEmpty }
        await settle()
        XCTAssertEqual(gate.calls, 1, "one direct upload per submission at a time")
        XCTAssertEqual(accepted, ["t1"])
        XCTAssertTrue(started.isEmpty, "the background session is not used")
        XCTAssertEqual(cancelledBackground, ["c1"], "a background copy still in flight is dropped")
        XCTAssertEqual(book["c1"]?.phase, .accepted(taskId: "t1"))
        XCTAssertNil(coordinator.route("c1"))
        XCTAssertEqual(assertionsBegun, 1)
        XCTAssertEqual(assertionsEnded, 1, "the keep-running assertion ends with the upload")
        coordinator.start("c1", request: request, bodyURL: body)
        await settle()
        XCTAssertEqual(gate.calls, 1, "an accepted submission is never sent again")
    }

    func testNetworkFailureFallsBackToTheBackgroundSession() async throws {
        await startDirect()
        gate.answer(0, .failure(URLError(.networkConnectionLost)))
        await until("the handover") { !started.isEmpty }
        XCTAssertEqual(started, ["c1"])
        XCTAssertEqual(coordinator.route("c1"), .background)
        XCTAssertTrue(failed.isEmpty, "still on its way")
        XCTAssertEqual(book["c1"]?.phase, .uploading)
        XCTAssertEqual(assertionsEnded, 1)
        coordinator.backgroundFinished("c1", .success(try task()))
        XCTAssertEqual(accepted, ["t1"])
        XCTAssertEqual(book["c1"]?.phase, .accepted(taskId: "t1"))
    }

    func testFallbackFailureEndsNotSent() async throws {
        await startDirect()
        gate.answer(0, .failure(URLError(.timedOut)))
        await until("the handover") { !started.isEmpty }
        coordinator.backgroundFinished("c1", .failure(URLError(.cancelled)))
        XCTAssertTrue(failed.isEmpty, "a cancellation is not an outcome")
        coordinator.backgroundFinished("c1", .failure(URLError(.timedOut)))
        XCTAssertEqual(failed, [.transport("The Mac did not answer in time.")])
        XCTAssertEqual(book["c1"]?.phase, .notSent(message: "The Mac did not answer in time.", retryable: true))
    }

    func testExpiryCancelsTheDirectUploadAndHandsOver() async throws {
        await startDirect()
        expire?()
        XCTAssertEqual(started, ["c1"], "handed over before the time runs out")
        XCTAssertEqual(coordinator.route("c1"), .background)
        XCTAssertEqual(assertionsEnded, 1)
        await until("the cancellation") { gate.wasCancelled(0) }
        // A late reply of the cancelled upload changes nothing.
        gate.answer(0, .failure(URLError(.cancelled)))
        await settle()
        XCTAssertTrue(accepted.isEmpty && failed.isEmpty)
        XCTAssertEqual(book["c1"]?.phase, .uploading)
        coordinator.backgroundFinished("c1", .success(try task()))
        XCTAssertEqual(accepted, ["t1"])
        expire?() // a second expiry call is harmless
        XCTAssertEqual(started, ["c1"])
    }

    func testNoBackgroundTimeLeftGoesStraightToTheBackgroundSession() async {
        refuseAssertion = true
        coordinator.start("c1", request: request, bodyURL: body)
        await settle()
        XCTAssertEqual(gate.calls, 0)
        XCTAssertEqual(started, ["c1"])
    }

    func testDuplicateAnswersFromBothPathsCountOnce() async throws {
        // A background upload left from before (relaunch, earlier fallback) and a direct one from
        // the foreground reconcile: the Mac returns the same task to both.
        await startDirect()
        coordinator.backgroundFinished("c1", .success(try task()))
        XCTAssertEqual(accepted, ["t1"])
        XCTAssertFalse(coordinator.isUploadingDirectly("c1"))
        XCTAssertEqual(assertionsEnded, 1)
        await until("the direct cancellation") { gate.wasCancelled(0) }
        gate.answer(0, .success(reply())) // the direct reply arrives anyway
        coordinator.backgroundFinished("c1", .success(try task()))
        coordinator.backgroundFinished("c1", .failure(URLError(.timedOut)))
        await settle()
        XCTAssertEqual(accepted, ["t1"], "one acceptance, so one wait, one status update")
        XCTAssertTrue(failed.isEmpty)
        XCTAssertEqual(book["c1"]?.phase, .accepted(taskId: "t1"))
    }

    func testDirectWinsAndALateBackgroundAnswerIsDropped() async throws {
        coordinator.backgroundFinished("c9", .failure(URLError(.cancelled))) // unrelated, ignored
        await startDirect()
        gate.answer(0, .success(reply()))
        await until("acceptance") { !accepted.isEmpty }
        coordinator.backgroundFinished("c1", .failure(URLError(.cancelled))) // the copy we cancelled
        coordinator.backgroundFinished("c1", .success(try task()))
        XCTAssertEqual(accepted, ["t1"])
        XCTAssertTrue(failed.isEmpty)
    }

    func testBackgroundFailureWhileDirectRunsWaitsForTheDirectAnswer() async throws {
        await startDirect()
        coordinator.backgroundFinished("c1", .failure(URLError(.timedOut)))
        XCTAssertTrue(failed.isEmpty, "the running direct upload decides")
        gate.answer(0, .success(reply()))
        await until("acceptance") { !accepted.isEmpty }
        XCTAssertEqual(book["c1"]?.phase, .accepted(taskId: "t1"))
    }

    func testDefiniteFailuresEndNotSentWithTheReason() async throws {
        let cases: [(Error, String, Bool)] = [
            (URLError(.cannotConnectToHost), "Cannot reach the Mac. Is the Wisp service running and on the same network?", true),
            (URLError(.appTransportSecurityRequiresSecureConnection), "App Transport Security blocked the HTTP connection.", true),
            (APIError.http(status: 413, code: "too_large", message: "The photos are too large."), "The photos are too large.", false),
            (APIError.http(status: 401, code: "unauthorized", message: ""), "The pairing key was rejected (401).", false),
        ]
        for (i, (error, message, retryable)) in cases.enumerated() {
            if i > 0 { _ = book.beginRetry("c1") }
            coordinator.start("c1", request: request, bodyURL: body)
            await until("direct call \(i + 1)") { gate.calls == i + 1 }
            gate.answer(i, .failure(error))
            await until("failure \(i + 1)") { failed.count == i + 1 }
            XCTAssertEqual(book["c1"]?.phase, .notSent(message: message, retryable: retryable))
            XCTAssertNil(coordinator.route("c1"))
        }
        XCTAssertTrue(started.isEmpty, "the background session would fail the same way")
        XCTAssertEqual(cancelledBackground, Array(repeating: "c1", count: cases.count))
        XCTAssertEqual(assertionsEnded, cases.count)
        XCTAssertNotNil(book.beginRetry("c1"), "Retry still works")
    }

    func testUnreadableReplyIsNotSent() async {
        await startDirect()
        gate.answer(0, .success(Data("<html>".utf8)))
        await until("failure") { !failed.isEmpty }
        XCTAssertEqual(failed, [.decoding("upload reply")])
        XCTAssertTrue(started.isEmpty)
    }

    func testDiscardStopsBothPaths() async throws {
        await startDirect()
        coordinator.cancel("c1")
        book.remove("c1")
        XCTAssertEqual(cancelledBackground, ["c1"])
        XCTAssertEqual(assertionsEnded, 1)
        await until("the cancellation") { gate.wasCancelled(0) }
        gate.answer(0, .failure(URLError(.cancelled)))
        await settle()
        XCTAssertTrue(started.isEmpty && accepted.isEmpty && failed.isEmpty)
        XCTAssertNil(book["c1"])
    }

    func testClassification() {
        typealias C = UploadCoordinator
        XCTAssertEqual(C.classify(URLError(.timedOut)), .network)
        XCTAssertEqual(C.classify(URLError(.networkConnectionLost)), .network)
        XCTAssertEqual(C.classify(URLError(.notConnectedToInternet)), .network)
        XCTAssertEqual(C.classify(URLError(.dataNotAllowed)), .network)
        XCTAssertEqual(C.classify(URLError(.cannotConnectToHost)), .definite)
        XCTAssertEqual(C.classify(URLError(.cannotFindHost)), .definite)
        XCTAssertEqual(C.classify(URLError(.appTransportSecurityRequiresSecureConnection)), .definite)
        XCTAssertEqual(C.classify(URLError(.fileDoesNotExist)), .definite)
        XCTAssertEqual(C.classify(APIError.http(status: 503, code: "busy", message: "")), .definite)
        XCTAssertEqual(C.classify(APIError.transport("x")), .network)
        XCTAssertEqual(C.classify(URLError(.cancelled)), .cancelled)
        XCTAssertEqual(C.classify(CancellationError()), .cancelled)
    }
}
