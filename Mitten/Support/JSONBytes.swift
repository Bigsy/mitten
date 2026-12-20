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
