import Foundation

/// Limits every JSON reader in Mitten shares.
enum JSONLimits {
    /// Objects and arrays nest at most this deep.
    static let depth = 64
}

/// Byte-level JSON primitives for the pull parser, the redactor and the formatter.
enum JSONBytes {
    /// Space, tab, line feed or carriage return: the only whitespace JSON allows between tokens.
    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    /// The value of one hexadecimal digit, either case. Nil for any other byte.
    static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }
}

enum UTF8Bytes {
    /// Captured text can have the same Unicode meaning and different wire bytes.
    /// Shared storage is common when comparing snapshots during live capture.
    static func equal(_ lhs: String?, _ rhs: String?) -> Bool {
        guard var lhs, var rhs else { return lhs == nil && rhs == nil }
        return lhs.withUTF8 { a in
            rhs.withUTF8 { b in
                a.count == b.count && (a.baseAddress == b.baseAddress || a.elementsEqual(b))
            }
        }
    }

    /// The longest prefix that fits, without splitting a scalar or adding a replacement character.
    static func prefix(_ text: String, limit: Int) -> String {
        let bytes = text.utf8
        guard bytes.count > limit else { return text }
        var end = bytes.index(bytes.startIndex, offsetBy: limit)
        while bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    /// How many bytes the sequence starting with `lead` takes: 1 for ASCII, 2 to 4 for a lead byte UTF-8
    /// allows (C2 to F4). Nil for a continuation byte or a byte UTF-8 never uses.
    static func width(lead: UInt8) -> Int? {
        switch lead {
        case 0..<0x80: 1
        case 0xc2...0xdf: 2
        case 0xe0...0xef: 3
        case 0xf0...0xf4: 4
        default: nil
        }
    }
}
