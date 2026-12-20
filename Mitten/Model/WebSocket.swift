import Foundation

struct WebSocketEvent: Codable, Equatable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case open, text, binary, close
    }

    static let payloadLimit = 16 * 1024
    static let reasonLimit = 512

    let kind: Kind
    let sequence: Int
    let timestamp: Double
    let fromClient: Bool?
    let byteCount: Int?
    let originalByteCount: Int?
    let payload: Data?
    let code: Int?
    let reason: String?
    let injected: Bool?
    let edited: Bool?
    let dropped: Bool?

    init(kind: Kind, sequence: Int, timestamp: Double, fromClient: Bool? = nil, byteCount: Int? = nil,
         payload: Data? = nil, code: Int? = nil, reason: String? = nil, injected: Bool? = nil,
         edited: Bool? = nil, dropped: Bool? = nil, originalByteCount: Int? = nil) {
        self.kind = kind
        self.sequence = sequence
        self.timestamp = timestamp
        self.fromClient = fromClient
        self.byteCount = byteCount
        self.originalByteCount = originalByteCount
        self.payload = payload
        self.code = code
        self.reason = reason
        self.injected = injected
        self.edited = edited
        self.dropped = dropped
    }

    var id: Int { sequence }
    var isData: Bool { kind == .text || kind == .binary }
    var payloadBytes: Int { payload?.count ?? 0 }
    var isTruncated: Bool { (byteCount ?? 0) > payloadBytes }

    var canResend: Bool {
        guard isData, isValid, !isTruncated, let payload else { return false }
        return kind == .binary || String(validating: payload, as: UTF8.self) != nil
    }

    var isValid: Bool {
        guard Self.isValidTimestamp(timestamp) else { return false }
        if let originalByteCount, edited != true || !(0...Self.payloadLimit).contains(originalByteCount) { return false }
        switch kind {
        case .open:
            return sequence == 0 && fromClient == nil && byteCount == nil && payload == nil
                && code == nil && reason == nil && injected == nil && edited == nil && dropped == nil
        case .text, .binary:
            guard (1..<Int.max).contains(sequence), fromClient != nil, let byteCount, byteCount >= 0,
                  let payload else { return false }
            return payload.count == min(byteCount, Self.payloadLimit) && code == nil && reason == nil
        case .close:
            return sequence > 0 && byteCount == nil && payload == nil
                && (code.map { (0...65535).contains($0) } ?? true) && (reason?.utf8.count ?? 0) <= Self.reasonLimit
                && injected == nil && edited == nil && dropped == nil
        }
    }

    static func isValidTimestamp(_ value: Double) -> Bool { (0..<253_402_300_800).contains(value) }
}

struct WebSocketHistory: Codable, Equatable, Sendable {
    static let flowMessageLimit = 256
    static let flowByteLimit = 1024 * 1024
    static let sessionMessageLimit = 4096
    static let sessionByteLimit = 8 * 1024 * 1024

    let opened: WebSocketEvent
    private(set) var messages: [WebSocketEvent] = []
    private(set) var closed: WebSocketEvent?
    /// Lost sequence numbers and previews released under retention pressure.
    private(set) var omitted = 0
    private(set) var ended = false
    private(set) var payloadBytes = 0

    // Within one connection messages are immutable, appended in sequence and evicted
    // from the front. Comparing these fields avoids walking the message payloads.
    struct Revision: Equatable, Sendable {
        let last: Int?
        let omitted: Int
        let ended: Bool
    }

    var revision: Revision { .init(last: messages.last?.sequence, omitted: omitted, ended: ended) }

    private enum CodingKeys: CodingKey { case opened, messages, closed, omitted, ended }

    init?(opened: WebSocketEvent) {
        guard opened.kind == .open, opened.isValid else { return nil }
        self.opened = opened
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        opened = try fields.decode(WebSocketEvent.self, forKey: .opened)
        closed = try fields.decodeIfPresent(WebSocketEvent.self, forKey: .closed)
        omitted = try fields.decode(Int.self, forKey: .omitted)
        ended = try fields.decode(Bool.self, forKey: .ended)
        var entries = try fields.nestedUnkeyedContainer(forKey: .messages)
        while !entries.isAtEnd {
            guard messages.count < Self.flowMessageLimit else { throw CaptureFileError.invalid }
            let entry = try entries.decode(WebSocketEvent.self)
            guard entry.isValid, entry.isData, entry.sequence > (messages.last?.sequence ?? 0),
                  entry.payloadBytes <= Self.flowByteLimit - payloadBytes else { throw CaptureFileError.invalid }
            messages.append(entry)
            payloadBytes += entry.payloadBytes
        }
        let (count, overflow) = omitted.addingReportingOverflow(messages.count)
        guard opened.isValid, opened.kind == .open, omitted >= 0, !overflow, count < Int.max,
              (messages.last?.sequence ?? 0) <= count else { throw CaptureFileError.invalid }
        if let closed {
            guard ended, closed.isValid, closed.kind == .close, closed.sequence == count + 1
            else { throw CaptureFileError.invalid }
        }
    }

    @discardableResult
    mutating func append(_ event: WebSocketEvent) -> Bool {
        guard !ended, event.isValid, event.sequence > messages.count + omitted else { return false }
        if event.kind == .close {
            omitted = event.sequence - messages.count - 1
            closed = event
            end()
        } else {
            messages.append(event)
            payloadBytes += event.payloadBytes
            omitted = event.sequence - messages.count
            discardOldest(bytesOver: payloadBytes - Self.flowByteLimit, messagesOver: messages.count - Self.flowMessageLimit)
        }
        return true
    }

    mutating func end() { ended = true }

    mutating func discardOldest(bytesOver: Int, messagesOver: Int) {
        guard bytesOver > 0 || messagesOver > 0 else { return }
        var discardedBytes = 0
        var discarded = 0
        for message in messages {
            if discardedBytes >= bytesOver && discarded >= messagesOver { break }
            discardedBytes += message.payloadBytes
            discarded += 1
        }
        messages.removeFirst(discarded)
        payloadBytes -= discardedBytes
        omitted += discarded
    }

    var estimatedSize: Int {
        // Base64 groups bytes in threes, with up to two padding bytes per preview.
        384 + messages.count * 192 + (payloadBytes + 2 * messages.count) * 4 / 3
            + (closed?.reason?.utf8.count ?? 0) * 6
    }
}

extension WebSocketEvent {
    /// Both the capture limit and the shorter row preview are byte limits. Omit an
    /// incomplete trailing scalar from presentation and search without changing the bytes.
    func retainedText(limit: Int = WebSocketEvent.payloadLimit) -> String {
        guard let payload, !payload.isEmpty else { return "" }
        var end = payload.startIndex + min(limit, payload.count)
        if isTruncated || end < payload.endIndex {
            var start = end - 1
            while start > payload.startIndex, end - start < 4, payload[start] & 0xc0 == 0x80 {
                start -= 1
            }
            if let width = UTF8Bytes.width(lead: payload[start]), width > end - start { end = start }
        }
        return String(decoding: payload[..<end], as: UTF8.self)
    }
}
