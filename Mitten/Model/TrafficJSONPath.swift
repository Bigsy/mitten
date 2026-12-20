import Foundation

/// An exact JSON location. A path selects one value, without wildcard or recursive queries.
struct TrafficJSONPath: Equatable, Sendable {
    static let pathLimit = 2 * 1024
    private static let valueLimit = 256

    private enum Component: Equatable, Sendable {
        case key(Data)
        case index(Int)
    }

    private enum Failure: Error { case duplicate, limit }
    private let components: [Component]

    init?(_ path: String) {
        guard path.utf8.count <= Self.pathLimit else { return nil }
        var bytes = ArraySlice(path.utf8)
        guard bytes.popFirst() == 36 else { return nil }
        var components: [Component] = []
        while !bytes.isEmpty {
            guard components.count < JSONLimits.depth else { return nil }
            switch bytes.popFirst() {
            case 46:
                guard let first = bytes.first, Self.identifierStart(first) else { return nil }
                let name = bytes.prefix { Self.identifierStart($0) || (48...57).contains($0) }
                components.append(.key(Data(name)))
                bytes = bytes.dropFirst(name.count)
            case 91:
                if bytes.first == 34 || bytes.first == 39 {
                    guard let key = Self.quotedKey(&bytes) else { return nil }
                    components.append(.key(key))
                } else {
                    let digits = bytes.prefix { (48...57).contains($0) }
                    guard !digits.isEmpty, digits.count == 1 || digits.first != 48,
                          let index = Int(String(decoding: digits, as: UTF8.self)) else { return nil }
                    components.append(.index(index))
                    bytes = bytes.dropFirst(digits.count)
                }
                guard bytes.popFirst() == 93 else { return nil }
            default: return nil
            }
        }
        self.components = components
    }

    private static func identifierStart(_ byte: UInt8) -> Bool {
        byte == 95 || (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// Adapt a single- or double-quoted key into a JSON string, then use the same strict
    /// escape and Unicode decoding as the body reader.
    private static func quotedKey(_ bytes: inout ArraySlice<UInt8>) -> Data? {
        guard let quote = bytes.popFirst() else { return nil }
        var literal: [UInt8] = [34]
        while let byte = bytes.popFirst() {
            if byte == quote {
                literal.append(34)
                var json = HARJSON(preview: String(decoding: literal, as: UTF8.self))
                return try? json.stringBytes()
            }
            if byte == 92 {
                guard let escaped = bytes.popFirst() else { return nil }
                if quote != 39 || escaped != 39 { literal.append(92) }
                literal.append(escaped)
            } else {
                if byte == 34 { literal.append(92) }
                literal.append(byte)
            }
        }
        return nil
    }

    func value(in text: String) -> TrafficHeaderCellValue {
        guard text.utf8.count <= BodyPair.byteLimit else { return Self.limit }
        var json = HARJSON(preview: text)
        do {
            try json.acceptBOM()
            let result = try Self.read(&json, text: text, remaining: components[...], depth: 0)
            try json.verifyEnd()
            return result ?? .init(text: "—", spokenValue: "JSON path not present in body.")
        } catch Failure.duplicate {
            return .init(text: "Ambiguous", spokenValue: "JSON contains duplicate object keys.")
        } catch Failure.limit {
            return Self.limit
        } catch is CancellationError {
            return .init(text: "—", spokenValue: "JSON value unavailable.")
        } catch {
            return .init(text: "Invalid JSON", spokenValue: "Body is not valid JSON.")
        }
    }

    private static var limit: TrafficHeaderCellValue {
        .init(text: "Limit", spokenValue: "Body exceeds the JSON size or nesting limit.")
    }

    /// Visit the entire document to validate syntax and detect duplicate keys, even after
    /// finding the value. Keep only the selected scalar and the keys of open objects.
    /// A nil remaining path means this branch is being checked for validity only.
    private static func read(_ json: inout HARJSON, text: String, remaining: ArraySlice<Component>?, depth: Int) throws -> TrafficHeaderCellValue? {
        try Task.checkCancellation()
        let selected = remaining?.isEmpty == true
        let component = remaining?.first
        let byte = try json.nextValueByte()
        if byte == 123 || byte == 91, depth >= JSONLimits.depth { throw Failure.limit }
        switch byte {
        case 123:
            var result: TrafficHeaderCellValue? = selected ? .init(text: "Object", hasMatch: true, spokenValue: "JSON object.") : nil
            var seen = Set<Data>()
            try json.objectMembers { json, key in
                guard seen.insert(key).inserted else { throw Failure.duplicate }
                let next = component == .key(key) ? remaining?.dropFirst() : nil
                if let value = try read(&json, text: text, remaining: next, depth: depth + 1) { result = value }
            }
            return result
        case 91:
            var result: TrafficHeaderCellValue? = selected ? .init(text: "Array", hasMatch: true, spokenValue: "JSON array.") : nil
            var index = 0
            try json.array { json in
                let next = component == .index(index) ? remaining?.dropFirst() : nil
                if let value = try read(&json, text: text, remaining: next, depth: depth + 1) { result = value }
                index += 1
            }
            return result
        case 34:
            guard selected else { try json.readString(); return nil }
            let decoded = String(decoding: try json.stringBytes(), as: UTF8.self)
            return scalar(decoded, kind: "JSON string")
        case 116:
            try json.literal("true".utf8)
            return selected ? .init(text: "true", hasMatch: true, spokenValue: "JSON boolean true.") : nil
        case 102:
            try json.literal("false".utf8)
            return selected ? .init(text: "false", hasMatch: true, spokenValue: "JSON boolean false.") : nil
        case 110:
            try json.literal("null".utf8)
            return selected ? .init(text: "null", hasMatch: true, spokenValue: "JSON null.") : nil
        default:
            let start = json.offset
            // Validate the complete token without converting it to a floating-point number or
            // retaining its digits; the selected preview can use the original spelling directly.
            _ = try json.number(retain: false)
            guard selected else { return nil }
            let prefix = text.utf8.dropFirst(start).prefix(min(json.offset - start, valueLimit + 1))
            return scalar(String(decoding: prefix, as: UTF8.self), kind: "JSON number")
        }
    }

    private static func scalar(_ value: String, kind: String) -> TrafficHeaderCellValue {
        guard !value.isEmpty else { return .init(text: "Empty", hasMatch: true, spokenValue: "Empty JSON string.") }
        let prefix = value.unicodeScalars.prefix(valueLimit)
        let capped = prefix.endIndex != value.unicodeScalars.endIndex
        let visible = FormattedPayload.visibleText(String(prefix)) + (capped ? "…" : "")
        let spoken = (capped ? "\(kind) preview: " : "\(kind): ") + visible
        return .init(text: visible, hasMatch: true, spokenValue: spoken)
    }
}
