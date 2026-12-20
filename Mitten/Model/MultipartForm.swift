import Foundation

struct MultipartPart: Equatable, Sendable {
    let field: String
    let filename: String?
    let contentType: String?
    let bytes: Int
    let nested: Bool
    let transferEncoded: Bool
}

enum MultipartForm {
    static let bodyLimit = 4 << 20
    static let partLimit = 128
    static let partHeaderLimit = 8 << 10
    static let totalHeaderLimit = 64 << 10
    private static let mediaType = "multipart/form-data"

    enum Problem: LocalizedError, Equatable {
        case malformed(String)
        case wireLimit, decodedLimit, intermediateLimit, parts, partHeaders, totalHeaders
        case coding(String)

        var errorDescription: String? {
            switch self {
            case .malformed(let cause): "Malformed multipart body · \(cause)"
            case .wireLimit: "Form Data has a \(ByteSize.text(MultipartForm.bodyLimit)) wire size limit"
            case .decodedLimit: "Form Data has a \(ByteSize.text(MultipartForm.bodyLimit)) decoded size limit"
            case .intermediateLimit: "Form Data exceeded the stacked content decoding limit"
            case .parts: "Form Data has a \(MultipartForm.partLimit)-part limit"
            case .partHeaders: "Form Data has an \(ByteSize.text(MultipartForm.partHeaderLimit)) header limit per part"
            case .totalHeaders: "Form Data has a \(ByteSize.text(MultipartForm.totalHeaderLimit)) total part header limit"
            case .coding(let reason): "Multipart content decoding unavailable · \(reason)"
            }
        }
    }

    struct Boundary: Equatable, Sendable {
        let bytes: [UInt8]

        fileprivate init(_ bytes: [UInt8]) throws {
            let punctuation = "'()+_,-./:=?".utf8
            guard (1...70).contains(bytes.count), bytes.last != 32,
                  bytes.allSatisfy({ $0 == 32 || Self.isAlphaNumeric($0) || punctuation.contains($0) }) else {
                throw Problem.malformed("Invalid boundary parameter")
            }
            self.bytes = bytes
        }

        private static func isAlphaNumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
    }

    struct Input: Equatable, Sendable {
        let request: BodyRequest
        let boundary: Boundary
    }

    enum Availability: Equatable {
        case waiting, unavailable(String), ready(Input)

        var status: String? {
            switch self {
            case .waiting: "Waiting for the complete request body"
            case .unavailable(let reason): reason
            case .ready: nil
            }
        }
    }

    /// Preview metadata recognizes the mode even when the boundary or complete body is unavailable.
    struct RequestType {
        private let captured: [String]
        private let truncated: Bool
        private let stored: String?
        let matches: Bool

        init(_ request: MessageSnapshot) {
            captured = request.headers?.compactMap {
                $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame ? $0.value : nil
            } ?? []
            truncated = request.headersTruncated == true
            stored = request.stored?.contentType
            matches = (captured + [stored, request.streamPreview?.contentType, request.streamPreview?.mime,
                                   request.body?.mime].compactMap { $0 }).contains(where: MultipartForm.recognizes)
        }

        func boundary() throws -> Boundary {
            guard !truncated else { throw Problem.malformed("Captured request headers are truncated") }
            guard captured.count <= 1 else { throw Problem.malformed("Multiple request Content-Type headers") }
            guard let type = captured.first ?? stored else { throw Problem.malformed("Missing boundary parameter") }
            let boundary = try MultipartForm.boundary(type)
            if let stored, let first = captured.first, stored != first {
                // Retention can normalize the header's surrounding whitespace. Compare the MIME and boundary.
                guard try MultipartForm.boundary(stored) == boundary else {
                    throw Problem.malformed("Conflicting request Content-Type boundaries")
                }
            }
            return boundary
        }

        func availability(flowID: String, message: MessageSnapshot, canWait: Bool, hasSpool: Bool,
                          storageUnavailable: Bool = false) -> Availability {
            guard let body = message.stored else {
                if message.body?.kind == .empty {
                    return .unavailable(Problem.malformed("The request body is empty").localizedDescription)
                }
                if storageUnavailable { return .unavailable("Complete bodies are unavailable for this capture") }
                if canWait { return .waiting }
                return .unavailable("Complete request body was not kept")
            }
            if !body.complete || body.released == true { return .unavailable(body.label()) }
            guard body.onDisk, hasSpool else { return .unavailable("Complete request body is unavailable for this capture") }
            guard body.bytes <= bodyLimit else { return .unavailable(Problem.wireLimit.localizedDescription) }
            do {
                let boundary = try boundary()
                return .ready(Input(request: BodyRequest(flowID: flowID, side: .request, stored: body), boundary: boundary))
            } catch {
                return .unavailable(error.localizedDescription)
            }
        }
    }

    /// Also recognizes a form type in a combined Content-Type so the view can explain why it is ambiguous.
    private static func recognizes(_ value: String) -> Bool {
        var start = value.utf8.startIndex
        var quoted = false
        var escaped = false
        for index in value.utf8.indices {
            let byte = value.utf8[index]
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 44 {
                if BodyRequest.mediaType(of: String(decoding: value.utf8[start..<index], as: UTF8.self)).mime == mediaType {
                    return true
                }
                start = value.utf8.index(after: index)
            }
        }
        return BodyRequest.mediaType(of: String(decoding: value.utf8[start...], as: UTF8.self)).mime == mediaType
    }

    private static func boundary(_ value: String) throws -> Boundary {
        var parser = Parameters(Array(value.utf8)[...])
        guard let type = parser.mediaType(), type == mediaType, let parameters = parser.parameters() else {
            throw Problem.malformed("Invalid or ambiguous request Content-Type")
        }
        guard let bytes = parameters["boundary"] else { throw Problem.malformed("Missing boundary parameter") }
        return try Boundary(bytes)
    }

    static func load(_ input: Input, in spool: BodySpool) async throws -> [MultipartPart] {
        try await offMain {
            try Task.checkCancellation()
            guard input.request.stored.bytes <= bodyLimit else { throw Problem.wireLimit }
            return try load(input, source: BodyLoader.open(input.request, in: spool))
        }
    }

    static func load(_ input: Input, source: WireSource) throws -> [MultipartPart] {
        let stored = input.request.stored
        guard stored.bytes <= bodyLimit else { throw Problem.wireLimit }
        guard source.length == stored.bytes else { throw BodyLoader.Problem.damaged }
        let read = BodyLoader.reads(source)
        var wireBytes = 0
        var decoded = Data()
        do {
            let outcome = try BodyDecoder.decode(encoding: stored.encoding, cap: bodyLimit, read: {
                guard let chunk = try read() else { return nil }
                wireBytes += chunk.count
                return chunk
            }, write: { decoded.append($0) })
            switch outcome.end {
            case .capped: throw Problem.decodedLimit
            case .exhausted: throw Problem.intermediateLimit
            case .truncated:
                throw Problem.coding("The \(outcome.unfinished?.rawValue ?? "coded") stream ended early")
            case .complete:
                guard wireBytes == stored.bytes else { throw BodyLoader.Problem.damaged }
            }
        } catch let failure as BodyDecoder.Failure {
            throw Problem.coding(failure.label)
        } catch is BodyReader.Failure {
            throw BodyLoader.Problem.damaged
        } catch is POSIXError {
            throw BodyLoader.Problem.unreadable
        }
        return try decoded.withUnsafeBytes { buffer in
            var scanner = Scanner(bytes: buffer.bindMemory(to: UInt8.self), boundary: input.boundary)
            return try scanner.parts()
        }
    }

    private static func isPadding(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 }

    /// Structured MIME header values share token and quoted-string rules. Parameter bytes retain their spelling.
    private struct Parameters {
        var bytes: ArraySlice<UInt8>

        init(_ bytes: ArraySlice<UInt8>) { self.bytes = bytes }

        static func isToken(_ byte: UInt8) -> Bool {
            (33...126).contains(byte) && !"\"(),/:;<=>?@[\\]".utf8.contains(byte)
        }

        mutating func token() -> String? {
            let value = bytes.prefix(while: Self.isToken)
            guard !value.isEmpty else { return nil }
            bytes = bytes.dropFirst(value.count)
            return String(decoding: value, as: UTF8.self).lowercased()
        }

        mutating func mediaType() -> String? {
            skipPadding()
            guard let type = token(), take(47), let subtype = token() else { return nil }
            return type + "/" + subtype
        }

        mutating func parameters() -> [String: [UInt8]]? {
            var result: [String: [UInt8]] = [:]
            skipPadding()
            while !bytes.isEmpty {
                guard take(59) else { return nil }
                skipPadding()
                guard let name = token(), result[name] == nil else { return nil }
                skipPadding()
                guard take(61) else { return nil }
                skipPadding()
                guard let value = value() else { return nil }
                result[name] = value
                skipPadding()
            }
            return result
        }

        mutating func skipPadding() { bytes = bytes.drop(while: isPadding) }

        mutating func take(_ byte: UInt8) -> Bool {
            guard bytes.first == byte else { return false }
            bytes.removeFirst()
            return true
        }

        private mutating func value() -> [UInt8]? {
            guard take(34) else {
                let token = bytes.prefix(while: Self.isToken)
                guard !token.isEmpty else { return nil }
                bytes = bytes.dropFirst(token.count)
                return Array(token)
            }
            var value: [UInt8] = []
            while let byte = bytes.popFirst() {
                if byte == 34 { return value }
                if byte == 92 {
                    guard let escaped = bytes.popFirst() else { return nil }
                    value.append(escaped)
                } else {
                    value.append(byte)
                }
            }
            return nil
        }
    }

    private struct Scanner {
        let bytes: UnsafeBufferPointer<UInt8>
        let marker: [UInt8]
        var offset = 0
        var headerBytes = 0

        init(bytes: UnsafeBufferPointer<UInt8>, boundary: Boundary) {
            self.bytes = bytes
            marker = [45, 45] + boundary.bytes
        }

        mutating func parts() throws -> [MultipartPart] {
            try Task.checkCancellation()
            // The first delimiter can start the body or follow a CRLF-terminated preamble.
            let opening = try delimiter(at: 0) ?? nextDelimiter()
            guard let opening, !opening.closing else { throw Problem.malformed("Missing opening boundary") }
            var delimiter = opening
            var parts: [MultipartPart] = []
            repeat {
                guard parts.count < partLimit else { throw Problem.parts }
                offset = delimiter.end
                let headers = try partHeaders()
                let start = offset
                // A part with no body can use the CRLF after the headers as delimiter framing.
                let immediate = try self.delimiter(at: start)
                guard let next = try immediate ?? nextDelimiter() else { throw Problem.malformed("Missing closing boundary") }
                parts.append(try MultipartForm.part(headers, bytes: immediate == nil ? next.start - start : 0))
                delimiter = next
            } while !delimiter.closing
            return parts
        }

        private struct Delimiter {
            /// Start of its framing CRLF, or zero for the opening delimiter at the start of the body.
            let start: Int
            let end: Int
            let closing: Bool
        }

        private mutating func nextDelimiter() throws -> Delimiter? {
            while offset + 1 < bytes.count {
                try checkCancellation(at: offset)
                if crlf(at: offset), let delimiter = try delimiter(at: offset + 2) { return delimiter }
                offset += 1
            }
            return nil
        }

        private func delimiter(at start: Int) throws -> Delimiter? {
            guard start + marker.count <= bytes.count, bytes[start..<start + marker.count].elementsEqual(marker) else {
                return nil
            }
            var end = start + marker.count
            let closing = end + 1 < bytes.count && bytes[end] == 45 && bytes[end + 1] == 45
            if closing { end += 2 }
            while end < bytes.count && isPadding(bytes[end]) {
                try checkCancellation(at: end)
                end += 1
            }
            if crlf(at: end) { end += 2 }
            else if !closing || end != bytes.count { return nil }
            return Delimiter(start: max(0, start - 2), end: end, closing: closing)
        }

        private func crlf(at index: Int) -> Bool {
            index + 1 < bytes.count && bytes[index] == 13 && bytes[index + 1] == 10
        }

        private func checkCancellation(at offset: Int) throws {
            if offset & 4095 == 0 { try Task.checkCancellation() }
        }

        private mutating func partHeaders() throws -> [String: [UInt8]] {
            var headers: [String: [UInt8]] = [:]
            var name: String?
            var partBytes = 0
            while !crlf(at: offset) {
                try Task.checkCancellation()
                let start = offset
                while offset < bytes.count && !crlf(at: offset) {
                    try checkHeaderLimits(partBytes + offset - start + 1)
                    offset += 1
                }
                guard crlf(at: offset) else { throw Problem.malformed("Missing part header terminator") }
                let line = bytes[start..<offset]
                offset += 2
                partBytes += offset - start
                try checkHeaderLimits(partBytes)
                guard line.allSatisfy({ $0 != 13 && $0 != 10 }) else { throw Problem.malformed("Invalid part header line") }
                if let first = line.first, isPadding(first) {
                    guard let name else { throw Problem.malformed("Invalid part header continuation") }
                    if headers[name] != nil { headers[name]?.append(contentsOf: line) }
                    continue
                }
                guard let colon = line.firstIndex(of: 58), colon > start,
                      line[..<colon].allSatisfy(Parameters.isToken) else {
                    throw Problem.malformed("Invalid part header")
                }
                let key = String(decoding: line[..<colon], as: UTF8.self).lowercased()
                name = key
                if key == "content-disposition" || key == "content-type" || key == "content-transfer-encoding" {
                    guard headers[key] == nil else { throw Problem.malformed("Duplicate part metadata header") }
                    headers[key] = Array(line[(colon + 1)...])
                }
            }
            offset += 2
            headerBytes += partBytes
            return headers
        }

        private func checkHeaderLimits(_ partBytes: Int) throws {
            if partBytes > partHeaderLimit { throw Problem.partHeaders }
            if headerBytes + partBytes > totalHeaderLimit { throw Problem.totalHeaders }
        }
    }

    private static func part(_ headers: [String: [UInt8]], bytes: Int) throws -> MultipartPart {
        guard let disposition = headers["content-disposition"] else { throw Problem.malformed("Missing part Content-Disposition") }
        var parser = Parameters(disposition[...])
        parser.skipPadding()
        guard parser.token() == "form-data", let parameters = parser.parameters(), let name = parameters["name"] else {
            throw Problem.malformed("Invalid form-data disposition or missing field name")
        }
        var declaredType: String?
        var nested = false
        if let type = headers["content-type"] {
            let trimmed = trimPadding(type)
            var parser = Parameters(trimmed)
            guard let mediaType = parser.mediaType(), parser.parameters() != nil else {
                throw Problem.malformed("Invalid part Content-Type")
            }
            declaredType = metadata(trimmed)
            nested = mediaType.hasPrefix("multipart/")
        }
        var transferEncoded = false
        if let encoding = headers["content-transfer-encoding"] {
            var parser = Parameters(trimPadding(encoding))
            guard parser.token() != nil, parser.bytes.isEmpty else {
                throw Problem.malformed("Invalid part Content-Transfer-Encoding")
            }
            transferEncoded = true
        }
        return MultipartPart(field: metadata(name[...]), filename: parameters["filename"].map { metadata($0[...]) },
                             contentType: declaredType, bytes: bytes, nested: nested, transferEncoded: transferEncoded)
    }

    private static func trimPadding(_ bytes: [UInt8]) -> ArraySlice<UInt8> {
        let start = bytes.drop(while: isPadding)
        guard let last = start.lastIndex(where: { !isPadding($0) }) else { return start }
        return start[...last]
    }

    /// Preserve valid UTF-8 runs and display any invalid byte as a literal hex escape.
    private static func metadata(_ bytes: ArraySlice<UInt8>) -> String {
        if let text = String(bytes: bytes, encoding: .utf8) { return FormattedPayload.visibleText(text) }
        let hex = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let byte = bytes[index]
            let width = UTF8Bytes.width(lead: byte) ?? 0
            let end = index + width
            if width > 0, end <= bytes.endIndex, String(bytes: bytes[index..<end], encoding: .utf8) != nil {
                output.append(contentsOf: bytes[index..<end])
                index = end
            } else {
                output.append(contentsOf: [92, 120, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
                index += 1
            }
        }
        return FormattedPayload.visibleText(String(decoding: output, as: UTF8.self))
    }
}
