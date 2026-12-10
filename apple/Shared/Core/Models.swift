import Foundation

// Wire models for shared/contract.md (API v1, answer schema v1).
// Decoding is deliberately lenient: unknown fields are ignored, unknown block and inline
// types become `.unknown` and are skipped by the renderer, and a malformed known block is
// treated as unknown instead of failing the whole answer.

// MARK: - JSON coding

enum WispJSON {
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let s = try c.decode(String.self)
            if let date = parseDate(s) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Bad date \(s)")
        }
        return d
    }()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(formatDate(date))
        }
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parseDate(_ s: String) -> Date? {
        plain.date(from: s) ?? fractional.date(from: s)
    }

    static func formatDate(_ d: Date) -> String { plain.string(from: d) }
}

// MARK: - Task

enum TaskStatus: Equatable, Hashable, Codable {
    case queued, running, completed, failed
    case unknown(String)

    init(raw: String) {
        switch raw {
        case "queued": self = .queued
        case "running": self = .running
        case "completed": self = .completed
        case "failed": self = .failed
        default: self = .unknown(raw)
        }
    }

    var raw: String {
        switch self {
        case .queued: return "queued"
        case .running: return "running"
        case .completed: return "completed"
        case .failed: return "failed"
        case .unknown(let s): return s
        }
    }

    var isTerminal: Bool { self == .completed || self == .failed }

    init(from decoder: Decoder) throws {
        self.init(raw: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(raw)
    }
}

struct TaskRequest: Codable, Equatable, Hashable {
    var text: String?
    var imageCount: Int?
}

struct TaskError: Codable, Equatable, Hashable {
    var code: String
    var message: String
    var retryable: Bool?

    static let attachmentsExpired = "attachments_expired"
}

struct Delivery: Codable, Equatable, Hashable {
    var phoneReceivedAt: Date?
    var watchReceivedAt: Date?
}

struct WispTask: Codable, Equatable, Hashable, Identifiable {
    var taskId: String
    var clientTaskId: String?
    var conversationId: String
    var seq: Int
    var status: TaskStatus
    var createdAt: Date?
    var startedAt: Date?
    var finishedAt: Date?
    var request: TaskRequest?
    var error: TaskError?
    var answer: Answer?
    var delivery: Delivery?

    var id: String { taskId }

    /// Every asset the answer references, in reading order, without duplicates.
    var assets: [Asset] { answer?.allAssets ?? [] }

    var questionCount: Int { answer?.items.count ?? 0 }
}

// MARK: - Answer

struct Asset: Codable, Equatable, Hashable {
    var id: String
    var url: String?
    var width: Double
    var height: Double
    var scale: Double
    var baseline: Double
    var template: Bool
    var bytes: Int?

    enum CodingKeys: String, CodingKey { case id, url, width, height, scale, baseline, template, bytes }

    init(id: String, url: String?, width: Double, height: Double, scale: Double,
         baseline: Double, template: Bool, bytes: Int?) {
        self.id = id; self.url = url; self.width = width; self.height = height
        self.scale = scale; self.baseline = baseline; self.template = template; self.bytes = bytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        width = try c.decode(Double.self, forKey: .width)
        height = try c.decode(Double.self, forKey: .height)
        scale = (try c.decodeIfPresent(Double.self, forKey: .scale)) ?? 1
        baseline = (try c.decodeIfPresent(Double.self, forKey: .baseline)) ?? 0
        template = (try c.decodeIfPresent(Bool.self, forKey: .template)) ?? false
        bytes = try c.decodeIfPresent(Int.self, forKey: .bytes)
    }

    /// Server path of the PNG.
    var path: String { (url?.isEmpty == false ? url! : "/v1/assets/\(id)") }
}

struct MathContent: Codable, Equatable, Hashable {
    var latex: String
    var plain: String
    var asset: Asset?

    init(latex: String, plain: String, asset: Asset?) {
        self.latex = latex; self.plain = plain; self.asset = asset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: TypeKeys.self)
        latex = (try c.decodeIfPresent(String.self, forKey: .latex)) ?? ""
        plain = (try c.decodeIfPresent(String.self, forKey: .plain)) ?? latex
        asset = try? c.decodeIfPresent(Asset.self, forKey: .asset)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: TypeKeys.self)
        try c.encode(latex, forKey: .latex)
        try c.encode(plain, forKey: .plain)
        try c.encode(asset, forKey: .asset)
    }
}

/// Keys used inside inline and block objects. Snake-case conversion is applied by the
/// decoder before these are matched, so all of them are single words.
private enum TypeKeys: String, CodingKey {
    case type, text, latex, plain, asset, step, inlines, language, code, caption, alt
}

enum Inline: Codable, Equatable, Hashable {
    case text(String)
    case math(MathContent)
    case unknown(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: TypeKeys.self)
        let type = (try? c.decode(String.self, forKey: .type)) ?? ""
        switch type {
        case "text":
            if let s = try? c.decode(String.self, forKey: .text) { self = .text(s) } else { self = .unknown(type) }
        case "math":
            if let m = try? MathContent(from: decoder) { self = .math(m) } else { self = .unknown(type) }
        default:
            self = .unknown(type)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: TypeKeys.self)
        switch self {
        case .text(let s):
            try c.encode("text", forKey: .type)
            try c.encode(s, forKey: .text)
        case .math(let m):
            try c.encode("math", forKey: .type)
            try m.encode(to: encoder)
        case .unknown(let t):
            try c.encode(t, forKey: .type)
        }
    }

    var plainText: String {
        switch self {
        case .text(let s): return s
        case .math(let m): return m.plain
        case .unknown: return ""
        }
    }
}

struct Figure: Codable, Equatable, Hashable {
    var asset: Asset
    var caption: String?
    var alt: String?
}

enum Block: Codable, Equatable, Hashable {
    case paragraph(step: Int?, inlines: [Inline])
    case math(MathContent)
    case code(language: String?, code: String)
    case figure(Figure)
    case unknown(String)

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: TypeKeys.self)
        let type = (try? c.decode(String.self, forKey: .type)) ?? ""
        switch type {
        case "paragraph":
            if let inlines = try? c.decode([Inline].self, forKey: .inlines) {
                let step = try? c.decodeIfPresent(Int.self, forKey: .step)
                self = .paragraph(step: step ?? nil, inlines: inlines)
            } else { self = .unknown(type) }
        case "math":
            if let m = try? MathContent(from: decoder) { self = .math(m) } else { self = .unknown(type) }
        case "code":
            if let code = try? c.decode(String.self, forKey: .code) {
                self = .code(language: (try? c.decodeIfPresent(String.self, forKey: .language)) ?? nil, code: code)
            } else { self = .unknown(type) }
        case "figure":
            if let asset = try? c.decode(Asset.self, forKey: .asset) {
                self = .figure(Figure(asset: asset,
                                      caption: (try? c.decodeIfPresent(String.self, forKey: .caption)) ?? nil,
                                      alt: (try? c.decodeIfPresent(String.self, forKey: .alt)) ?? nil))
            } else { self = .unknown(type) }
        default:
            self = .unknown(type)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: TypeKeys.self)
        switch self {
        case .paragraph(let step, let inlines):
            try c.encode("paragraph", forKey: .type)
            try c.encode(step, forKey: .step)
            try c.encode(inlines, forKey: .inlines)
        case .math(let m):
            try c.encode("math", forKey: .type)
            try m.encode(to: encoder)
        case .code(let language, let code):
            try c.encode("code", forKey: .type)
            try c.encode(language, forKey: .language)
            try c.encode(code, forKey: .code)
        case .figure(let f):
            try c.encode("figure", forKey: .type)
            try c.encode(f.asset, forKey: .asset)
            try c.encode(f.caption, forKey: .caption)
            try c.encode(f.alt, forKey: .alt)
        case .unknown(let t):
            try c.encode(t, forKey: .type)
        }
    }

    var isKnown: Bool { if case .unknown = self { return false } else { return true } }

    /// Rough reading length used to decide whether an explanation is long.
    var readingWeight: Int {
        switch self {
        case .paragraph(_, let inlines): return inlines.reduce(0) { $0 + $1.plainText.count }
        case .math(let m): return 60 + m.plain.count
        case .code(_, let code): return 40 + code.count
        case .figure: return 200
        case .unknown: return 0
        }
    }
}

struct AnswerItem: Codable, Equatable, Hashable {
    var label: String?
    var conclusion: [Inline]
    var blocks: [Block]

    init(label: String?, conclusion: [Inline], blocks: [Block]) {
        self.label = label; self.conclusion = conclusion; self.blocks = blocks
    }

    enum CodingKeys: String, CodingKey { case label, conclusion, blocks }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        conclusion = (try c.decodeIfPresent([Inline].self, forKey: .conclusion)) ?? []
        blocks = (try c.decodeIfPresent([Block].self, forKey: .blocks)) ?? []
    }
}

struct Answer: Codable, Equatable, Hashable {
    var schemaVersion: Int
    var language: String?
    var title: String
    var notice: String?
    var model: String?
    var inferenceMode: String?
    var items: [AnswerItem]

    enum CodingKeys: String, CodingKey { case schemaVersion, language, title, notice, model, inferenceMode, items }

    init(schemaVersion: Int = 1, language: String?, title: String, notice: String?, model: String?,
         inferenceMode: String?, items: [AnswerItem]) {
        self.schemaVersion = schemaVersion; self.language = language; self.title = title
        self.notice = notice; self.model = model; self.inferenceMode = inferenceMode; self.items = items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        language = try c.decodeIfPresent(String.self, forKey: .language)
        title = (try c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        notice = try c.decodeIfPresent(String.self, forKey: .notice)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        inferenceMode = try c.decodeIfPresent(String.self, forKey: .inferenceMode)
        items = (try c.decodeIfPresent([AnswerItem].self, forKey: .items)) ?? []
    }

    var allAssets: [Asset] {
        var seen = Set<String>()
        var out: [Asset] = []
        func add(_ a: Asset?) {
            guard let a, !seen.contains(a.id) else { return }
            seen.insert(a.id); out.append(a)
        }
        func addInlines(_ inlines: [Inline]) {
            for i in inlines { if case .math(let m) = i { add(m.asset) } }
        }
        for item in items {
            addInlines(item.conclusion)
            for b in item.blocks {
                switch b {
                case .paragraph(_, let inlines): addInlines(inlines)
                case .math(let m): add(m.asset)
                case .figure(let f): add(f.asset)
                default: break
                }
            }
        }
        return out
    }
}

// MARK: - Responses

struct TaskEnvelope: Codable { var task: WispTask }

struct FeedResponse: Codable, Equatable {
    var tasks: [WispTask]
    var cursor: Int
    var hasMore: Bool
    /// The seq at which the Mac's history was last cleared (0 if never). Absent from older Macs.
    var historyMark: Int? = nil
}

/// Reply of `POST /v1/history/clear`.
struct ClearHistoryResponse: Codable, Equatable {
    var cleared: Bool
    var historyMark: Int
}

struct Limits: Codable, Equatable {
    var maxImages: Int
    var maxImageBytes: Int
    var maxImagePixels: Int
    var maxTextChars: Int
    var taskTimeoutSeconds: Int?

    static let fallback = Limits(maxImages: 8, maxImageBytes: 10_485_760, maxImagePixels: 40_000_000,
                                 maxTextChars: 4000, taskTimeoutSeconds: 300)
}

struct ServerStatus: Codable, Equatable {
    var service: String?
    var apiVersion: Int?
    var serverName: String?
    var inferenceMode: String?
    var model: String?
    var dataLeavesLan: Bool
    var runnerReady: Bool?
    var runnerError: TaskError?
    var limits: Limits?
    /// Same value as the feed's `history_mark`. Absent from older Macs.
    var historyMark: Int?
}

struct HealthResponse: Codable { var ok: Bool; var service: String?; var apiVersion: Int? }

struct Conversation: Codable, Equatable {
    var conversationId: String
    var createdAt: Date?
    var updatedAt: Date?
    var imagesAvailable: Bool?
    var tasks: [WispTask]
}

struct ConversationEnvelope: Codable { var conversation: Conversation }

struct ErrorEnvelope: Codable {
    struct Body: Codable { var code: String; var message: String }
    var error: Body
}
