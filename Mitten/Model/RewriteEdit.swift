import Foundation

/// One operation on a buffered web exchange. The engine checks applicability again before editing.
struct RewriteEdit: Codable, Sendable, Equatable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case header, query, json, status
    }

    enum Preview: Equatable, Sendable {
        case change(before: String?, after: String?)
        case unchanged(String)
        case unavailable(String)
    }

    static let nameLimit = 128
    static let valueLimit = 4096
    static let bodyLimit = 64 * 1024

    var phase: PausePhase
    var kind: Kind
    var name: String
    var value: String
    var remove: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.phase == rhs.phase && lhs.kind == rhs.kind && lhs.remove == rhs.remove
            && lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.value.utf8.elementsEqual(rhs.value.utf8)
    }

    private static let headerWhitespace = CharacterSet(charactersIn: " \t\u{00a0}")
    private static let wireWhitespace = CharacterSet(charactersIn: " \t")
    private static let protectedHeaders: Set<String> = ["x-real-ip", "x-http-method-override", "x-method-override", "x-http-method"]
    private static let protectedPrefixes = ["x-mitten-", "x-forwarded-", "x-original-", "x-rewrite-"]
    private static let bodyBindings: Set<String> = ["content-md5", "digest", "content-digest", "repr-digest",
                                                    "signature", "signature-input", "content-range"]

    private var allowedHeader: Bool {
        let lower = name.lowercased()
        return (3...Self.nameLimit).contains(name.utf8.count) && Header.isToken(name) && lower.hasPrefix("x-")
            && !Self.protectedHeaders.contains(lower) && !Self.protectedPrefixes.contains(where: lower.hasPrefix)
    }

    private static func allowsStatusRewrite(_ status: Int) -> Bool {
        (200...599).contains(status) && ![204, 205, 206, 304].contains(status)
    }

    private enum Operation {
        case header
        case query
        case json(pointer: [Data], replacement: RewriteJSON?)
        case status
    }

    func validate() throws {
        _ = try operation()
    }

    private func operation() throws -> Operation {
        guard !remove || value.isEmpty else { throw ReplayProblem(message: "Clear the value when removing a field.") }
        switch kind {
        case .header:
            guard allowedHeader else {
                throw ReplayProblem(message: "Enter a custom X- header name. Mitten and forwarding headers are reserved.")
            }
            guard value.unicodeScalars.count <= Self.valueLimit, Header.isValidValue(value),
                  value.utf8.elementsEqual(value.trimmingCharacters(in: Self.headerWhitespace).utf8) else {
                throw ReplayProblem(message: "Enter up to 4,096 Latin-1 characters on one line, with no surrounding whitespace.")
            }
            return .header
        case .query:
            guard phase == .request, (1...Self.nameLimit).contains(name.utf8.count),
                  name.utf8.allSatisfy(RewriteQuery.unreserved) else {
                throw ReplayProblem(message: "Enter a request query key using letters, digits, periods, underscores, hyphens or tildes.")
            }
            guard value.utf8.count <= Self.valueLimit else {
                throw ReplayProblem(message: "A query value can contain up to 4 KiB of UTF-8 text.")
            }
            return .query
        case .json:
            guard name.utf8.count <= Self.valueLimit, let pointer = Self.parsePointer(name),
                  pointer.count <= JSONLimits.depth else {
                throw ReplayProblem(message: "Enter a JSON Pointer to an object member, such as /features/enabled.")
            }
            return .json(pointer: pointer, replacement: remove ? nil : try Self.parseJSON(value))
        case .status:
            guard phase == .response, name.isEmpty, !remove, let status = Int(value), String(status) == value,
                  Self.allowsStatusRewrite(status) else {
                throw ReplayProblem(message: "Enter a response status from 200 to 599, excluding 204, 205, 206 and 304.")
            }
            return .status
        }
    }

    /// JSON Pointer's escapes are ordered tokens, so `~01` resolves to a literal `~1` key.
    private static func parsePointer(_ spelling: String) -> [Data]? {
        let bytes = spelling.utf8
        guard bytes.first == 47 else { return nil }
        var path: [Data] = []
        for token in bytes.dropFirst().split(separator: 47, omittingEmptySubsequences: false) {
            var current = Data()
            var remainder = token.makeIterator()
            while let byte = remainder.next() {
                if byte != 126 {
                    current.append(byte)
                } else {
                    switch remainder.next() {
                    case 48: current.append(126)
                    case 49: current.append(47)
                    default: return nil
                    }
                }
            }
            path.append(current)
        }
        return path
    }

    private static func parseJSON(_ text: String, pointer: [Data] = []) throws -> RewriteJSON {
        guard text.utf8.count <= bodyLimit else {
            throw ReplayProblem(message: "JSON rewrites require at most 64 KiB of UTF-8 JSON.")
        }
        do {
            return try RewriteJSON(text, pointer: pointer)
        } catch HARImport.Problem.invalid(let offset, let reason) {
            throw ReplayProblem(message: "Invalid JSON near byte \(offset + 1). \(reason)")
        }
    }

    /// Uses only the chosen phase's sample. The caller can run this off the main actor to read kept bodies.
    func preview(of flow: TrafficFlow, spool: BodySpool?, availability: CompleteBodies) throws -> Preview {
        let operation = try operation()
        let message = phase == .request ? flow.request : flow.response
        guard flow.tunnel == nil, !flow.importedFromHAR, !flow.isLocallySent, flow.replayOf == nil,
              let method = flow.method, !flow.methodTruncated, method.uppercased() != "CONNECT",
              let url = flow.copyableURL, SavedRule.Match.validExactURL(url) else {
            return .unavailable("Select a complete captured HTTP or HTTPS exchange.")
        }
        guard let requestHeaders = flow.request.headers, flow.request.headersTruncated != true,
              requestHeaders.first(named: "upgrade") == nil, !requestHeaders.connectionNominated.contains("upgrade") else {
            return .unavailable("The original request headers are incomplete or the connection upgraded.")
        }
        guard message.streamPreview == nil, phase != .request || flow.requestStreamed != true else {
            return .unavailable("This message was streamed.")
        }
        guard !flow.interrupted, flow.error == nil, message.body != nil || message.stored?.complete == true,
              flow.mappedOrigin == nil, flow.mocked != true, !flow.hasPreparedMock else {
            return .unavailable("The complete buffered message is unavailable.")
        }
        guard let headers = message.headers, message.headersTruncated != true else {
            return .unavailable("The complete message headers are unavailable.")
        }
        if phase == .response {
            guard let status = flow.status, (200...599).contains(status), headers.first(named: "upgrade") == nil,
                  !headers.connectionNominated.contains("upgrade") else {
                return .unavailable("The original response is informational or upgrades the connection.")
            }
        }
        guard message.trailers?.isEmpty != false, message.trailersTruncated != true,
              headers.first(named: "trailer") == nil else {
            return .unavailable("The message has trailers.")
        }

        switch operation {
        case .header:
            return headerPreview(headers)
        case .query:
            return RewriteQuery.preview(url: url, key: name, value: remove ? nil : value)
        case .json(let pointer, let replacement):
            return try jsonPreview(flow: flow, message: message, headers: headers, spool: spool,
                                   availability: availability, pointer: pointer, replacement: replacement)
        case .status:
            guard method.uppercased() != "HEAD", let status = flow.status, Self.allowsStatusRewrite(status),
                  headers.first(named: "content-range") == nil else {
                return .unavailable("The original response carries a range or uses a bodyless status or method.")
            }
            return Self.difference(String(status), value)
        }
    }

    private func headerPreview(_ headers: [Header]) -> Preview {
        let key = name.lowercased()
        guard !headers.connectionNominated.contains(key) else { return .unavailable("The connection controls this header.") }
        let original = headers.filter { $0.name.lowercased() == key }
        guard original.count <= 1 else { return .unavailable("The header occurs more than once.") }
        let before = original.first?.value
        if remove {
            guard before != nil else { return .unavailable("That header does not exist.") }
            return Self.difference(before, nil)
        }
        // The engine applies an edit only if it can emit complete headers in the final capture.
        let currentBytes = headers.reduce(0) { $0 + $1.name.unicodeScalars.count + $1.value.unicodeScalars.count + 8 }
        let addedBytes = value.unicodeScalars.count + (before.map { -$0.unicodeScalars.count } ?? name.utf8.count + 8)
        guard currentBytes + addedBytes <= 16 * 1024, before != nil || headers.count < MessageLimits.headerCount else {
            return .unavailable("The edited headers would exceed the capture limit.")
        }
        return Self.difference(before, value)
    }

    private func jsonPreview(flow: TrafficFlow, message: MessageSnapshot, headers: [Header], spool: BodySpool?,
                             availability: CompleteBodies, pointer: [Data], replacement: RewriteJSON?) throws -> Preview {
        guard !headers.contains(where: { Self.bodyBindings.contains($0.name.lowercased()) }) else {
            return .unavailable("The body has range, digest or signature headers.")
        }
        if phase == .response {
            guard flow.status != 206, headers.first(named: "etag") == nil, headers.first(named: "last-modified") == nil else {
                return .unavailable("The response is partial or has cache validators.")
            }
        }
        let types = headers.filter { $0.name.lowercased() == "content-type" }
        let type = types.first?.value ?? ""
        let media = String(decoding: type.utf8.prefix { $0 != 59 }, as: UTF8.self)
            .trimmingCharacters(in: Self.wireWhitespace).lowercased()
        let jsonSubtype = media.hasPrefix("application/") && media.hasSuffix("+json")
            && Header.isToken(String(media.dropFirst("application/".count).dropLast("+json".count)))
        guard types.count == 1, media == "application/json" || jsonSubtype,
              let charset = try? TextCharset(declared: ReplayDraft.charset(type)), charset == .utf8 else {
            return .unavailable("The message needs one UTF-8 JSON Content-Type.")
        }
        let codings = headers.filter { $0.name.lowercased() == "content-encoding" }
        func isIdentity(_ coding: String) -> Bool {
            coding.trimmingCharacters(in: Self.wireWhitespace).lowercased() == "identity"
        }
        guard codings.count <= 1, codings.first.map({ isIdentity($0.value) }) ?? true,
              message.stored?.encoding.map(isIdentity) ?? true else {
            return .unavailable("The JSON body is encoded.")
        }
        guard (message.stored?.bytes ?? message.body?.byteCount ?? 0) <= Self.bodyLimit else {
            return .unavailable("The JSON body exceeds 64 KiB.")
        }
        let source = phase == .request ? BodySource(requestOf: flow, spool: spool, availability: availability)
            : BodySource(flow, spool: spool, availability: availability)
        if case .retained = source, message.body?.replayUTF8 != true {
            return .unavailable("The captured preview does not establish complete UTF-8 bytes.")
        }
        let loaded = try source.load()
        guard case .text(let text) = loaded else { return .unavailable(loaded.label) }
        guard Self.validFraming(headers, bytes: text.utf8.count) else {
            return .unavailable("The JSON body length does not match the message framing.")
        }
        let document: RewriteJSON
        do {
            document = try Self.parseJSON(text, pointer: pointer)
        } catch let problem as ReplayProblem {
            return .unavailable(problem.message)
        }
        guard let member = document.member else { return .unavailable("That object member does not exist.") }
        if let replacement {
            guard document.byteCount - member.count + replacement.root.count <= Self.bodyLimit else {
                return .unavailable("The edited JSON body would exceed 64 KiB.")
            }
            guard pointer.count + replacement.depth <= JSONLimits.depth else {
                return .unavailable("The edited JSON would exceed \(JSONLimits.depth) levels of nesting.")
            }
        }
        return Self.difference(document.text(in: member), replacement?.rootText)
    }

    private static func validFraming(_ headers: [Header], bytes: Int) -> Bool {
        let transfers = headers.filter { $0.name.lowercased() == "transfer-encoding" }
        let lengths = headers.filter { $0.name.lowercased() == "content-length" }
        if !transfers.isEmpty {
            return transfers.count == 1 && lengths.isEmpty
                && transfers[0].value.trimmingCharacters(in: wireWhitespace).lowercased() == "chunked"
        }
        guard lengths.count <= 1 else { return false }
        guard let length = lengths.first?.value.utf8 else { return true }
        guard !length.isEmpty, length.allSatisfy({ (48...57).contains($0) }) else { return false }
        let digits = length.drop(while: { $0 == 48 })
        return digits.isEmpty ? bytes == 0 : digits.elementsEqual(String(bytes).utf8)
    }

    fileprivate static func difference(_ before: String?, _ after: String?) -> Preview {
        if let before, let after, before.utf8.elementsEqual(after.utf8) {
            return .unchanged("The value already matches.")
        }
        return .change(before: before, after: after)
    }
}

private enum RewriteQuery {
    static func unreserved(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || "-._~".utf8.contains(byte)
    }

    private static let delimiters = Set("!$&'()*+,=:@/?".utf8)

    /// Validate escapes in the entire query, leaving both its keys and values in their original spelling.
    private static func valid(_ bytes: ArraySlice<UInt8>) -> Bool {
        var remaining = bytes.makeIterator()
        while let byte = remaining.next() {
            if byte == 37 {
                guard let high = remaining.next(), let low = remaining.next(),
                      JSONBytes.hexDigit(high) != nil, JSONBytes.hexDigit(low) != nil else { return false }
            } else if !unreserved(byte) && !delimiters.contains(byte) {
                return false
            }
        }
        return true
    }

    private static func decoded(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var result: [UInt8] = []
        var remaining = bytes.makeIterator()
        while let byte = remaining.next() {
            if byte == 37, let high = remaining.next().flatMap(JSONBytes.hexDigit),
               let low = remaining.next().flatMap(JSONBytes.hexDigit) {
                result.append(high * 16 + low)
            } else {
                result.append(byte)
            }
        }
        return result
    }

    private static func encoded(_ value: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = [61]
        for byte in value.utf8 {
            if unreserved(byte) { result.append(byte) }
            else { result.append(contentsOf: [37, hex[Int(byte >> 4)], hex[Int(byte & 15)]]) }
        }
        return String(decoding: result, as: UTF8.self)
    }

    static func preview(url: String, key: String, value: String?) -> RewriteEdit.Preview {
        let bytes = Array(url.utf8)
        guard let separator = bytes.firstIndex(of: 63) else { return .unavailable("That query key does not exist.") }
        let query = bytes[(separator + 1)...]
        guard valid(query) else { return .unavailable("The original query contains invalid URL characters or escapes.") }
        var original: ArraySlice<UInt8>?
        for pair in query.split(separator: 38, omittingEmptySubsequences: false) {
            let keyEnd = pair.firstIndex(of: 61) ?? pair.endIndex
            guard decoded(pair[..<keyEnd]).elementsEqual(key.utf8) else { continue }
            guard original == nil else { return .unavailable("The query key occurs more than once.") }
            original = pair[keyEnd...]
        }
        guard let original else { return .unavailable("That query key does not exist.") }
        guard original.count <= RewriteEdit.bodyLimit else { return .unavailable("The original query value exceeds 64 KiB.") }
        return RewriteEdit.difference(String(decoding: original, as: UTF8.self), value.map(encoded))
    }
}

/// Retain byte ranges for the original value and the one selected member. Validate all object keys without
/// normalizing numbers, strings or insignificant whitespace, including siblings of the selected member.
private struct RewriteJSON {
    let bytes: [UInt8]
    let root: Range<Int>
    let member: Range<Int>?
    let depth: Int

    var byteCount: Int { bytes.count }
    var rootText: String { text(in: root) }
    func text(in range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }

    init(_ text: String, pointer: [Data]) throws {
        var reader = HARJSON(preview: text)
        _ = try reader.nextValueByte()
        let start = reader.offset
        var scan = Scan(pointer: pointer)
        try scan.read(&reader, depth: 0, path: 0)
        root = start..<reader.offset
        try reader.verifyEnd()
        bytes = Array(text.utf8)
        member = scan.member
        depth = scan.maxDepth
    }

    private struct Scan {
        let pointer: [Data]
        var member: Range<Int>?
        var maxDepth = 0

        mutating func read(_ reader: inout HARJSON, depth: Int, path: Int?) throws {
            try Task.checkCancellation()
            switch try reader.nextValueByte() {
            case 123:
                maxDepth = max(maxDepth, depth + 1)
                var seen: Set<Data> = []
                try reader.objectMembers { reader, key in
                    guard seen.insert(key).inserted else { throw reader.problem("Duplicate object key.") }
                    _ = try reader.nextValueByte()
                    let start = reader.offset
                    let next = path.flatMap { $0 < pointer.count && pointer[$0] == key ? $0 + 1 : nil }
                    try read(&reader, depth: depth + 1, path: next)
                    if next == pointer.count { member = start..<reader.offset }
                }
            case 91:
                maxDepth = max(maxDepth, depth + 1)
                try reader.array { try read(&$0, depth: depth + 1, path: nil) }
            default:
                try reader.skipValue()
            }
        }
    }
}
