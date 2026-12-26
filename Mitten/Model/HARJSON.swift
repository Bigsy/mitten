import Darwin
import Foundation

/// A cursor over one regular file. String values are delivered as bounded, validated UTF-8 chunks.
/// A second cursor can read an indexed body string without retaining its escaped input on disk.
struct HARJSON {
    enum Pass { case document, body }

    static let chunkSize = 64 * 1024

    private let descriptor: Int32
    private let end: Int
    private let isBodyRange: Bool
    private let observeRead: ((Pass, Int) -> Void)?
    private var buffer: [UInt8] = []
    private var base: Int
    private var index = 0
    private var depth = 0
    private var atEnd = false

    init(descriptor: Int32, body: Range<Int>? = nil, observeRead: ((Pass, Int) -> Void)? = nil) {
        self.descriptor = descriptor
        end = body?.upperBound ?? HARImport.maximumBytes
        base = body?.lowerBound ?? 0
        isBodyRange = body != nil
        self.observeRead = observeRead
    }

    /// Reuse the strict object/key parser for an already bounded response preview.
    init(preview: String) {
        descriptor = -1
        buffer = Array(preview.utf8)
        base = 0
        end = buffer.count
        isBodyRange = false
        observeRead = nil
        atEnd = true
    }

    var offset: Int { base + index }

    func bodyCursor(for range: Range<Int>) -> Self {
        Self(descriptor: descriptor, body: range, observeRead: observeRead)
    }

    func problem(_ reason: String) -> HARImport.Problem { .invalid(offset, reason) }

    private mutating func peek() throws -> UInt8? {
        if index < buffer.count { return buffer[index] }
        if atEnd { return nil }
        observeRead?(isBodyRange ? .body : .document, offset)
        try Task.checkCancellation()
        base = offset
        index = 0
        let count = min(Self.chunkSize, end - base + (isBodyRange ? 0 : 1))
        guard count > 0 else { atEnd = true; return nil }
        let fd = descriptor
        let position = off_t(base)
        buffer = try Array(unsafeUninitializedCapacity: count) { bytes, initialized in
            while true {
                let bytesRead = pread(fd, bytes.baseAddress!, count, position)
                if bytesRead < 0 && errno == EINTR { try Task.checkCancellation(); continue }
                guard bytesRead >= 0 else { throw POSIXError.current }
                initialized = bytesRead
                return
            }
        }
        guard buffer.count <= end - base else { throw HARImport.Problem.tooLarge }
        atEnd = buffer.isEmpty
        return buffer.first
    }

    private mutating func take() throws -> UInt8 {
        guard let byte = try peek() else { throw problem("Unexpected end of JSON.") }
        index += 1
        return byte
    }

    private mutating func whitespace() throws {
        while let byte = try peek(), JSONBytes.isWhitespace(byte) { index += 1 }
    }

    private mutating func expect(_ byte: UInt8) throws {
        guard try take() == byte else { throw problem("Expected '\(UnicodeScalar(byte))'.") }
    }

    mutating func acceptBOM() throws {
        if try peek() == 0xef { try literal([0xef, 0xbb, 0xbf]) }
    }

    mutating func verifyEnd() throws {
        try whitespace()
        guard try peek() == nil else { throw problem("Unexpected data after the JSON document.") }
        try Task.checkCancellation()
    }

    mutating func object(_ fields: Set<String>, visit: (inout Self, String) throws -> Void) throws {
        var seen = Set<String>()
        try container(open: 123, close: 125) { json in
            let key = try json.boundedString(limit: 256, discardOversize: true)
            try json.whitespace()
            try json.expect(58)
            if let key, fields.contains(key) {
                guard seen.insert(key).inserted else { throw json.problem("Duplicate '\(key)' field.") }
                try visit(&json, key)
            } else {
                try json.skipValue()
            }
        }
    }

    /// Visit every decoded key, without applying Swift String's Unicode equivalence rules.
    mutating func objectMembers(visit: (inout Self, Data) throws -> Void) throws {
        try container(open: 123, close: 125) { json in
            let key = try json.stringBytes()
            try json.whitespace()
            try json.expect(58)
            try visit(&json, key)
        }
    }

    mutating func array(visit: (inout Self) throws -> Void) throws {
        try container(open: 91, close: 93, visit: visit)
    }

    private mutating func container(open: UInt8, close: UInt8, visit: (inout Self) throws -> Void) throws {
        try whitespace()
        try expect(open)
        guard depth < JSONLimits.depth else { throw problem("JSON nesting exceeds \(JSONLimits.depth) levels.") }
        depth += 1
        defer { depth -= 1 }
        try whitespace()
        if try peek() == close { index += 1; return }
        while true {
            try visit(&self)
            try whitespace()
            switch try take() {
            case close: return
            case 44: continue
            default: throw problem("Expected ',' or '\(UnicodeScalar(close))'.")
            }
        }
    }

    mutating func nextValueByte() throws -> UInt8? {
        try whitespace()
        return try peek()
    }

    /// Validate a value without building a tree. Track delimiters explicitly so callers
    /// scanning bounded text can handle deep inputs without growing the call stack.
    mutating func skipValue(maxDepth: Int = JSONLimits.depth) throws {
        var closers: [UInt8] = []
        value: while true {
            try Task.checkCancellation()
            if closers.last == 125 {
                try readString()
                try whitespace()
                try expect(58)
            }
            let token = try nextValueByte()
            switch token {
            case 123, 91:
                guard depth + closers.count < maxDepth else { throw problem("JSON nesting exceeds \(maxDepth) levels.") }
                let close: UInt8 = token == 123 ? 125 : 93
                index += 1
                if try nextValueByte() != close {
                    closers.append(close)
                    continue
                }
                index += 1
            case 34: try readString()
            case 116: try literal("true".utf8)
            case 102: try literal("false".utf8)
            case 110: try literal("null".utf8)
            default: _ = try number(retain: false)
            }
            while let close = closers.last {
                try whitespace()
                switch try take() {
                case 44: continue value
                case close: closers.removeLast()
                default: throw problem("Expected ',' or '\(UnicodeScalar(close))'.")
                }
            }
            return
        }
    }

    mutating func literal(_ bytes: some Sequence<UInt8>) throws {
        for byte in bytes { try expect(byte) }
    }

    mutating func string(limit: Int) throws -> String {
        try boundedString(limit: limit, discardOversize: false) ?? ""
    }

    /// For callers that have already bounded the input document.
    mutating func stringBytes() throws -> Data {
        var data = Data()
        try readString { data.append($0) }
        return data
    }

    private mutating func boundedString(limit: Int, discardOversize: Bool) throws -> String? {
        var data = Data()
        var oversized = false
        try readString { bytes in
            guard !oversized else { return }
            guard bytes.count <= limit - data.count else {
                oversized = true
                if !discardOversize { throw HARImport.Problem.stringLimit(limit) }
                return
            }
            data.append(bytes)
        }
        return oversized ? nil : String(decoding: data, as: UTF8.self)
    }

    mutating func stringRange() throws -> Range<Int> {
        try whitespace()
        let start = offset
        try readString()
        return start..<offset
    }

    mutating func readString(emit: ((Data) throws -> Void)? = nil) throws {
        try whitespace()
        try expect(34)
        var pending = Data()
        // Coalesce short pieces, particularly strings containing many adjacent escapes.
        func append(_ bytes: some Collection<UInt8>) throws {
            guard let emit else { return }
            pending.append(contentsOf: bytes)
            if pending.count >= Self.chunkSize {
                try Task.checkCancellation()
                try emit(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        while let byte = try peek() {
            switch byte {
            case 34:
                index += 1
                if !pending.isEmpty { try emit?(pending) }
                return
            case 92:
                index += 1
                try append(try escape().utf8)
            case 0..<32: throw problem("Unescaped control character in JSON string.")
            default:
                let start = index
                let run = buffer.withUnsafeBufferPointer { bytes in
                    var end = start
                    var ascii = true
                    while end < bytes.count {
                        let next = bytes[end]
                        if next < 32 || next == 34 || next == 92 { break }
                        ascii = ascii && next < 128
                        end += 1
                    }
                    return (end, ascii)
                }
                var end = run.0
                if !run.1, end == buffer.count, buffer[end - 1] >= 128 {
                    // Keep a scalar split by a read boundary out of the bulk UTF-8 validation.
                    var scalar = end - 1
                    while scalar > start, end - scalar < 4, buffer[scalar] & 0xc0 == 0x80 { scalar -= 1 }
                    if UTF8Bytes.width(lead: buffer[scalar]) ?? 1 > end - scalar { end = scalar }
                }
                let bytes = buffer[start..<end]
                guard run.1 || String(validating: bytes, as: UTF8.self) != nil else {
                    throw problem("Invalid UTF-8 in JSON string.")
                }
                index = end
                try append(bytes)
                if end < run.0 {
                    let first = try take()
                    let length = UTF8Bytes.width(lead: first) ?? 1
                    var split = [first]
                    for _ in 1..<length { split.append(try take()) }
                    guard String(validating: split, as: UTF8.self) != nil else {
                        throw problem("Invalid UTF-8 in JSON string.")
                    }
                    try append(split)
                }
            }
        }
        throw problem("Unterminated JSON string.")
    }

    private mutating func escape() throws -> UnicodeScalar {
        switch try take() {
        case 34: return "\""
        case 47: return "/"
        case 92: return "\\"
        case 98: return "\u{8}"
        case 102: return "\u{c}"
        case 110: return "\n"
        case 114: return "\r"
        case 116: return "\t"
        case 117:
            var value = try hexQuad()
            if (0xd800...0xdbff).contains(value) {
                try expect(92)
                try expect(117)
                let low = try hexQuad()
                guard (0xdc00...0xdfff).contains(low) else { throw problem("Invalid Unicode surrogate pair.") }
                value = 0x10000 + (value - 0xd800) * 0x400 + (low - 0xdc00)
            }
            guard let scalar = UnicodeScalar(value) else { throw problem("Invalid Unicode escape.") }
            return scalar
        default: throw problem("Invalid JSON string escape.")
        }
    }

    private mutating func hexQuad() throws -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let digit = JSONBytes.hexDigit(try take()) else {
                throw problem("Expected four hexadecimal digits in a Unicode escape.")
            }
            value = value * 16 + UInt32(digit)
        }
        return value
    }

    mutating func number(retain: Bool = true, limit: Int = 128) throws -> String {
        try whitespace()
        var bytes: [UInt8] = []
        func append(_ byte: UInt8, to json: inout Self) throws {
            if retain {
                guard bytes.count < limit else { throw json.problem("Number exceeds \(limit) digits and punctuation bytes.") }
                bytes.append(byte)
            }
            json.index += 1
        }
        func digits(_ json: inout Self) throws {
            guard let next = try json.peek(), (48...57).contains(next) else { throw json.problem("Expected a JSON number.") }
            while let next = try json.peek(), (48...57).contains(next) { try append(next, to: &json) }
        }
        if try peek() == 45 { try append(45, to: &self) }
        if try peek() == 48 { try append(48, to: &self) }
        else { try digits(&self) }
        if try peek() == 46 {
            try append(46, to: &self)
            try digits(&self)
        }
        if let next = try peek(), next == 101 || next == 69 {
            try append(next, to: &self)
            if let sign = try peek(), sign == 43 || sign == 45 { try append(sign, to: &self) }
            try digits(&self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
