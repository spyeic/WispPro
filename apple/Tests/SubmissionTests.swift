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
