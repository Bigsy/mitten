import Darwin
import Foundation

/// Deliberately separate from the legacy row and scope: saved grants disclose no rule flags.
struct CLISavedScope: Codable, Equatable, Sendable {
    let host: String
    let state: String
    let session: String
    let mode: String
    let expiresIn: Int
}

struct CLISavedRow: Codable, Equatable, Sendable {
    let id: String
    let method: String
    let state: String
    let status: Int?
    let milliseconds: Double?
    let sequence: Int
}

struct CLISavedReply: Codable, Sendable {
    var version: Int = 1
    var error: String? = nil
    var scope: CLISavedScope? = nil
    var rows: [CLISavedRow] = []
    var truncated: Bool = false
}

/// Lexical host parsing for saved and WebSocket grants. Never resolves names or repairs authorities.
enum CLISavedHost {
    static func canonical(_ input: String, allowUnderscores: Bool = false) -> String? {
        guard !input.isEmpty, input.utf8.count <= 254,
              input.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        if input.first == "[" {
            guard input.last == "]" else { return nil }
            let literal = String(input.dropFirst().dropLast())
            guard literal.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) ||
                (97...102).contains($0) || $0 == 58 || $0 == 46 }) else { return nil }
            if literal.contains(".") {
                guard let lastColon = literal.lastIndex(of: ":"),
                      canonical(String(literal[literal.index(after: lastColon)...])) != nil else { return nil }
            }
            var address = in6_addr()
            guard inet_pton(AF_INET6, literal, &address) == 1 else { return nil }
            return "[" + withUnsafeBytes(of: address) { compressed(Array($0)) } + "]"
        }

        let lower = input.lowercased()
        let name = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
        guard !name.isEmpty, name.utf8.count <= 253 else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.allSatisfy({ label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 ||
                (allowUnderscores && $0 == 95) }
        }) else { return nil }

        func decimal(_ label: Substring) -> Bool { label.utf8.allSatisfy { (48...57).contains($0) } }
        func hexadecimal(_ label: Substring) -> Bool {
            label.hasPrefix("0x") && label.count > 2 && label.dropFirst(2).utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
        // Numeric last labels can be interpreted as abbreviated/legacy IP literals.
        if let last = labels.last, decimal(last) || hexadecimal(last) {
            guard name == lower, labels.count == 4, labels.allSatisfy({ label in
                decimal(label) && (label.count == 1 || label.first != "0") &&
                UInt8(label) != nil
            }) else { return nil }
            var address = in_addr()
            guard inet_pton(AF_INET, name, &address) == 1 else { return nil }
            return name
        }
        return name
    }

    // Same RFC 4291 form as existing domain keys, including mapped IPv6 as hex groups.
    private static func compressed(_ bytes: [UInt8]) -> String {
        let groups = (0..<8).map { UInt16(bytes[$0 * 2]) << 8 | UInt16(bytes[$0 * 2 + 1]) }
        var best = (start: 0, count: 0)
        var index = 0
        while index < 8 {
            guard groups[index] == 0 else { index += 1; continue }
            var end = index
            while end < 8 && groups[end] == 0 { end += 1 }
            if end - index >= 2 && end - index > best.count { best = (index, end - index) }
            index = end
        }
        let text = groups.map { String($0, radix: 16) }
        guard best.count > 0 else { return text.joined(separator: ":") }
        return text[..<best.start].joined(separator: ":") + "::" + text[(best.start + best.count)...].joined(separator: ":")
    }
}
