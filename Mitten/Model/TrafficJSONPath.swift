import Foundation

/// An exact JSON location. A path selects one value, without wildcard or recursive queries.
struct TrafficJSONPath: Equatable, Sendable {
    static let pathLimit = 2 * 1024
    private static let valueLimit = 256

    private enum Component: Hashable, Sendable {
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
        (try? Selection([self]).values(in: text)[0])
            ?? .init(text: "—", spokenValue: "JSON value unavailable.")
    }

    /// Share path prefixes and keep one result slot per input path, including equivalent spellings.
    struct Selection: Sendable {
        private struct Node: Sendable {
            var children: [Component: Int] = [:]
            var destinations: [Int] = []
        }

        private let nodes: [Node]
        private let count: Int

        init(_ paths: [TrafficJSONPath]) {
            var nodes = [Node()]
            for (destination, path) in paths.enumerated() {
                var node = 0
                for component in path.components {
                    if let next = nodes[node].children[component] {
                        node = next
                    } else {
                        let next = nodes.count
                        nodes[node].children[component] = next
                        nodes.append(Node())
                        node = next
                    }
                }
                nodes[node].destinations.append(destination)
            }
            self.nodes = nodes
            count = paths.count
        }

        func values(in text: String) throws -> [TrafficHeaderCellValue] {
            try Task.checkCancellation()
            guard count > 0 else { return [] }
            let limit = TrafficHeaderCellValue(text: "Limit", spokenValue: "Body exceeds the JSON size or nesting limit.")
            guard text.utf8.count <= BodyPair.byteLimit else { return Array(repeating: limit, count: count) }

            var json = HARJSON(preview: text)
            let missing = TrafficHeaderCellValue(text: "—", spokenValue: "JSON path not present in body.")
            var values = Array(repeating: missing, count: count)
            do {
                try json.acceptBOM()
                try read(&json, text: text, node: 0, depth: 0, values: &values)
                try json.verifyEnd()
                return values
            } catch Failure.duplicate {
                let ambiguous = TrafficHeaderCellValue(text: "Ambiguous", spokenValue: "JSON contains duplicate object keys.")
                return Array(repeating: ambiguous, count: count)
            } catch Failure.limit {
                return Array(repeating: limit, count: count)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let invalid = TrafficHeaderCellValue(text: "Invalid JSON", spokenValue: "Body is not valid JSON.")
                return Array(repeating: invalid, count: count)
            }
        }

        /// Visit branches without selections too, so every cell reflects validation of the full document.
        private func read(_ json: inout HARJSON, text: String, node: Int?, depth: Int,
                          values: inout [TrafficHeaderCellValue]) throws {
            try Task.checkCancellation()
            let destinations = node.map { nodes[$0].destinations } ?? []
            let selected = !destinations.isEmpty
            let byte = try json.nextValueByte()
            if byte == 123 || byte == 91, depth >= JSONLimits.depth { throw Failure.limit }
            let value: TrafficHeaderCellValue?
            switch byte {
            case 123:
                var seen = Set<Data>()
                let children = node.map { nodes[$0].children }
                try json.objectMembers { json, key in
                    guard seen.insert(key).inserted else { throw Failure.duplicate }
                    try read(&json, text: text, node: children?[.key(key)], depth: depth + 1, values: &values)
                }
                value = selected ? .init(text: "Object", hasMatch: true, spokenValue: "JSON object.") : nil
            case 91:
                var index = 0
                let children = node.map { nodes[$0].children }
                try json.array { json in
                    try read(&json, text: text, node: children?[.index(index)], depth: depth + 1, values: &values)
                    index += 1
                }
                value = selected ? .init(text: "Array", hasMatch: true, spokenValue: "JSON array.") : nil
            case 34:
                guard selected else { try json.readString(); return }
                let decoded = String(decoding: try json.stringBytes(), as: UTF8.self)
                value = scalar(decoded, kind: "JSON string")
            case 116:
                try json.literal("true".utf8)
                value = selected ? .init(text: "true", hasMatch: true, spokenValue: "JSON boolean true.") : nil
            case 102:
                try json.literal("false".utf8)
                value = selected ? .init(text: "false", hasMatch: true, spokenValue: "JSON boolean false.") : nil
            case 110:
                try json.literal("null".utf8)
                value = selected ? .init(text: "null", hasMatch: true, spokenValue: "JSON null.") : nil
            default:
                let start = json.offset
                // Validate the full number and preserve the original spelling of the selected preview.
                _ = try json.number(retain: false)
                guard selected else { return }
                let prefix = text.utf8.dropFirst(start).prefix(min(json.offset - start, valueLimit + 1))
                value = scalar(String(decoding: prefix, as: UTF8.self), kind: "JSON number")
            }
            if let value {
                for destination in destinations { values[destination] = value }
            }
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
