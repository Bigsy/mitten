import CoreFoundation
import Darwin
import Foundation

typealias ReplayProblem = MessageError

struct ReplayDraft: Identifiable, Sendable {
    let id: UUID
    let originalID: String?
    var method: String
    var url: String
    var headers: String
    var body: String
    private(set) var wire: ReplayWire?
    // Attested UTF-8 previews can be replayed without a spool, even in a preview-only recording.
    fileprivate var boundPreview: String?
    var unchangedBodyBytes: Int? { wire?.request.stored.bytes ?? boundPreview?.utf8.count }
    fileprivate(set) var wireReason: String?
    private(set) var bodyLimit = BodyPreview.limit
    var source: ReplaySource?

    // A new draft has no capture target or original. Only an explicit send stores it.
    init() {
        id = UUID()
        originalID = nil
        method = "GET"
        url = ""
        headers = ""
        body = ""
    }

    fileprivate init(originalID: String, method: String, url: String, headers: [Header], body: String, wire: ReplayWire?) {
        id = UUID()
        self.originalID = originalID
        self.method = method
        self.url = url
        self.headers = Header.lines(headers)
        self.body = body
        self.wire = wire
    }

    fileprivate mutating func useDecodedText(_ text: String) throws {
        self.wire = nil
        body = text
        bodyLimit = ReplayInput.textLimit
        _ = try validated()
    }

    fileprivate static func capturedFields(_ flow: TrafficFlow) throws -> (String, String, [Header]) {
        func reject(_ message: String) throws -> Never { throw ReplayProblem(message: message) }
        guard !flow.importedFromHAR else { try reject("Original request bytes are unavailable for requests imported from HAR.") }
        guard let method = flow.method, !method.isEmpty, !flow.methodTruncated else { try reject("Request method is missing or truncated.") }
        guard let url = flow.copyableURL else { try reject("Request URL is missing or incomplete.") }
        guard let headers = flow.request.headers, flow.request.headersTruncated != true else {
            try reject("Request headers are missing or truncated.")
        }
        if let reason = flow.request.replayUnsupported { try reject(reason) }
        return (method, url, headers)
    }

    fileprivate static func legacyText(_ preview: BodyPreview, stored: StoredBody?) throws -> String {
        func reject(_ message: String) throws -> Never { throw ReplayProblem(message: message) }
        guard preview.truncated != true else { try reject("Request body is truncated.") }
        let text: String
        switch preview.kind {
        case .empty: text = ""
        case .text:
            guard preview.replayUTF8 == true, let value = preview.text else {
                try reject("Only complete, uncompressed UTF-8 text can be replayed.")
            }
            text = value
        case .released: try reject("Request body was released from memory.")
        case .binary: try reject("Binary request bodies are not supported.")
        case .unavailable: try reject("Request body is unavailable.")
        }
        // A complete record still describes the wire length after its file has been released.
        let count = text.utf8.count
        if preview.byteCount.map({ $0 != count }) == true || (stored?.complete == true && stored?.bytes != count) {
            try reject("The request preview does not match its captured length.")
        }
        return text
    }

    private static let managed: Set<String> = ["host", "content-length", "transfer-encoding", "connection",
                                       "keep-alive", "proxy-connection", "te", "accept-encoding"]
    static func token(_ value: String) -> Bool { Header.isToken(value) }

    static func charset(_ contentType: String) throws -> String? {
        var parameters = [""]
        var quoted = false
        var escaped = false
        for character in contentType {
            if character == ";", !quoted {
                parameters.append("")
            } else {
                parameters[parameters.count - 1].append(character)
                if escaped { escaped = false }
                else if character == "\\", quoted { escaped = true }
                else if character == "\"" { quoted.toggle() }
            }
        }
        guard !quoted else { throw ReplayProblem(message: "Content-Type has an unclosed quoted parameter.") }
        var result: String?
        for parameter in parameters.dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.first?.trimmingCharacters(in: .whitespaces).lowercased() == "charset" else { continue }
            guard pair.count == 2, result == nil else { throw ReplayProblem(message: "Use one explicit charset parameter.") }
            var value = pair[1].trimmingCharacters(in: .whitespaces).lowercased()
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            result = value
        }
        return result
    }

    static func validateCharset(_ contentType: String, body: String) throws {
        guard !body.isEmpty, let codec = try charset(contentType) else { return }
        guard let charset = TextCharset(codec), charset == .utf8 || body.utf8.allSatisfy({ $0 < 128 }) else {
            throw ReplayProblem(message: "The edited body must match a UTF-8 or ASCII content type.")
        }
    }

    func prepared() throws -> URLRequest {
        var request = try validated()
        if !body.isEmpty { request.httpBody = Data(body.utf8) }
        return request
    }

    private var bodyBytes: Int { wire?.request.stored.bytes ?? body.utf8.count }

    func validateSize() throws {
        guard method.utf8.count <= MessageLimits.method, url.utf8.count <= MessageLimits.url,
              bodyBytes <= (wire == nil ? bodyLimit : ReplayInput.wireLimit),
              headers.utf8.count <= MessageLimits.headerBytes else {
            throw ReplayProblem(message: "Edited request exceeds the replay size limit.")
        }
    }

    func validated() throws -> URLRequest {
        func reject(_ message: String) throws -> Never { throw ReplayProblem(message: message) }
        guard Self.token(method), !["CONNECT", "TRACE"].contains(method.uppercased()) else {
            try reject("Enter an HTTP method; CONNECT and TRACE are not supported.")
        }
        guard !url.containsWhitespace,
              let parts = URLComponents(string: url), ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.fragment == nil, let address = URL(string: url, encodingInvalidCharacters: false),
              address.absoluteString == url,
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            try reject("Enter an absolute HTTP or HTTPS URL without credentials, spaces or a fragment.")
        }
        if parts.port == nil, parts.hasExplicitPort(in: url) { try reject("The URL port is invalid.") }
        // Legacy IPv4 spellings (127.1, octal, hex, or a single integer) are
        // normalized by curl, changing Host and potentially proxy exclusions.
        // Keep replay/copy eligibility shared and require the unambiguous form.
        var ipv4 = in_addr()
        if inet_aton(host, &ipv4) == 1 {
            var canonical = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &ipv4, &canonical, socklen_t(canonical.count)) != nil,
                  String(cString: canonical) == host else {
                try reject("Use a canonical dotted-decimal IPv4 address; shortened, octal and hexadecimal addresses are not supported.")
            }
        }
        try validateSize()
        if let boundPreview, !body.utf8.elementsEqual(boundPreview.utf8) {
            try reject("A digest or signature covers the captured body. Replay it unchanged.")
        }
        if wire != nil && !body.isEmpty { try reject("An unchanged body cannot include edited text.") }
        guard bodyBytes == 0 || !["GET", "HEAD"].contains(method.uppercased()) else {
            try reject("GET and HEAD bodies cannot be sent faithfully by this transport.")
        }
        let pairs = try Self.parseHeaders(headers)
        guard pairs.count <= MessageLimits.headerCount else { try reject("At most \(MessageLimits.headerCount) headers can be sent.") }
        let connectionNames = pairs.connectionNominated
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        guard request.httpMethod == method else { try reject("Use the canonical uppercase HTTP method.") }
        var seen = Set<String>()
        for pair in pairs {
            let name = pair.name.lowercased()
            if ["upgrade", "trailer", "expect", "proxy-authorization"].contains(name) {
                try reject("\(pair.name) requests are not supported for replay.")
            }
            if name == "content-encoding" {
                if wire != nil { try reject("Content-Encoding is managed for an unchanged body.") }
                if !["identity", ""].contains(pair.value.lowercased()) {
                    try reject("Encoded request bodies are not supported for replay.")
                }
            }
            if name == "content-type", wire == nil { try Self.validateCharset(pair.value, body: body) }
            if Self.managed.contains(name) || connectionNames.contains(name) { continue }
            guard seen.insert(name).inserted else { try reject("Repeated \(pair.name) headers cannot be replayed faithfully.") }
            request.setValue(pair.value, forHTTPHeaderField: pair.name)
        }
        if method == "POST", bodyBytes > 0, request.value(forHTTPHeaderField: "Content-Type")?.isEmpty != false {
            try reject("A POST body requires an explicit Content-Type to avoid an implicit form encoding.")
        }
        if let coding = wire?.coding {
            guard !connectionNames.contains("content-encoding") else { try reject("Connection cannot remove Content-Encoding for an unchanged body.") }
            request.setValue(coding, forHTTPHeaderField: "Content-Encoding")
        }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let preparedHeaders = request.allHTTPHeaderFields ?? [:]
        let editableHeaders = preparedHeaders.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        guard preparedHeaders.count <= MessageLimits.headerCount, editableHeaders.utf8.count <= MessageLimits.headerBytes else {
            try reject("Headers including transport defaults exceed the replay limit.")
        }
        return request
    }

    static func parseHeaders(_ text: String) throws -> [Header] {
        try text.components(separatedBy: "\n").filter { !$0.isEmpty }.map { line in
            guard let header = Header(line: line) else {
                throw ReplayProblem(message: "Use one Name: Value header per line.")
            }
            guard Header.isToken(header.name), Header.isValidValue(header.value) else {
                throw ReplayProblem(message: "Header names or values contain unsupported characters.")
            }
            return header
        }
    }
}

enum RequestAction: Equatable {
    case edit, curl
}

struct ReplayWire: Equatable, Sendable {
    let request: BodyRequest
    let coding: String?
}

/// An eligibility result contains only captured metadata and, for old captures, attested preview text.
struct ReplayInput: Equatable, Sendable {
    static let textLimit = 4 * 1024 * 1024
    static let wireLimit = 64 * 1024 * 1024
    static let curlLimit = 1024 * 1024

    let originalID: String
    let method: String
    let url: String
    let headers: [Header]
    let body: String
    let wire: ReplayWire?

    // This equality guards against sending or copying an earlier revision of a captured request.
    static func == (lhs: Self, rhs: Self) -> Bool {
        UTF8Bytes.equal(lhs.originalID, rhs.originalID) && UTF8Bytes.equal(lhs.method, rhs.method)
            && UTF8Bytes.equal(lhs.url, rhs.url) && lhs.headers == rhs.headers
            && UTF8Bytes.equal(lhs.body, rhs.body) && lhs.wire == rhs.wire
    }

    var draft: ReplayDraft {
        let fields = wire == nil ? headers : headers.filter { $0.name.lowercased() != "content-encoding" }
        var draft = ReplayDraft(originalID: originalID, method: method, url: url, headers: fields, body: body, wire: wire)
        if bindsRepresentation {
            if wire == nil { draft.boundPreview = body }
            draft.wireReason = "A digest or signature covers the captured representation."
        }
        return draft
    }

    var framedEmpty: Bool {
        headers.contains { ["content-length", "transfer-encoding"].contains($0.name.lowercased()) }
    }

    init(_ flow: TrafficFlow, hasSpool: Bool) throws {
        let (method, url, headers) = try ReplayDraft.capturedFields(flow)
        guard let preview = flow.request.body else { throw ReplayProblem(message: "Request body has not arrived.") }
        originalID = flow.replayOf ?? flow.id
        self.method = method
        self.url = url
        self.headers = headers
        let legacy = Result { try ReplayDraft.legacyText(preview, stored: flow.request.stored) }
        if let text = try? legacy.get(), (try? ReplayDraft(originalID: originalID, method: method, url: url,
                                                            headers: headers, body: text, wire: nil).validated()) != nil {
            body = text
            wire = nil
            return
        }
        if hasSpool, let request = BodyRequest(flow: flow, side: .request), request.stored.complete {
            guard request.stored.bytes <= Self.wireLimit else {
                throw ReplayProblem(message: "The complete request exceeds the unchanged replay size limit.")
            }
            body = ""
            wire = ReplayWire(request: request, coding: try Self.coding(headers, stored: request.stored.encoding))
        } else {
            if flow.request.stored?.released == true {
                throw ReplayProblem(message: "The complete request body was released.")
            }
            body = try legacy.get()
            wire = nil
        }
        _ = try draft.validated()
    }

    func validate(_ action: RequestAction) throws {
        if action == .curl, let wire, wire.request.stored.bytes > Self.curlLimit {
            throw ReplayProblem(message: "The complete request exceeds the \(ByteSize.text(Self.curlLimit)) cURL limit. Use Save Body… to export it.")
        }
    }

    static func offMain<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await Mitten.offMain(operation)
    }

    private static func coding(_ headers: [Header], stored: String?) throws -> String? {
        let values = headers.filter { $0.name.lowercased() == "content-encoding" }.map { $0.value }
        let trim = CharacterSet(charactersIn: " \t")
        func tokens(_ header: String) -> [String] {
            header.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: trim).lowercased() }
        }
        let ambiguous = ReplayProblem(message: "The captured Content-Encoding does not unambiguously describe the complete request.")
        guard values.count <= 1, stored != "unrecognized" else { throw ambiguous }
        guard let value = values.first?.trimmingCharacters(in: trim), !value.isEmpty else {
            guard stored == nil else { throw ambiguous }
            return nil
        }
        let captured = tokens(value)
        guard captured.allSatisfy(ReplayDraft.token), let stored, captured == tokens(stored) else { throw ambiguous }
        return value
    }

    private var bindsRepresentation: Bool {
        headers.contains { header in
            let name = header.name.lowercased()
            return ["content-md5", "content-digest", "repr-digest", "digest", "signature", "signature-input",
                    "x-amz-content-sha256", "x-goog-content-sha256", "x-hub-signature", "x-hub-signature-256", "x-signature"].contains(name)
                || (name == "authorization" && ["aws4-", "signature ", "digest ", "oauth "].contains {
                    header.value.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix($0)
                })
        }
    }

    func loadDraft(from spool: BodySpool?) throws -> ReplayDraft {
        guard let wire else { return draft }
        let reader = try open(from: spool)
        var unchanged = draft
        var decoded = Data()
        var index = 0
        if !bindsRepresentation {
            do {
                let outcome = try BodyDecoder.decode(encoding: wire.coding, cap: Self.textLimit) {
                    guard index < reader.chunkCount else { return nil }
                    defer { index += 1 }
                    return try Self.readChunk(reader, index)
                } write: { decoded.append($0) }
                switch outcome.end {
                case .complete:
                    if let text = String(validating: decoded, as: UTF8.self) {
                        var editable = draft
                        do { try editable.useDecodedText(text); return editable }
                        catch { unchanged.wireReason = error.localizedDescription }
                    } else {
                        unchanged.wireReason = "The complete body is not UTF-8 text."
                    }
                case .capped:
                    unchanged.wireReason = "The decoded body exceeds the \(ByteSize.text(ReplayInput.textLimit)) editing limit."
                case .truncated:
                    unchanged.wireReason = "The captured content coding ends early."
                case .exhausted:
                    unchanged.wireReason = "The stacked content codings exceed the editing limit."
                }
            } catch let failure as BodyDecoder.Failure {
                unchanged.wireReason = failure.label
            }
        }
        for remaining in index..<reader.chunkCount { _ = try Self.readChunk(reader, remaining) }
        return unchanged
    }

    func open(from spool: BodySpool?) throws -> BodyReader {
        try Task.checkCancellation()
        guard let spool, let wire else { throw ReplayProblem(message: "The complete request is no longer available.") }
        let reader = try BodyLoader.open(wire.request, in: spool)
        guard reader.length == wire.request.stored.bytes else {
            throw ReplayProblem(message: "The complete request body does not match its captured length.")
        }
        return reader
    }

    static func readChunk(_ reader: BodyReader, _ index: Int) throws -> Data {
        try Task.checkCancellation()
        do { return try reader.chunk(index) }
        catch { throw ReplayProblem(message: "The complete request body could not be verified.") }
    }
}
