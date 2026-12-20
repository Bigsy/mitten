import Foundation

extension Sequence where Element == UInt8 {
    /// Two hex digits per byte, with no separator: what `String(format: "%02x")` joined gives.
    func hex(uppercase: Bool = false) -> String {
        let digits = Array((uppercase ? "0123456789ABCDEF" : "0123456789abcdef").utf8)
        var text: [UInt8] = []
        text.reserveCapacity(underestimatedCount * 2)
        for byte in self {
            text.append(digits[Int(byte >> 4)])
            text.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: text, as: UTF8.self)
    }
}

extension String {
    /// Exactly `length` lowercase hex digits (0-9, a-f), as `hex()` writes them.
    func isLowercaseHex(length: Int) -> Bool {
        utf8.count == length && utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A SHA-256 digest as `hex()` writes it: 64 lowercase hex digits.
    var isLowercaseSHA256: Bool { isLowercaseHex(length: 64) }
}
