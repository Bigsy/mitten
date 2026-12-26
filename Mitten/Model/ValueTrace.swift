import Foundation

/// Finds a value in the retained traffic. Hits carry locations and counts only.
enum ValueTrace {
    enum Location: Equatable, Sendable {
        case url, requestHeader(Int), responseHeader(Int), requestBody, responseBody
        case webSocket(sequence: Int, fromClient: Bool)
    }

    struct Hit: Equatable, Sendable {
        let flowID: String
        let location: Location
        let timestamp: Double?
        let count: Int
    }

    struct Result: Sendable {
        var hits: [Hit] = []
        var partial = 0
        var unavailable = 0
        var skipped = 0
        var limited = false
    }

    static let hitLimit = 1_000
    private static let identifier = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        .union(CharacterSet(charactersIn: "-_"))

    private enum TextFormat { case plain, json, jsonLines, inferredJSON }

    static func scan(_ value: String, flows: [TrafficFlow], spools: [String: BodySpool]) throws -> Result {
        dispatchPrecondition(condition: .notOnQueue(.main))
        try Task.checkCancellation()
        guard !value.isEmpty else { return Result() }
        var scan = Scan(value: value)
        for flow in flows {
            try Task.checkCancellation()
            try autoreleasepool { try scan.flow(flow, spool: spools[flow.id]) }
        }
        try Task.checkCancellation()
        return scan.finish()
    }

    private struct Scan {
        private struct Candidate {
            let hit: Hit
            let order: Int
        }

        let value: String
        private var result = Result()
        private var candidates: [Candidate] = []
        private var order = 0

        init(value: String) { self.value = value }

        mutating func flow(_ flow: TrafficFlow, spool: BodySpool?) throws {
            guard flow.tunnel == nil else { result.skipped += 1; return }
            if let raw = flow.url, let url = Self.decodeURL(raw, whole: !flow.urlTruncated) {
                try search(url, whole: !flow.urlTruncated, id: flow.id, location: .url, time: flow.started)
            } else {
                countUnavailable()
            }
            for side in StoredRecord.Side.allCases {
                try Task.checkCancellation()
                let message = flow.message(side)
                let request = side == .request
                let time = request ? flow.started : flow.ended
                if message.headersTruncated == true { result.partial += 1 }
                for (index, header) in (message.headers ?? []).enumerated() {
                    let location: Location = request ? .requestHeader(index + 1) : .responseHeader(index + 1)
                    try search(header.value, whole: true, id: flow.id, location: location, time: time)
                }
                try autoreleasepool {
                    switch try FullBodySearch.body(flow, side: side, spool: spool) {
                    case .text(let text, let whole):
                        try search(text, whole: whole, id: flow.id, location: request ? .requestBody : .responseBody,
                                   time: time, format: Self.format(of: message))
                    case .unavailable: countUnavailable()
                    case .skipped: result.skipped += 1
                    case .empty: break
                    }
                }
            }
            if let history = flow.webSocket {
                countUnavailable(history.omitted)
                for message in history.messages {
                    try Task.checkCancellation()
                    guard message.kind == .text else { result.skipped += 1; continue }
                    guard let bytes = message.payload, let fromClient = message.fromClient,
                          let text = Self.socketText(bytes, partial: message.isTruncated) else {
                        countUnavailable()
                        continue
                    }
                    try search(text, whole: !message.isTruncated, id: flow.id,
                               location: .webSocket(sequence: message.sequence, fromClient: fromClient),
                               time: message.timestamp, format: .inferredJSON)
                }
            }
        }

        private mutating func countUnavailable(_ count: Int = 1) {
            result.unavailable += min(count, Int.max - result.unavailable)
        }

        private mutating func search(_ text: String, whole: Bool, id: String, location: Location,
                                     time: Double?, format: TextFormat = .plain) throws {
            try Task.checkCancellation()
            if !whole { result.partial += 1 }
            let json: String?
            switch format {
            case .plain: json = nil
            case .jsonLines: json = try Self.decodedJSONLines(text, whole: whole)
            case .json, .inferredJSON: json = try Self.decodedJSONText(text, whole: whole, format: format)
            }
            let count = try Self.matches(value, in: json ?? text, whole: whole)
            guard count > 0 else { return }
            let timestamp = time.flatMap { $0.isFinite ? $0 : nil }
            candidates.append(.init(hit: .init(flowID: id, location: location, timestamp: timestamp, count: count), order: order))
            order += 1
            if candidates.count == 2 * hitLimit { trim() }
        }

        private static func matches(_ value: String, in text: String, whole: Bool) throws -> Int {
            // Keep one native string and use UTF-16 offsets for the search and neighbor checks.
            let source = text as NSString
            let length = source.length
            var index = 0
            var count = 0
            while index < length {
                try Task.checkCancellation()
                let match = source.range(of: value, options: .literal, range: NSRange(location: index, length: length - index))
                guard match.location != NSNotFound else { break }
                let end = NSMaxRange(match)
                let startsAtBoundary = match.location == 0 || !Self.identifierNeighbor(source, at: match.location - 1)
                let endsAtBoundary = end == length ? whole : !Self.identifierNeighbor(source, at: end)
                if startsAtBoundary && endsAtBoundary {
                    count += 1
                    index = end
                } else {
                    index = match.location + (UTF16.isLeadSurrogate(source.character(at: match.location)) ? 2 : 1)
                }
            }
            return count
        }

        private static func identifierNeighbor(_ text: NSString, at index: Int) -> Bool {
            let unit = text.character(at: index)
            if let scalar = Unicode.Scalar(unit) { return identifier.contains(scalar) }
            let lead = UTF16.isLeadSurrogate(unit) ? index : index - 1
            guard lead >= 0, lead + 1 < text.length else { return false }
            let high = UInt32(text.character(at: lead)), low = UInt32(text.character(at: lead + 1))
            guard (0xd800...0xdbff).contains(high), (0xdc00...0xdfff).contains(low),
                  let scalar = Unicode.Scalar(0x10000 + ((high - 0xd800) << 10) + low - 0xdc00) else { return false }
            return identifier.contains(scalar)
        }

        private mutating func trim() {
            candidates.sort { first, second in
                let a = first.hit.timestamp ?? .infinity, b = second.hit.timestamp ?? .infinity
                return a == b ? first.order < second.order : a < b
            }
            if candidates.count > hitLimit {
                result.limited = true
                candidates.removeLast(candidates.count - hitLimit)
            }
        }

        mutating func finish() -> Result {
            trim()
            result.hits = candidates.map(\.hit)
            return result
        }

        private static func decodeURL(_ url: String, whole: Bool) -> String? {
            guard url.utf8.contains(37) else { return url }
            if let decoded = url.removingPercentEncoding { return decoded }
            // A retained URL can end partway through a percent-encoded scalar.
            guard !whole else { return nil }
            for index in url.suffix(12).indices.reversed() where url[index] == "%" {
                if let decoded = String(url[..<index]).removingPercentEncoding { return decoded }
            }
            return nil
        }

        private static func socketText(_ data: Data, partial: Bool) -> String? {
            for trim in 0...(partial ? min(3, data.count) : 0) {
                if let text = String(validating: data.dropLast(trim), as: UTF8.self) { return text }
            }
            return nil
        }

        private static func format(of message: MessageSnapshot) -> TextFormat {
            let preview = message.retainedPreview
            let type = BodyRequest.contentType(of: message) ?? preview?.contentType ?? preview?.mime
            let mime = BodyRequest.mediaType(of: type).mime
            if StreamFormat.isNDJSON(mime) || mime == "text/jsonl" { return .jsonLines }
            return mime.hasSuffix("+json") || ["application/json", "text/json"].contains(mime)
                ? .json : .plain
        }

        private static func decodedJSONLines(_ text: String, whole: Bool) throws -> String {
            var input = text
            return try input.withUTF8 { bytes in
                var output: [UInt8] = []
                output.reserveCapacity(bytes.count)
                var start = 0
                for end in 0...bytes.count {
                    if end.isMultiple(of: 4096) { try Task.checkCancellation() }
                    let last = end == bytes.count
                    guard last || bytes[end] == 10 || bytes[end] == 13 else { continue }
                    if start < end {
                        try autoreleasepool {
                            let line = String(decoding: bytes[start..<end], as: UTF8.self)
                            let decoded = try decodedJSONText(line, whole: whole || !last, format: .json)
                            output.append(contentsOf: (decoded ?? line).utf8)
                        }
                    }
                    if !last { output.append(bytes[end]) }
                    start = end + 1
                }
                return String(decoding: output, as: UTF8.self)
            }
        }

        /// Decode quoted string tokens in JSON-looking text. Count value strings and the unquoted
        /// text around them. Separate them so a match cannot span two lexemes.
        private static func decodedJSONText(_ text: String, whole: Bool, format: TextFormat) throws -> String? {
            var input = text
            return try input.withUTF8 { bytes in
                let start = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
                guard let firstIndex = bytes[start...].firstIndex(where: { !JSONBytes.isWhitespace($0) }),
                      [34, 91, 123].contains(bytes[firstIndex]) else { return nil }
                if whole {
                    // Validate the structure without converting number tokens to Foundation numbers.
                    // A large exponent elsewhere in a document must not turn keys into trace hits.
                    var cursor = HARJSON(preview: text)
                    do {
                        try cursor.acceptBOM()
                        // Trace is a flat scan. The retained text itself bounds its delimiter stack.
                        try cursor.skipValue(maxDepth: bytes.count)
                        try cursor.verifyEnd()
                    } catch is HARImport.Problem {
                        return nil
                    }
                } else if format == .inferredJSON {
                    let first = bytes[firstIndex]
                    let next = bytes[(firstIndex + 1)...].first { !JSONBytes.isWhitespace($0) }
                    let initialArrayTokens = Set<UInt8>("\"[{]-0123456789tfn".utf8)
                    guard let next, first == 123 && [34, 125].contains(next) || first == 91 && initialArrayTokens.contains(next) else { return nil }
                }
                var output: [UInt8] = []
                output.reserveCapacity(bytes.count)
                let decoder = JSONDecoder()
                var containers: [UInt8] = []
                var previous: UInt8?
                var index = start
                while index < bytes.count {
                    if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                    let byte = bytes[index]
                    index += 1
                    guard byte == 34 else {
                        switch byte {
                        case 123, 91: containers.append(byte)
                        case 125, 93:
                            guard containers.popLast() == (byte == 125 ? 123 : 91) else { return nil }
                        default: break
                        }
                        if !JSONBytes.isWhitespace(byte) { previous = byte }
                        output.append(byte)
                        continue
                    }
                    let key = containers.last == 123 && (previous == 123 || previous == 44)
                    previous = byte
                    let start = index - 1
                    var lastEscape: Int?
                    var priorEscape: Int?
                    var slash = false
                    var closed = false
                    while index < bytes.count {
                        if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                        let byte = bytes[index]
                        index += 1
                        if slash { slash = false }
                        else if byte == 92 {
                            slash = true
                            priorEscape = lastEscape
                            lastEscape = index - 1
                        }
                        else if byte == 34 { closed = true; break }
                    }
                    guard closed else {
                        if whole { return nil }
                        if key { break }
                        if lastEscape == nil {
                            output.append(contentsOf: bytes[(start + 1)..<index])
                        } else {
                            // Try the retained string and, if its last escape was cut, end before that scalar.
                            for end in [index, lastEscape, priorEscape].compactMap({ $0 }) where index - end <= 12 {
                                var lexeme = Data(bytes[start..<end])
                                lexeme.append(34)
                                if let decoded = try? decoder.decode(String.self, from: lexeme) {
                                    output.append(contentsOf: decoded.utf8)
                                    break
                                }
                            }
                        }
                        break
                    }
                    output.append(10)
                    if !key {
                        if lastEscape != nil {
                            guard let decoded = try? decoder.decode(String.self, from: Data(bytes[start..<index])) else { return nil }
                            output.append(contentsOf: decoded.utf8)
                        } else {
                            output.append(contentsOf: bytes[(start + 1)..<(index - 1)])
                        }
                    }
                    output.append(10)
                }
                return String(decoding: output, as: UTF8.self)
            }
        }
    }
}
