import Foundation

enum ResponseMock {
    private static let managed: Set<String> = ["connection", "keep-alive", "proxy-connection", "transfer-encoding",
                                               "te", "trailer", "upgrade", "content-length", "content-encoding"]

    static func response(from flow: TrafficFlow) throws -> Reply {
        guard !flow.importedFromHAR else {
            throw ReplayProblem(message: "Original response bytes are unavailable for requests imported from HAR.")
        }
        guard !flow.isLocallySent, flow.replayOf == nil, flow.method != nil, !flow.methodTruncated, flow.copyableURL != nil,
              let status = flow.status, (200...599).contains(status), flow.error == nil,
              flow.response.replayUnsupported == nil,
              let fields = flow.response.headers, flow.response.headersTruncated != true else {
            throw ReplayProblem(message: "A complete captured response is required.")
        }
        guard fields.allSatisfy({ Header.isToken($0.name) && Header.isValidValue($0.value) }) else {
            throw ReplayProblem(message: "The response contains headers that cannot be edited as single lines.")
        }
        let nominated = fields.connectionNominated
        let headers = fields.filter { !Self.managed.contains($0.name.lowercased()) && !nominated.contains($0.name.lowercased()) }
        return Reply(status: status, headers: headers, body: "")
    }

    static func requireIdentityBody(_ flow: TrafficFlow) throws {
        guard !flow.importedFromHAR else {
            throw ReplayProblem(message: "Original response bytes are unavailable for requests imported from HAR.")
        }
        var encodings = (flow.response.headers ?? [])
            .filter { $0.name.lowercased() == "content-encoding" }.map(\.value)
        if let stored = flow.response.stored?.encoding { encodings.append(stored) }
        do {
            guard try BodyDecoder.codings(encodings.joined(separator: ",")).isEmpty else {
                throw ReplayProblem(message: "The encoded response did not provide a complete body.")
            }
        } catch let failure as BodyDecoder.Failure {
            throw ReplayProblem(message: failure.label)
        }
    }

    static func previewText(from flow: TrafficFlow) throws -> String {
        try requireIdentityBody(flow)
        guard let preview = flow.response.body, preview.truncated != true,
              preview.kind == .empty || (preview.kind == .text && preview.replayUTF8 == true) else {
            throw ReplayProblem(message: "The complete response body is unavailable.")
        }
        return preview.text ?? ""
    }

    struct Reply: Codable, Sendable {
        let status: Int
        let headers: [Header]
        let body: String?
        var bodyFile: SavedMockBodyStore.Reference? = nil
        var delayMs: Int? = nil

        private enum CodingKeys: String, CodingKey { case status, headers, body, bodyFile, delayMs }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(status, forKey: .status)
            try fields.encode(headers, forKey: .headers)
            try fields.encodeIfPresent(body, forKey: .body)
            try fields.encodeIfPresent(bodyFile, forKey: .bodyFile)
            if let delayMs, delayMs != 0 { try fields.encode(delayMs, forKey: .delayMs) }
        }

        func replacingBody(with reference: SavedMockBodyStore.Reference?) -> Reply {
            Reply(status: status, headers: headers, body: reference == nil ? "" : nil,
                  bodyFile: reference, delayMs: delayMs)
        }
    }

    static func validate(_ reply: Reply, method: String?) throws {
        guard reply.bodyFile == nil ? reply.body == "" : reply.body == nil else {
            throw SavedMockBodyStore.Failure.invalidSnapshot
        }
        try validateMessage(reply, method: method)
    }

    private static func validateMessage(_ reply: Reply, method: String?) throws {
        guard (200...599).contains(reply.status) else {
            throw ReplayProblem(message: "Enter a final HTTP status from 200 to 599.")
        }
        if let delay = reply.delayMs, delay != 0, !(100...5000).contains(delay) {
            throw ReplayProblem(message: delayProblem)
        }
        let empty = reply.bodyFile == nil && (reply.body?.isEmpty ?? true)
        guard empty || (method?.uppercased() != "HEAD" && ![204, 205, 304].contains(reply.status)) else {
            throw ReplayProblem(message: "This method or status requires an empty body.")
        }
        var bytes = 0
        for field in reply.headers {
            let name = field.name
            guard Header.isToken(name), Header.isValidValue(field.value) else {
                throw ReplayProblem(message: "A header contains unsupported characters.")
            }
            guard !managed.contains(name.lowercased()) else {
                throw ReplayProblem(message: "\(name) is managed by the transport.")
            }
            if name.lowercased() == "content-type", let body = reply.body {
                try ReplayDraft.validateCharset(field.value, body: body)
            }
            bytes += name.utf8.count + field.value.unicodeScalars.count + 8
        }
        guard reply.headers.count < MessageLimits.headerCount, bytes <= 16 * 1024 - 32 else {
            throw ReplayProblem(message: "Response headers exceed the capture limit.")
        }
    }

    private static let delayProblem = "Enter 0 or a whole number from 100 to 5,000 milliseconds."

    static func reply(status: String, headers: String, body: String, method: String, delay: String = "",
                      readOnlyFile: SavedMockBodyStore.Reference? = nil) throws -> Reply {
        guard let code = Int(status), String(code) == status else {
            throw ReplayProblem(message: "Enter a final HTTP status from 200 to 599.")
        }
        guard body.utf8.count <= SavedMockBodyStore.editableLimit else {
            throw ReplayProblem(message: "Editable bodies can contain at most \(ByteSize.text(SavedMockBodyStore.editableLimit)) of UTF-8 text.")
        }
        guard let milliseconds = Int(delay.isEmpty ? "0" : delay), delay.isEmpty || String(milliseconds) == delay else {
            throw ReplayProblem(message: delayProblem)
        }
        var pairs: [Header] = []
        for line in headers.components(separatedBy: "\n") where !line.isEmpty {
            guard let header = Header(line: line) else {
                throw ReplayProblem(message: "Use one Name: Value header per line.")
            }
            pairs.append(header)
        }
        let reply = Reply(status: code, headers: pairs, body: readOnlyFile == nil ? body : nil,
                          bodyFile: readOnlyFile, delayMs: milliseconds == 0 ? nil : milliseconds)
        try validateMessage(reply, method: method)
        return reply
    }

    static func stage(_ reader: BodyReader, request: BodyRequest, headers: [Header], draft: SavedMockBodyStore.Draft)
        throws -> (SavedMockBodyStore.Reference?, String) {
        let textTypes = headers.filter { $0.name.lowercased() == "content-type" }.map(\.value)
        var text: Data? = BodyLoader.isText(request.mediaType.mime) ? Data() : nil
        var value = ""
        do {
            let reference = try draft.stage { write in
                var index = 0
                let result = try BodyDecoder.decode(encoding: request.stored.encoding, cap: SavedMockBodyStore.bodyLimit,
                                                    read: {
                    guard index < reader.chunkCount else { return nil }
                    defer { index += 1 }
                    do { return try reader.chunk(index) }
                    catch { throw ReplayProblem(message: "The complete response body could not be verified.") }
                }, write: { chunk in
                    try write(chunk)
                    if let count = text?.count {
                        if count + chunk.count <= SavedMockBodyStore.editableLimit { text?.append(chunk) }
                        else { text = nil }
                    }
                })
                if result.end == .complete, let text, let decoded = String(validating: text, as: UTF8.self),
                   textTypes.allSatisfy({ (try? ReplayDraft.validateCharset($0, body: decoded)) != nil }) {
                    value = decoded
                    return (result.end, .editable)
                }
                return (result.end, .readOnly)
            }
            return (reference, value)
        } catch let failure as BodyDecoder.Failure {
            throw ReplayProblem(message: failure.label)
        }
    }

}
