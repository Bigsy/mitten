import Foundation

/// Validates the UTF-8 byte sequence without retaining a string. A sequence can straddle input chunks.
struct HARUTF8Validation {
    private var remaining = 0
    private var edges: ClosedRange<UInt8> = 128...191

    var isComplete: Bool { remaining == 0 }

    mutating func accept(_ byte: UInt8) -> Bool {
        if remaining > 0 {
            guard edges.contains(byte) else { return false }
            remaining -= 1
            edges = 128...191
            return true
        }
        switch byte {
        case 0...127: return true
        case 194...223: remaining = 1
        case 224: remaining = 2; edges = 160...191
        case 225...236, 238...239: remaining = 2
        case 237: remaining = 2; edges = 128...159
        case 240: remaining = 3; edges = 144...191
        case 241...243: remaining = 3
        case 244: remaining = 3; edges = 128...143
        default: return false
        }
        return true
    }
}

/// Consumes validated UTF-8 and keeps only the current JSON key and container stack. Visible lexemes are copied as written.
/// A secret value is suppressed while its entire structure is still validated.
struct HARJSONRedactor {
    private enum Expect {
        case root, firstKey, key, colon, firstElement, value, delimiter, end
    }

    private enum Token {
        case key, string, literal([UInt8], Int), number(Number)
    }

    private enum Escape {
        case none, slash, hex(Int, UInt16, low: Bool), lowSlash, lowU
    }

    private enum Number {
        case minus, zero, integer, dot, fraction, exponent, exponentSign, exponentDigits

        var complete: Bool {
            switch self {
            case .zero, .integer, .fraction, .exponentDigits: true
            default: false
            }
        }

        func next(_ byte: UInt8) -> Self? {
            switch (self, byte) {
            case (.minus, 48): .zero
            case (.minus, 49...57), (.integer, 48...57): .integer
            case (.zero, 46), (.integer, 46): .dot
            case (.dot, 48...57), (.fraction, 48...57): .fraction
            case (.zero, 69), (.zero, 101), (.integer, 69), (.integer, 101),
                 (.fraction, 69), (.fraction, 101): .exponent
            case (.exponent, 43), (.exponent, 45): .exponentSign
            case (.exponent, 48...57), (.exponentSign, 48...57), (.exponentDigits, 48...57): .exponentDigits
            default: nil
            }
        }
    }

    private static let trueBytes = Array("true".utf8)
    private static let falseBytes = Array("false".utf8)
    private static let nullBytes = Array("null".utf8)
    private static let mask = Array(#""[REDACTED]""#.utf8)

    private var expect = Expect.root
    private var token: Token?
    private var escape = Escape.none
    private var closers: [UInt8] = []
    private var key = Data()
    private var maskNext = false
    private var maskedDepth: Int?

    mutating func accept(_ bytes: Data) throws -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        for byte in bytes { try accept(byte, to: &output) }
        return Data(output)
    }

    func finish() throws {
        guard token == nil, expect == .end else { throw HARBodyProblem.redaction }
    }

    private mutating func accept(_ byte: UInt8, to output: inout [UInt8]) throws {
        switch token {
        case .key, .string:
            try string(byte, to: &output)
            return
        case .literal(let word, let index):
            guard byte == word[index] else { throw HARBodyProblem.redaction }
            copy(byte, to: &output)
            if index + 1 == word.count { endValue() }
            else { token = .literal(word, index + 1) }
            return
        case .number(let number):
            if let next = number.next(byte) {
                token = .number(next)
                copy(byte, to: &output)
                return
            }
            guard number.complete else { throw HARBodyProblem.redaction }
            endValue()
        case nil: break
        }
        if JSONBytes.isWhitespace(byte) {
            copy(byte, to: &output)
            return
        }
        switch expect {
        case .root:
            guard byte == 123 || byte == 91 else { throw HARBodyProblem.redaction }
            try beginValue(byte, to: &output)
        case .firstKey where byte == 125, .firstElement where byte == 93:
            try close(byte, to: &output)
        case .firstKey, .key:
            guard byte == 34 else { throw HARBodyProblem.redaction }
            token = .key
            if maskedDepth == nil { key.append(byte) }
        case .colon:
            guard byte == 58 else { throw HARBodyProblem.redaction }
            copy(byte, to: &output)
            expect = .value
        case .firstElement, .value:
            try beginValue(byte, to: &output)
        case .delimiter:
            if byte == 44 {
                copy(byte, to: &output)
                expect = closers.last == 125 ? .key : .value
            } else {
                try close(byte, to: &output)
            }
        case .end:
            throw HARBodyProblem.redaction
        }
    }

    private mutating func beginValue(_ byte: UInt8, to output: inout [UInt8]) throws {
        if maskNext {
            maskedDepth = closers.count
            maskNext = false
            output.append(contentsOf: Self.mask)
        }
        switch byte {
        case 123, 91:
            guard closers.count < JSONLimits.depth else { throw HARBodyProblem.redaction }
            closers.append(byte == 123 ? 125 : 93)
            expect = byte == 123 ? .firstKey : .firstElement
        case 34: token = .string
        case 116: token = .literal(Self.trueBytes, 1)
        case 102: token = .literal(Self.falseBytes, 1)
        case 110: token = .literal(Self.nullBytes, 1)
        case 45: token = .number(.minus)
        case 48: token = .number(.zero)
        case 49...57: token = .number(.integer)
        default: throw HARBodyProblem.redaction
        }
        copy(byte, to: &output)
    }

    private mutating func close(_ byte: UInt8, to output: inout [UInt8]) throws {
        guard byte == closers.last else { throw HARBodyProblem.redaction }
        copy(byte, to: &output)
        closers.removeLast()
        endValue()
    }

    private mutating func endValue() {
        token = nil
        if maskedDepth == closers.count { maskedDepth = nil }
        expect = closers.isEmpty ? .end : .delimiter
    }

    private mutating func string(_ byte: UInt8, to output: inout [UInt8]) throws {
        let end = try stringByte(byte)
        if case .key = token {
            if maskedDepth == nil {
                guard key.count < HARBodyRedaction.keyLimit else { throw HARBodyProblem.redaction }
                key.append(byte)
                if end {
                    let name: String
                    if key.contains(92) {
                        guard let decoded = try? JSONDecoder().decode(String.self, from: key) else {
                            throw HARBodyProblem.redaction
                        }
                        name = decoded
                    } else {
                        name = String(decoding: key.dropFirst().dropLast(), as: UTF8.self)
                    }
                    maskNext = HARExport.secretField(name)
                    output.append(contentsOf: key)
                    key.removeAll(keepingCapacity: true)
                }
            }
            if end {
                token = nil
                expect = .colon
            }
        } else {
            copy(byte, to: &output)
            if end { endValue() }
        }
    }

    /// Besides JSON's escapes, validate UTF-16 surrogate pairs inside escaped strings.
    private mutating func stringByte(_ byte: UInt8) throws -> Bool {
        switch escape {
        case .none:
            if byte == 34 { return true }
            guard byte >= 32 else { throw HARBodyProblem.redaction }
            if byte == 92 { escape = .slash }
        case .slash:
            switch byte {
            case 34, 47, 92, 98, 102, 110, 114, 116: escape = .none
            case 117: escape = .hex(4, 0, low: false)
            default: throw HARBodyProblem.redaction
            }
        case .hex(let remaining, let value, let low):
            guard let digit = HARBodyRedaction.hex(byte) else { throw HARBodyProblem.redaction }
            let unit = value << 4 | UInt16(digit)
            if remaining > 1 { escape = .hex(remaining - 1, unit, low: low) }
            else if low {
                guard (0xDC00...0xDFFF).contains(unit) else { throw HARBodyProblem.redaction }
                escape = .none
            } else {
                guard !(0xDC00...0xDFFF).contains(unit) else { throw HARBodyProblem.redaction }
                escape = (0xD800...0xDBFF).contains(unit) ? .lowSlash : .none
            }
        case .lowSlash:
            guard byte == 92 else { throw HARBodyProblem.redaction }
            escape = .lowU
        case .lowU:
            guard byte == 117 else { throw HARBodyProblem.redaction }
            escape = .hex(4, 0, low: true)
        }
        return false
    }

    private func copy(_ byte: UInt8, to output: inout [UInt8]) {
        if maskedDepth == nil { output.append(byte) }
    }
}

/// Form delimiters and percent escapes operate on the original bytes, before charset conversion.
struct HARFormRedactor {
    private enum Charset {
        case utf8, ascii, latin1

        init?(_ name: String?) {
            if name.flatMap(TextCharset.init) == .utf8 { self = .utf8; return }
            let encoding = name.map { CFStringConvertIANACharSetNameToEncoding($0 as CFString) }
                ?? CFStringBuiltInEncodings.UTF8.rawValue
            switch encoding {
            case CFStringBuiltInEncodings.UTF8.rawValue: self = .utf8
            case CFStringBuiltInEncodings.ASCII.rawValue: self = .ascii
            case CFStringBuiltInEncodings.isoLatin1.rawValue: self = .latin1
            default: return nil
            }
        }

        var encoding: String.Encoding {
            switch self {
            case .utf8: .utf8
            case .ascii: .ascii
            case .latin1: .isoLatin1
            }
        }
    }

    private struct FieldBytes {
        private enum Percent { case none, first, second(UInt8) }
        private var percent = Percent.none
        private var utf8 = HARUTF8Validation()
        let charset: Charset

        mutating func accept(_ byte: UInt8) throws -> UInt8? {
            let decoded: UInt8
            switch percent {
            case .none:
                if byte == 37 { percent = .first; return nil }
                decoded = byte == 43 ? 32 : byte
            case .first:
                guard let digit = HARBodyRedaction.hex(byte) else { throw HARBodyProblem.redaction }
                percent = .second(digit)
                return nil
            case .second(let high):
                guard let digit = HARBodyRedaction.hex(byte) else { throw HARBodyProblem.redaction }
                decoded = high << 4 | digit
                percent = .none
            }
            if charset == .utf8, !utf8.accept(decoded) { throw HARBodyProblem.redaction }
            if charset == .ascii, decoded >= 128 { throw HARBodyProblem.redaction }
            return decoded
        }

        var isComplete: Bool {
            guard case .none = percent else { return false }
            return utf8.isComplete
        }
    }

    private static let mask = Array("%5BREDACTED%5D".utf8)
    private let charset: Charset
    private var key: [UInt8] = []
    private var inValue = false
    private var masked = false
    private var valueBytes: FieldBytes

    static func supports(charset name: String?) -> Bool { Charset(name) != nil }

    static func retainsLatin1(charset name: String?) -> Bool { Charset(name) == .latin1 }

    init(charset name: String? = nil) throws {
        guard let charset = Charset(name) else { throw HARBodyProblem.redaction }
        self.charset = charset
        self.valueBytes = FieldBytes(charset: charset)
    }

    mutating func accept(_ bytes: Data) throws -> Data {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        for byte in bytes {
            guard byte != 59 else { throw HARBodyProblem.redaction } // A second form delimiter is ambiguous.
            if byte == 38 {
                try finish()
                inValue = false
                valueBytes = FieldBytes(charset: charset)
                output.append(byte)
            } else if inValue {
                _ = try valueBytes.accept(byte)
                if !masked { output.append(byte) }
            } else if byte == 61 {
                var fieldBytes = FieldBytes(charset: charset)
                let decoded = try key.compactMap { try fieldBytes.accept($0) }
                guard fieldBytes.isComplete, let name = String(bytes: decoded, encoding: charset.encoding), !name.isEmpty else {
                    throw HARBodyProblem.redaction
                }
                masked = Self.secretField(name)
                inValue = true
                output.append(contentsOf: key)
                output.append(byte)
                if masked { output.append(contentsOf: Self.mask) }
                key.removeAll(keepingCapacity: true)
            } else {
                guard key.count < HARBodyRedaction.keyLimit else { throw HARBodyProblem.redaction }
                key.append(byte)
            }
        }
        return Data(output)
    }

    func finish() throws {
        guard inValue, valueBytes.isComplete else { throw HARBodyProblem.redaction }
    }

    private static func secretField(_ name: String) -> Bool {
        if HARExport.secretField(name) { return true }
        let scalars = name.unicodeScalars
        guard let first = scalars.firstIndex(of: "["), !scalars[..<first].contains("]") else { return false }
        var matched = HARExport.secretField(String(scalars[..<first]))
        var opening = first
        while opening < scalars.endIndex {
            guard scalars[opening] == "[" else { return false }
            let start = scalars.index(after: opening)
            let tail = scalars[start...]
            guard let closing = tail.firstIndex(where: { $0 == "[" || $0 == "]" }),
                  scalars[closing] == "]" else { return false }
            matched = matched || HARExport.secretField(String(scalars[start..<closing]))
            opening = scalars.index(after: closing)
        }
        return matched
    }
}

private enum HARBodyRedaction {
    // Credential matching requires a complete key. Exceeding the budget omits the body.
    static let keyLimit = BodyPreview.limit

    static func hex(_ byte: UInt8) -> UInt8? { JSONBytes.hexDigit(byte) }
}
