import Foundation

/// multipart/form-data body. Parts are written in the order they are added, which is how
/// image order reaches the Mac ("Part order is image order").
struct MultipartForm {
    struct Part: Equatable {
        var name: String
        var filename: String?
        var mimeType: String?
        var data: Data
    }

    let boundary: String
    private(set) var parts: [Part] = []

    init(boundary: String = "wisp-" + UUID().uuidString.lowercased()) {
        self.boundary = boundary
    }

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    mutating func addField(_ name: String, _ value: String) {
        parts.append(Part(name: name, filename: nil, mimeType: nil, data: Data(value.utf8)))
    }

    mutating func addFile(_ name: String, filename: String, mimeType: String, data: Data) {
        parts.append(Part(name: name, filename: filename, mimeType: mimeType, data: data))
    }

    func encoded() -> Data {
        var body = Data()
        for p in parts {
            body.append("--\(boundary)\r\n")
            if let filename = p.filename {
                body.append("Content-Disposition: form-data; name=\"\(p.name)\"; filename=\"\(filename)\"\r\n")
                body.append("Content-Type: \(p.mimeType ?? "application/octet-stream")\r\n\r\n")
            } else {
                body.append("Content-Disposition: form-data; name=\"\(p.name)\"\r\n\r\n")
            }
            body.append(p.data)
            body.append("\r\n")
        }
        body.append("--\(boundary)--\r\n")
        return body
    }

    /// The form for one submission. `images` must already be JPEG or PNG, in the user's order.
    static func submission(clientTaskId: String, conversationId: String?, text: String?,
                           images: [(data: Data, mimeType: String)],
                           boundary: String = "wisp-" + UUID().uuidString.lowercased()) -> MultipartForm {
        var f = MultipartForm(boundary: boundary)
        f.addField("client_task_id", clientTaskId)
        if let conversationId { f.addField("conversation_id", conversationId) }
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { f.addField("text", text) }
        for (i, img) in images.enumerated() {
            let ext = img.mimeType == "image/png" ? "png" : "jpg"
            f.addFile("images", filename: String(format: "image-%02d.%@", i + 1, ext), mimeType: img.mimeType, data: img.data)
        }
        return f
    }
}

private extension Data {
    mutating func append(_ s: String) { append(Data(s.utf8)) }
}
