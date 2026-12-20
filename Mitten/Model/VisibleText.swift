import Foundation

extension FormattedPayload {
    /// `value` with control characters (other than tab and newline in multiline text), C1 controls and
    /// bidirectional marks and overrides written as `\uXXXX`, so nothing invisible or reordering reaches
    /// the screen.
    static func visibleText(_ value: String, multiline: Bool = false) -> String {
        var copy = value
        let escaped: String? = copy.withUTF8 { bytes in
            guard VisibleBytes.needsEscaping(bytes, multiline: multiline) else { return nil }
            var output: [UInt8] = []
            output.reserveCapacity(bytes.count + 64)
            var counter = 0
            VisibleBytes.append(bytes[...], multiline: multiline, to: &output, utf16: &counter)
            return String(decoding: output, as: UTF8.self)
        }
        return escaped ?? value
    }
}

/// The byte-level escaping behind `FormattedPayload.visibleText`, shared with the JSON formatter.
enum VisibleBytes {
    /// Whether any scalar in `bytes` is one `visibleText` escapes: C0 controls (but tab and newline in
    /// multiline text), DEL, C1 controls (C2 80 to C2 9F), and U+200E-U+200F, U+202A-U+202E and
    /// U+2066-U+2069 (E2 80 8E-8F, E2 80 AA-AE, E2 81 A6-A9).
    static func needsEscaping(_ bytes: UnsafeBufferPointer<UInt8>, multiline: Bool) -> Bool {
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte < 0x20 {
                if !(multiline && (byte == 9 || byte == 10)) { return true }
            } else if byte == 0x7F {
                return true
            } else if byte == 0xC2 || byte == 0xE2, escapeLength(bytes, at: index) > 0 {
                return true
            }
            index += 1
        }
        return false
    }

    /// The length of the multi-byte sequence at `index` that must be escaped, or 0.
    @inline(__always)
    static func escapeLength(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Int {
        let byte = bytes[index]
        if byte == 0xC2, index + 1 < bytes.count, (0x80...0x9F).contains(bytes[index + 1]) { return 2 }
        if byte == 0xE2, index + 2 < bytes.count {
            let second = bytes[index + 1], third = bytes[index + 2]
            if second == 0x80, third == 0x8E || third == 0x8F || (0xAA...0xAE).contains(third) { return 3 }
            if second == 0x81, (0xA6...0xA9).contains(third) { return 3 }
        }
        return 0
    }

    /// Appends `bytes` to `output` with escapes, counting the UTF-16 length of what it appends.
    static func append(_ bytes: Slice<UnsafeBufferPointer<UInt8>>, multiline: Bool, to output: inout [UInt8], utf16: inout Int) {
        let base = bytes.base
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let byte = base[index]
            if byte < 0x20 || byte == 0x7F {
                if multiline, byte == 9 || byte == 10 {
                    output.append(byte)
                    utf16 += 1
                } else {
                    escape(UInt32(byte), to: &output, utf16: &utf16)
                }
                index += 1
            } else if byte < 0x80 {
                output.append(byte)
                utf16 += 1
                index += 1
            } else {
                let length = escapeLength(base, at: index)
                if length > 0 {
                    let scalar = length == 2
                        ? UInt32(base[index] & 0x1F) << 6 | UInt32(base[index + 1] & 0x3F)
                        : UInt32(base[index] & 0x0F) << 12 | UInt32(base[index + 1] & 0x3F) << 6 | UInt32(base[index + 2] & 0x3F)
                    escape(scalar, to: &output, utf16: &utf16)
                    index += length
                } else {
                    output.append(byte)
                    if byte & 0xC0 != 0x80 { utf16 += byte >= 0xF0 ? 2 : 1 }
                    index += 1
                }
            }
        }
    }

    private static let hex = Array("0123456789ABCDEF".utf8)

    private static func escape(_ scalar: UInt32, to output: inout [UInt8], utf16: inout Int) {
        output.append(contentsOf: [92, 117, hex[Int(scalar >> 12 & 0xF)], hex[Int(scalar >> 8 & 0xF)],
                                   hex[Int(scalar >> 4 & 0xF)], hex[Int(scalar & 0xF)]])
        utf16 += 6
    }
}
