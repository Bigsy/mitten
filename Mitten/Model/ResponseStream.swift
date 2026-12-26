import Foundation

enum StreamFormat: String, Codable, Sendable {
    case sse, ndjson

    var title: String {
        switch self {
        case .sse: "Server-sent events"
        case .ndjson: "Newline-delimited JSON"
        }
    }

    static func isNDJSON(_ mime: String) -> Bool {
        ["application/x-ndjson", "application/ndjson", "application/jsonl"].contains(mime)
    }

    static func of(_ message: MessageSnapshot) -> Self? {
        let type = BodyRequest.mediaType(of: BodyRequest.contentType(of: message)
                                         ?? message.body?.mime ?? message.streamPreview?.mime)
        guard type.charset == nil || ["utf-8", "utf8"].contains(type.charset ?? "") else { return nil }
        if type.mime == "text/event-stream" { return .sse }
        return isNDJSON(type.mime) ? .ndjson : nil
    }
}

/// The bridge's absolute, rolling byte window of a response's stream. Independent of body capture.
struct StreamWindow: Codable, Equatable, Sendable {
    static let limit = 32 * 1024

    let format: StreamFormat
    let offset: Int
    let data: Data

    var isValid: Bool {
        offset >= 0 && (1...Self.limit).contains(data.count) && offset <= Int.max - data.count
    }
}

/// Mandatory terminal evidence on a response/error. The count describes bytes actually seen, so
/// an optional window lost under pressure cannot silently look like the end of the stream.
struct StreamEnd: Codable, Equatable, Sendable {
    let format: StreamFormat
    let byteCount: Int

    var isValid: Bool { byteCount >= 0 }
}

/// Only the most recent contiguous bytes are retained. A released window keeps its high-water mark
/// so a stale delivery cannot restore bytes that were evicted.
struct StreamHistory: Equatable, Sendable {
    let format: StreamFormat
    private(set) var offset: Int
    private(set) var data: Data
    private(set) var skippedUpdates = false
    private(set) var released = false
    private(set) var terminalByteCount: Int?

    init(_ window: StreamWindow) {
        format = window.format
        offset = window.offset
        data = Data(window.data)
    }

    init(_ terminal: StreamEnd) {
        format = terminal.format
        offset = 0
        data = Data()
        terminalByteCount = terminal.byteCount
    }

    var end: Int { offset + data.count }

    mutating func finish(_ terminal: StreamEnd) -> Bool {
        guard terminal.isValid, terminal.format == format, terminal.byteCount >= end,
              terminalByteCount == nil else { return false }
        terminalByteCount = terminal.byteCount
        return true
    }

    /// A complete identity-coded spool record can also establish the ending offset, for older engines.
    func expectedEnd(stored: StoredBody?) -> Int? {
        if let terminalByteCount { return terminalByteCount }
        guard let stored, stored.complete, stored.urlSessionDelivered != true,
              BodyDecoder.isIdentity(stored.encoding), stored.bytes >= end else { return nil }
        return stored.bytes
    }

    func canReadTail(stored: StoredBody?) -> Bool {
        guard let stored, stored.onDisk, stored.urlSessionDelivered != true,
              BodyDecoder.isIdentity(stored.encoding),
              let expected = expectedEnd(stored: stored), expected == stored.bytes else { return false }
        return data.isEmpty || expected > end
    }

    mutating func append(_ window: StreamWindow) -> Bool {
        guard terminalByteCount == nil, window.isValid, format == window.format,
              window.offset + window.data.count > end else { return false }
        let oldEnd = end
        let incoming = Data(window.data)
        if window.offset > oldEnd {
            skippedUpdates = true
        } else if !data.isEmpty {
            let start = max(offset, window.offset)
            let oldOverlap = data[(start - offset)..<(oldEnd - offset)]
            let newOverlap = incoming[(start - window.offset)..<(oldEnd - window.offset)]
            guard oldOverlap.elementsEqual(newOverlap) else { return false }
        }
        if data.isEmpty || window.offset > oldEnd || window.offset < offset {
            offset = window.offset
            data = incoming
        } else {
            data.append(incoming.dropFirst(oldEnd - window.offset))
        }
        if data.count > StreamWindow.limit {
            let drop = data.count - StreamWindow.limit
            offset += drop
            data = Data(data.suffix(StreamWindow.limit))
        }
        released = false
        return true
    }

    mutating func release() {
        offset = end
        data = Data()
        released = true
    }
}

/// A line-oriented inspection of a bounded UTF-8 byte range. IDs are byte positions, so overlapping
/// deliveries keep the same identities. Fragments at unknown boundaries never become records.
struct StreamTranscript: Equatable, Sendable {
    struct Record: Equatable, Identifiable, Sendable {
        enum Kind: Equatable, Sendable {
            case event, fields, comment, json, invalidJSON, jsonLimit
        }

        let id: Int
        var kind: Kind
        var text: String? = nil
        var event: String? = nil
        var eventID: String? = nil
        var eventIDOffset: Int? = nil
        var retry: String? = nil
        var comments: [String] = []
        var invalidUTF8 = false
    }

    struct VerifiedTail: Equatable, Sendable {
        let offset: Int
        let data: Data

        static func read(_ request: BodyRequest, from spool: BodySpool) throws -> Self {
            let reader = try BodyLoader.open(request, in: spool)
            guard reader.length == request.stored.bytes else { throw BodyLoader.Problem.damaged }
            let start = max(0, reader.length - StreamWindow.limit)
            let bytes = try reader.read(start..<reader.length)
            guard bytes.count == reader.length - start else { throw BodyLoader.Problem.damaged }
            return Self(offset: start, data: bytes)
        }
    }

    static let recordLimit = 400
    static let bodyLimit = BodyPreview.limit
    var records: [Record] = []
    var omittedRecords = 0
    var partialTail: String?
    var missingPrefix = false

    /// The first position that can safely start a record after a rolling window dropped its prefix.
    private static func firstBoundary(format: StreamFormat, bytes: [UInt8], offset: Int) -> Int? {
        if offset == 0 { return bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0 }
        var start = 0
        var first = true
        while start < bytes.count {
            guard let delimiter = bytes[start...].firstIndex(where: { $0 == 10 || $0 == 13 }) else { return nil }
            var next = delimiter + 1
            if bytes[delimiter] == 13, next < bytes.count, bytes[next] == 10 { next += 1 }
            // The first apparent line may begin midway through text or CRLF.
            if format == .ndjson || (!first && start == delimiter) { return next }
            first = false
            start = next
        }
        return nil
    }

    /// During an off-main parse, keep visible records whose complete byte ranges still exist in
    /// the new contiguous window. An inherited ID from discarded bytes must not survive it.
    func retainedOverlap(from previous: StreamHistory, to current: StreamHistory) -> Self? {
        guard previous.format == current.format, current.offset >= previous.offset,
              current.offset < previous.end, current.end >= previous.end else { return nil }
        let overlap = previous.end - current.offset
        guard previous.data.suffix(overlap).elementsEqual(current.data.prefix(overlap)),
              let boundary = Self.firstBoundary(format: current.format, bytes: Array(current.data), offset: current.offset)
        else { return nil }
        let start = current.offset + boundary
        var projection = Self(missingPrefix: current.offset > 0)
        projection.records = records.compactMap { record in
            guard record.id >= start else { return nil }
            var record = record
            if let origin = record.eventIDOffset, origin < start {
                record.eventID = nil
                record.eventIDOffset = nil
            }
            return record
        }
        // A previous unterminated tail may have become a complete record in the new bytes.
        if previous.offset == current.offset, previous.end == current.end { projection.partialTail = partialTail }
        if previous.offset == current.offset { projection.omittedRecords = omittedRecords }
        return projection.records.isEmpty && projection.partialTail == nil ? nil : projection
    }

    static func parse(format: StreamFormat, data: Data, offset: Int = 0) -> Self {
        var result = Self(missingPrefix: offset > 0)
        let bytes = Array(data)
        guard let boundary = firstBoundary(format: format, bytes: bytes, offset: offset) else { return result }
        var start = boundary
        var groupStart = boundary
        var hasFields = false
        var fields = Record(id: offset + boundary, kind: .fields)
        var lastID: String?
        var lastIDOffset: Int?
        var dataLines: [String] = []

        func append(_ record: Record) {
            result.records.append(record)
            if result.records.count == recordLimit * 2 {
                result.records.removeFirst(recordLimit)
                result.omittedRecords += recordLimit
            }
        }

        while start < bytes.count {
            if Task.isCancelled { return result }
            guard let delimiter = bytes[start...].firstIndex(where: { $0 == 10 || $0 == 13 }) else { break }
            let line = bytes[start..<delimiter]
            var next = delimiter + 1
            if bytes[delimiter] == 13, next < bytes.count, bytes[next] == 10 { next += 1 }
            let lineStart = start
            start = next

            let decoded = String(bytes: line, encoding: .utf8)
            let text = decoded ?? String(decoding: line, as: UTF8.self)
            if format == .ndjson {
                guard !line.allSatisfy({ $0 == 32 || $0 == 9 }) else { continue }
                let kind: Record.Kind
                if decoded == nil {
                    kind = .invalidJSON
                } else {
                    switch JSONFormatter.parse(text, tokenLimit: 0, outputLimit: bodyLimit) {
                    case .success: kind = .json
                    case .failure(.limit): kind = .jsonLimit
                    case .failure: kind = .invalidJSON
                    }
                }
                append(Record(id: offset + lineStart, kind: kind, text: text, invalidUTF8: decoded == nil))
                continue
            }

            if line.isEmpty {
                if hasFields {
                    if let id = fields.eventID {
                        lastID = id
                        lastIDOffset = fields.eventIDOffset
                    }
                    if fields.kind == .event {
                        fields.eventID = lastID
                        fields.eventIDOffset = lastIDOffset
                        fields.event = fields.event.flatMap { $0.isEmpty ? nil : $0 } ?? "message"
                        fields.text = dataLines.joined(separator: "\n")
                    }
                    append(fields)
                }
                groupStart = next
                fields = Record(id: offset + next, kind: .fields)
                hasFields = false
                dataLines.removeAll(keepingCapacity: true)
                continue
            }

            let separator = line.firstIndex(of: 58)
            let name = line[..<(separator ?? line.endIndex)]
            var valueStart = separator.map { $0 + 1 } ?? line.endIndex
            if valueStart < line.endIndex, line[valueStart] == 32 { valueStart += 1 }
            let value = String(decoding: line[valueStart...], as: UTF8.self)
            fields.invalidUTF8 = fields.invalidUTF8 || decoded == nil
            if separator == line.startIndex {
                if hasFields {
                    fields.comments.append(value)
                } else {
                    // Standalone heartbeat comments have no dispatch boundary; show each complete line.
                    append(Record(id: offset + lineStart, kind: .comment, comments: [value], invalidUTF8: decoded == nil))
                    groupStart = next
                    fields = Record(id: offset + next, kind: .fields)
                }
            } else if name.elementsEqual("data".utf8) {
                dataLines.append(value)
                fields.kind = .event
                hasFields = true
            } else if name.elementsEqual("event".utf8) {
                fields.event = value
                hasFields = true
            } else if name.elementsEqual("id".utf8), !line[valueStart...].contains(0) {
                fields.eventID = value
                fields.eventIDOffset = offset + lineStart
                hasFields = true
            } else if name.elementsEqual("retry".utf8), !value.isEmpty,
                      value.utf8.allSatisfy({ (48...57).contains($0) }) {
                fields.retry = value
                hasFields = true
            }
        }

        let tail = format == .sse ? groupStart : start
        if tail < bytes.count {
            result.partialTail = String(decoding: bytes[tail...], as: UTF8.self)
        }
        if result.records.count > recordLimit {
            let count = result.records.count - recordLimit
            result.records.removeFirst(count)
            result.omittedRecords += count
        }
        return result
    }
}
