import XCTest

final class DecodingTests: XCTestCase {
    func testContractExampleDecodes() throws {
        let t = try ContractSample.decodeTask(ContractSample.task())
        XCTAssertEqual(t.status, .completed)
        XCTAssertEqual(t.seq, 57)
        XCTAssertEqual(t.request?.imageCount, 3)
        XCTAssertEqual(t.createdAt, JSONDecoder.isoDate("2026-11-19T12:00:00Z"))
        let a = try XCTUnwrap(t.answer)
        XCTAssertEqual(a.title, "1: x = 5 · 2: B")
        XCTAssertEqual(a.inferenceMode, "codex_chatgpt")
        XCTAssertEqual(a.items.count, 1)
        let item = a.items[0]
        XCTAssertEqual(item.label, "1")
        guard case .math(let m) = item.conclusion[0] else { return XCTFail("conclusion math") }
        XCTAssertEqual(m.latex, "x = \\frac{5}{2}")
        XCTAssertEqual(m.asset?.baseline, 9.0)
        XCTAssertEqual(m.asset?.template, true)
        XCTAssertEqual(item.blocks.count, 4)
        guard case .paragraph(let step, let inlines) = item.blocks[0] else { return XCTFail("paragraph") }
        XCTAssertEqual(step, 1)
        XCTAssertEqual(inlines.count, 2)
        guard case .math(let display) = item.blocks[1] else { return XCTFail("display math") }
        XCTAssertNil(display.asset, "null asset must decode as nil, not fail")
        guard case .code(let lang, let code) = item.blocks[2] else { return XCTFail("code") }
        XCTAssertEqual(lang, "python")
        XCTAssertEqual(code, "def f(n):\n    return n * 2\n", "indentation and newlines verbatim")
        guard case .figure(let f) = item.blocks[3] else { return XCTFail("figure") }
        XCTAssertEqual(f.asset.template, false)
        XCTAssertEqual(f.caption, "Demand and supply cross at Q = 40.")
        // Every asset once, in reading order.
        XCTAssertEqual(t.assets.map(\.id), ["9f2c01", "ab12cd"])
    }

    func testUnknownFieldsAreIgnored() throws {
        let json = ContractSample.task(extraTaskField: #""priority": 5, "future": {"x": [1, 2]},"#)
            .replacingOccurrences(of: #""schema_version": 1,"#, with: #""schema_version": 1, "theme": "dark","#)
        let t = try ContractSample.decodeTask(json)
        XCTAssertEqual(t.answer?.items.count, 1)
    }

    func testUnknownBlockAndInlineTypesAreTolerated() throws {
        let json = """
        {"schema_version": 1, "language": "en", "title": "T", "notice": null, "model": "m", "inference_mode": "fake",
         "items": [{"label": null,
                    "conclusion": [{"type": "text", "text": "42"}, {"type": "sparkle", "glow": 3}],
                    "blocks": [{"type": "table", "rows": [[1]]},
                               {"type": "paragraph", "step": null, "inlines": [{"type": "text", "text": "ok"}]},
                               {"type": "figure", "caption": "missing asset"},
                               {"type": "code", "language": null, "code": "x"}]}]}
        """
        let a = try WispJSON.decoder.decode(Answer.self, from: Data(json.utf8))
        let item = a.items[0]
        XCTAssertNil(item.label)
        XCTAssertEqual(item.conclusion.count, 2)
        XCTAssertEqual(item.conclusion[1], .unknown("sparkle"))
        XCTAssertEqual(item.blocks.map(\.isKnown), [false, true, false, true],
                       "unknown type and a malformed figure become .unknown instead of failing the answer")
        guard case .code(let lang, _) = item.blocks[3] else { return XCTFail() }
        XCTAssertNil(lang)
    }

    func testUnknownStatusIsKept() throws {
        let t = try ContractSample.decodeTask(ContractSample.task(status: "paused"))
        XCTAssertEqual(t.status, .unknown("paused"))
        XCTAssertFalse(t.status.isTerminal)
    }

    func testRoundTripThroughLocalStorageEncoding() throws {
        let t = try ContractSample.decodeTask(ContractSample.task(watchReceived: "2026-11-19T12:02:00Z"))
        let data = try WispJSON.encoder.encode(t)
        let back = try WispJSON.decoder.decode(WispTask.self, from: data)
        XCTAssertEqual(back, t)
        // WatchConnectivity payload is the same encoding.
        let info = try XCTUnwrap(WatchLink.encode(task: t))
        XCTAssertEqual(WatchLink.decodeTask(info), t)
    }

    func testFailedTaskAndErrorEnvelope() throws {
        let t = try ContractSample.decodeTask(ContractSample.task(status: "failed"))
        XCTAssertNil(t.answer)
        XCTAssertEqual(t.error?.code, "cli_timeout")
        XCTAssertEqual(t.error?.retryable, true)
        let e = APIError.from(status: 413, data: Data(#"{"error": {"code": "too_many_images", "message": "At most 8 images."}}"#.utf8))
        XCTAssertEqual(e, .http(status: 413, code: "too_many_images", message: "At most 8 images."))
        XCTAssertFalse(e.isTransient)
        XCTAssertTrue(APIError.http(status: 429, code: "queue_full", message: "").isTransient)
    }

    func testStatusDecodes() throws {
        let json = """
        {"service": "wisp", "api_version": 1, "server_name": "Wisp-Mac", "inference_mode": "codex_chatgpt",
         "model": "gpt-5.5", "data_leaves_lan": true, "runner_ready": true, "runner_error": null,
         "limits": {"max_images": 8, "max_image_bytes": 10485760, "max_image_pixels": 40000000,
                    "max_text_chars": 4000, "task_timeout_seconds": 300}}
        """
        let s = try WispJSON.decoder.decode(ServerStatus.self, from: Data(json.utf8))
        XCTAssertTrue(s.dataLeavesLan)
        XCTAssertEqual(s.limits?.maxImages, 8)
        XCTAssertEqual(s.limits?.maxImagePixels, 40_000_000)
    }

    // MARK: Server fixtures (apple/Fixtures = copies of shared/fixtures)

    func testServerFixturesDecode() throws {
        let dir = try XCTUnwrap(FixtureFiles.directory, "Fixtures folder missing from the test bundle")
        let files = FixtureLoader.taskFiles(in: dir)
        XCTAssertFalse(files.isEmpty, "no fixture JSON files")
        var sawCompleted = false, sawFailed = false, sawFeed = false
        for url in files {
            let data = try Data(contentsOf: url)
            if url.lastPathComponent == "sample_status.json" {
                let s = try WispJSON.decoder.decode(ServerStatus.self, from: data)
                XCTAssertNotNil(s.limits)
                continue
            }
            let tasks = FixtureLoader.tasks(in: data)
            XCTAssertFalse(tasks.isEmpty, "\(url.lastPathComponent) did not decode")
            if (try? WispJSON.decoder.decode(FeedResponse.self, from: data)) != nil { sawFeed = true }
            for t in tasks {
                switch t.status {
                case .completed:
                    sawCompleted = true
                    let a = try XCTUnwrap(t.answer, "completed task without answer")
                    XCTAssertFalse(a.items.isEmpty)
                    XCTAssertLessThanOrEqual(a.title.count, 60)
                    for item in a.items {
                        XCTAssertFalse(item.conclusion.isEmpty, "conclusion may not be empty")
                        XCTAssertTrue(item.blocks.allSatisfy(\.isKnown), "fixture uses only v1 block types")
                    }
                case .failed:
                    sawFailed = true
                    XCTAssertNotNil(t.error)
                    XCTAssertNil(t.answer)
                default: break
                }
            }
        }
        XCTAssertTrue(sawCompleted && sawFailed && sawFeed, "expected completed, failed and feed fixtures")
        // The feed fixture is a consistent page: ascending seq, cursor = highest seq.
        let feed = try WispJSON.decoder.decode(FeedResponse.self, from: Data(contentsOf: dir.appendingPathComponent("sample_feed.json")))
        XCTAssertEqual(feed.tasks.map(\.seq), feed.tasks.map(\.seq).sorted())
        XCTAssertEqual(feed.cursor, feed.tasks.map(\.seq).max())
        var c = TaskCollection()
        c.apply(feed: feed, requestedSince: 0)
        c.apply(feed: feed, requestedSince: feed.cursor)
        XCTAssertEqual(c.count, Set(feed.tasks.map(\.taskId)).count, "re-applying the page creates no duplicates")
        XCTAssertEqual(c.cursor, feed.cursor)
        // Conversation fixture: ascending, follow-up in the same conversation.
        let conv = try WispJSON.decoder.decode(ConversationEnvelope.self, from: Data(contentsOf: dir.appendingPathComponent("sample_conversation.json"))).conversation
        XCTAssertTrue(conv.tasks.allSatisfy { $0.conversationId == conv.conversationId })
        XCTAssertEqual(conv.tasks.compactMap(\.createdAt), conv.tasks.compactMap(\.createdAt).sorted())
    }

    func testServerFixtureAssetsArePresentAndMatchMetadata() throws {
        let dir = try XCTUnwrap(FixtureFiles.directory)
        let pngs = Set(FixtureLoader.assetFiles(in: dir).map { $0.deletingPathExtension().lastPathComponent })
        let tasks = FixtureLoader.allTasks(in: dir).filter { $0.status == .completed }
        XCTAssertFalse(tasks.isEmpty)
        var kinds = Set<String>()
        for t in tasks {
            for item in t.answer!.items {
                for b in item.blocks {
                    switch b {
                    case .math: kinds.insert("math")
                    case .code: kinds.insert("code")
                    case .figure: kinds.insert("figure")
                    case .paragraph(_, let inl): if inl.contains(where: { if case .math = $0 { return true }; return false }) { kinds.insert("inline") }
                    default: break
                    }
                }
            }
            for a in t.assets {
                XCTAssertTrue(pngs.contains(a.id), "asset \(a.id) has no PNG")
                let url = dir.appendingPathComponent("assets/\(a.id).png")
                let data = try Data(contentsOf: url)
                let size = try XCTUnwrap(ImagePrep.pixelSize(of: data))
                XCTAssertEqual(Double(size.width), a.width * a.scale, accuracy: 1.5, "\(a.id) pixel width")
                XCTAssertEqual(Double(size.height), a.height * a.scale, accuracy: 1.5, "\(a.id) pixel height")
                if a.template { XCTAssertLessThanOrEqual(a.baseline, a.height) }
            }
        }
        XCTAssertEqual(kinds, ["math", "code", "figure", "inline"], "fixture covers formulas, inline math, code and a figure")
    }
}

extension JSONDecoder {
    static func isoDate(_ s: String) -> Date? { WispJSON.parseDate(s) }
}
