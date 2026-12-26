import Foundation
import Observation

/// A body's wire bytes: a verifying spool reader, or bytes in memory.
protocol WireSource {
    /// The number of wire bytes.
    var length: Int { get }
    /// The bytes in `range`, clamped to the body.
    func read(_ range: Range<Int>) throws -> Data
}

extension BodyReader: WireSource {}

/// Bytes in memory. For tests: the app reads wire bytes from the spool.
struct WireBytes: WireSource {
    let data: Data
    init(_ data: Data) { self.data = Data(data) }
    var length: Int { data.count }
    func read(_ range: Range<Int>) throws -> Data { data.subdata(in: range.clamped(to: 0..<data.count)) }
}

/// One complete body to read for the selected pane: its flow, its side and what the engine kept.
struct BodyRequest: Equatable, Sendable {
    let flowID: String
    let side: StoredRecord.Side
    let stored: StoredBody
    /// The message's Content-Type, for the media type and charset.
    let contentType: String?
    /// The preview's media type, when the headers do not have one.
    let mime: String?
    let harBody: MessageSnapshot.HARBody?

    var name: String { BodySpool.bodyName(flowID: flowID, side: side) }

    init(flowID: String, side: StoredRecord.Side, stored: StoredBody, contentType: String? = nil, mime: String? = nil,
         harBody: MessageSnapshot.HARBody? = nil) {
        self.flowID = flowID
        self.side = side
        self.stored = stored
        self.contentType = contentType
        self.mime = mime
        self.harBody = harBody
    }

    /// The body on disk, or nil when there is none to read: never kept, released or empty.
    init?(flowID: String, side: StoredRecord.Side, message: MessageSnapshot) {
        guard let stored = message.stored, stored.onDisk else { return nil }
        // A transfer cut short has no response headers; its stream preview kept the Content-Type.
        self.init(flowID: flowID, side: side, stored: stored, contentType: Self.contentType(of: message),
                  mime: message.body?.mime ?? message.streamPreview?.mime, harBody: message.harBody)
    }

    static func contentType(of message: MessageSnapshot) -> String? {
        if message.harBody != nil, let mime = message.body?.mime, !mime.isEmpty { return mime }
        let header = message.headers?.last { $0.name.caseInsensitiveCompare("content-type") == .orderedSame }?.value
        if message.headersTruncated == true {
            // The preview and stored record can see the last declaration beyond the retained prefix.
            return message.body?.contentType ?? message.stored?.contentType ?? message.streamPreview?.contentType ?? header
        }
        return header ?? message.streamPreview?.contentType ?? message.stored?.contentType
    }

    init?(flow: TrafficFlow, side: StoredRecord.Side) {
        self.init(flowID: flow.id, side: side, message: flow.message(side))
    }

    /// The media type, lowercased, and the declared charset, if any. Parameters are split outside quoted
    /// strings, so a quoted value containing `;` or `charset=` is not read as a parameter.
    var mediaType: (mime: String, charset: String?) {
        let type = Self.mediaType(of: contentType ?? mime)
        return (type.mime, harBody == .text ? "utf-8" : type.charset)
    }

    /// A Content-Type's media type, lowercased, and its charset, if any.
    static func mediaType(of value: String?) -> (mime: String, charset: String?) {
        let value = value ?? ""
        var parts = [""]
        var quoted = false
        var escaped = false
        for character in value {
            if character == ";", !quoted {
                parts.append("")
                continue
            }
            parts[parts.count - 1].append(character)
            if escaped { escaped = false }
            else if character == "\\", quoted { escaped = true }
            else if character == "\"" { quoted.toggle() }
        }
        let mime = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
        var charset: String?
        for parameter in parts.dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "charset", charset == nil else { continue }
            var name = pair[1].trimmingCharacters(in: .whitespaces)
            if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") { name = String(name.dropFirst().dropLast()) }
            charset = name.lowercased()
        }
        return (mime, charset?.isEmpty == true ? nil : charset)
    }
}

/// What the inspector shows of a complete body: decoded text in the declared charset, up to 4 MiB, or a
/// note that the body is binary.
struct BodyText: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case text(String)
        case binary
    }

    var content: Content
    /// Decoded bytes shown (or wire bytes, when shown as captured).
    var shown: Int
    /// The whole size when known: the decoded size counted within the read limit, or the wire size.
    var total: Int?
    /// When counting stopped at the read limit: the body is larger than this.
    var moreThan: Int?
    /// Why the wire bytes are shown instead of decoded ones.
    var fallback: String?
    /// The kept bytes end in the middle of a coded stream, as a kept prefix does.
    var cut = false
    /// Why text could not be shown.
    var charsetProblem: String?
    /// The engine kept the whole body. A kept prefix is never whole, however it decodes.
    var complete = true
    /// Decoding stopped on its work budget, so the decoded size is unknown.
    var exhausted = false

    /// The text is the whole decoded body, so JSON in it is formatted.
    var isWhole: Bool { complete && fallback == nil && !cut && !exhausted && moreThan == nil && total == shown }

    var text: String? {
        if case .text(let text) = content { return text }
        return nil
    }

    /// Full-body search uses decoded text and falls back to a retained preview if decoding failed.
    var searchText: String? {
        guard fallback == nil, let text, isWhole || !text.isEmpty else { return nil }
        return text
    }

    var label: String? {
        var parts: [String] = []
        if let fallback { parts.append(fallback + ": showing the body as captured") }
        if exhausted {
            parts.append("Decoding stopped: its stacked codings expand too far to read")
        } else if let moreThan {
            parts.append("Showing the first \(Self.size(shown)) of more than \(Self.size(moreThan))")
        } else if let total, shown < total {
            parts.append("Showing the first \(Self.size(shown)) of \(Self.size(total))")
        }
        if let charsetProblem { parts.append(charsetProblem) }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }

    static func size(_ bytes: Int) -> String {
        ByteSize.text(bytes)
    }
}

/// Bounded, cancellable reads of complete bodies for the inspector.
/// Reads run off the main thread, through `BodySpool.open`'s verifying reader, in steps of
/// at most 1 MiB, and stop as soon as their task is cancelled.
enum BodyLoader {
    /// Decoded text shown in the inspector.
    static let textLimit = 4 << 20
    /// Decoded bytes counted, past the text shown, to give the whole size.
    static let measureLimit = 64 << 20
    static let readStep = 1 << 20

    enum Problem: LocalizedError, Equatable {
        case missing, damaged, unreadable

        var errorDescription: String? {
            switch self {
            case .missing: "The complete body is no longer on disk"
            case .damaged: "The complete body on disk is damaged and was not shown"
            case .unreadable: "The complete body could not be read"
            }
        }
    }

    /// Reads, decodes and converts one body. Never on the main thread.
    static func load(_ request: BodyRequest, from spool: BodySpool) throws -> BodyText {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let source = try open(request, in: spool)
        guard source.length == request.stored.bytes else { throw Problem.damaged }
        return try load(request, source: source)
    }

    /// Runs `load` in a detached task, cancelled with the calling task.
    static func loadDetached(_ request: BodyRequest, _ spool: BodySpool) async throws -> BodyText {
        try await offMain { try load(request, from: spool) }
    }

    static func open(_ request: BodyRequest, in spool: BodySpool) throws -> BodyReader {
        do {
            return try spool.open(request.name)
        } catch let error as POSIXError where error.code == .ENOENT {
            // Released, or removed by the system's cleaner of old temporary files.
            throw Problem.missing
        } catch is BodyReader.Failure {
            throw Problem.damaged
        } catch {
            throw Problem.unreadable
        }
    }

    static func load(_ request: BodyRequest, source: WireSource, textLimit: Int = textLimit,
                     measureLimit: Int = measureLimit) throws -> BodyText {
        var kept = Data()
        func keep(_ piece: Data) {
            if kept.count < textLimit { kept.append(piece.prefix(textLimit - kept.count)) }
        }
        var fallback: String?
        var outcome: BodyDecoder.Outcome
        let identity = BodyDecoder.isIdentity(request.stored.encoding)
        do {
            outcome = try readThrough {
                try BodyDecoder.decode(encoding: request.stored.encoding, cap: identity ? textLimit : measureLimit,
                                       read: reads(source), write: keep)
            }
            // A body kept whole must decode to its end; only a kept prefix may stop mid-stream.
            if request.stored.complete, let coding = outcome.unfinished { throw BodyDecoder.Failure.incomplete(coding) }
        } catch let failure as BodyDecoder.Failure {
            // Shown as captured, with the reason.
            fallback = failure.label
            kept = Data()
            outcome = try readThrough {
                try BodyDecoder.decode(encoding: nil, cap: textLimit, read: reads(source), write: keep)
            }
        }
        var body = BodyText(content: .binary, shown: kept.count, fallback: fallback, complete: request.stored.complete)
        if identity || fallback != nil {
            body.total = source.length
        } else {
            switch outcome.end {
            case .complete: body.total = outcome.bytes
            case .capped: body.moreThan = measureLimit
            case .truncated:
                body.total = outcome.bytes
                body.cut = true
            case .exhausted:
                body.exhausted = true
            }
        }
        let partial = !body.isWhole
        switch text(kept, request: request, partial: partial) {
        case .success(let text): body.content = .text(text)
        case .failure(let problem): body.charsetProblem = problem.reason
        }
        return body
    }

    /// Spool reader failures become `Problem`s; everything else passes through.
    private static func readThrough<T>(_ work: () throws -> T) throws -> T {
        do {
            return try work()
        } catch is BodyReader.Failure {
            throw Problem.damaged
        }
    }

    /// Wire bytes in steps of at most `readStep`, checking for cancellation before each.
    static func reads(_ source: WireSource) -> () throws -> Data? {
        var offset = 0
        return {
            try Task.checkCancellation()
            guard offset < source.length else { return nil }
            let data = try source.read(offset..<min(source.length, offset + readStep))
            guard !data.isEmpty else { return nil }
            offset += data.count
            return data
        }
    }

    struct NotText: Error {
        var reason: String?
    }

    /// The body as text in its declared charset (UTF-8 when none is declared), or why it is not text.
    /// `partial`: the bytes may end in the middle of a character, which is dropped.
    static func text(_ data: Data, request: BodyRequest, partial: Bool) -> Result<String, NotText> {
        let (mime, charset) = request.mediaType
        guard request.harBody == .text || isText(mime) else { return .failure(NotText()) }
        var encoding = String.Encoding.utf8
        if let charset, TextCharset(charset) != .utf8 {
            let converted = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            guard converted != kCFStringEncodingInvalidId else {
                return .failure(NotText(reason: "Not shown as text: unsupported charset \(charset.prefix(40))"))
            }
            encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(converted))
        }
        // A whole body in a two- or four-byte encoding must be whole code units; Foundation would drop the rest.
        let unit = [String.Encoding.utf16, .utf16BigEndian, .utf16LittleEndian].contains(encoding) ? 2
            : [String.Encoding.utf32, .utf32BigEndian, .utf32LittleEndian].contains(encoding) ? 4 : 1
        if !partial, data.count % unit != 0 { return .failure(NotText()) }
        var text: String?
        for trim in 0...(partial ? 3 : 0) where text == nil && data.count >= trim {
            text = String(data: data.prefix(data.count - trim), encoding: encoding)
        }
        guard let text else { return .failure(NotText()) }
        // Without a declared media type, control characters other than tab and line breaks mean binary.
        if request.harBody != .text, mime.isEmpty, text.utf8.contains(where: { $0 < 32 && $0 != 9 && $0 != 10 && $0 != 13 }) {
            return .failure(NotText())
        }
        return .success(text)
    }

    /// The engine's rule for text previews, plus newline-delimited JSON.
    static func isText(_ mime: String) -> Bool {
        mime.isEmpty || mime.hasPrefix("text/") || mime.hasSuffix("+json") || mime.hasSuffix("+xml")
            || ["application/json", "application/graphql", "application/edn", "application/xml", "application/javascript",
                "application/x-www-form-urlencoded"].contains(mime)
            || StreamFormat.isNDJSON(mime)
    }
}
