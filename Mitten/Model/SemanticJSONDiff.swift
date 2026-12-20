import Foundation

enum SemanticJSONDiff: Equatable, Sendable {
    case changes([Change])
    case unavailable(original: String, replay: String)
    case detailLimit(String)

    struct Change: Equatable, Sendable {
        let path: String
        let original: String?
        let replay: String?
    }
}

extension BodyPair {
    func compareJSON(excluding paths: Set<String> = []) async throws -> SemanticJSONDiff {
        try Task.checkCancellation()
        return try await offMain {
            try Self.compareJSON(original.load(), replay.load(), excluding: paths)
        }
    }

    static func compareJSON(_ original: BodySource.Loaded, _ replay: BodySource.Loaded,
                            excluding paths: Set<String>) throws -> SemanticJSONDiff {
        let before = try JSONComparison.parse(original)
        let after = try JSONComparison.parse(replay)
        try Task.checkCancellation()
        guard case .value(let old) = before, case .value(let new) = after else {
            return .unavailable(original: before.label, replay: after.label)
        }
        var comparison = JSONComparison()
        do {
            try comparison.compare(old, new, excluding: ExcludedPaths(paths))
            try Task.checkCancellation()
            return .changes(comparison.changes)
        } catch let limit as JSONComparison.DetailLimit {
            try Task.checkCancellation()
            return .detailLimit(limit.label)
        }
    }
}

private struct JSONComparison {
    enum Parsed {
        case value(Value)
        case unavailable(String)

        var label: String {
            switch self {
            case .value: "Complete JSON"
            case .unavailable(let reason): reason
            }
        }
    }

    /// Complete compressed and transcoded bodies can have different wire and UTF-8 lengths.
    static func parse(_ body: BodySource.Loaded) throws -> Parsed {
        guard case .text(let text) = body else { return .unavailable(body.label) }
        guard text.utf8.count <= BodyPair.byteLimit else { return .unavailable(BodyPair.sizeMessage) }
        guard !text.isEmpty else { return .unavailable(body.label) }
        var json = HARJSON(preview: text)
        do {
            try json.acceptBOM()
            let value = try Value.read(&json)
            try json.verifyEnd()
            return .value(value)
        } catch HARImport.Problem.invalid(let offset, let reason) {
            return .unavailable("JSON unavailable near byte \(offset + 1). \(reason)")
        }
    }

    enum Value {
        case object([Data: Self])
        case array([Self])
        case string(Data)
        case number(Number)
        case bool(Bool)
        case null

        static func read(_ json: inout HARJSON) throws -> Self {
            try Task.checkCancellation()
            switch try json.nextValueByte() {
            case 123:
                var fields: [Data: Self] = [:]
                try json.objectMembers { json, key in
                    guard fields[key] == nil else { throw json.problem("Duplicate object key.") }
                    fields[key] = try read(&json)
                }
                return .object(fields)
            case 91:
                var values: [Self] = []
                try json.array { values.append(try read(&$0)) }
                return .array(values)
            case 34: return .string(try json.stringBytes())
            case 116:
                try json.literal("true".utf8)
                return .bool(true)
            case 102:
                try json.literal("false".utf8)
                return .bool(false)
            case 110:
                try json.literal("null".utf8)
                return .null
            default:
                let spelling = try json.number()
                guard let number = Number(spelling) else {
                    throw json.problem("Number exponent is outside the supported range (±\(Number.exponentLimit)).")
                }
                return .number(number)
            }
        }
    }

    /// A nonzero value is a sign and an integer coefficient times a power of ten. Strip redundant
    /// zeros from the coefficient without rounding or expanding powers, and give zero a single form.
    struct Number: Equatable {
        static let exponentLimit = 1_000_000

        let spelling: String
        private let digits: Data
        private let power: Int
        private let negative: Bool

        init?(_ spelling: String) {
            self.spelling = spelling
            var token = spelling.utf8[...]
            let negative = token.first == 45
            if negative { token = token.dropFirst() }
            let exponentStart = token.firstIndex { $0 == 101 || $0 == 69 } ?? token.endIndex
            let significand = token[..<exponentStart]
            var exponent = 0
            if exponentStart != token.endIndex {
                var exponentDigits = token[token.index(after: exponentStart)...]
                let negativeExponent = exponentDigits.first == 45
                if negativeExponent || exponentDigits.first == 43 { exponentDigits = exponentDigits.dropFirst() }
                for digit in exponentDigits {
                    exponent = exponent * 10 + Int(digit - 48)
                    guard exponent <= Self.exponentLimit else { return nil }
                }
                if negativeExponent { exponent = -exponent }
            }

            let coefficient = significand.filter { $0 != 46 }
            if let first = coefficient.firstIndex(where: { $0 != 48 }),
               let last = coefficient.lastIndex(where: { $0 != 48 }) {
                let fraction = significand.firstIndex(of: 46).map { significand.suffix(from: $0).count - 1 } ?? 0
                digits = Data(coefficient[first...last])
                power = exponent - fraction + coefficient.count - last - 1
                self.negative = negative
            } else {
                digits = Data()
                power = 0
                self.negative = false
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.power == rhs.power && lhs.negative == rhs.negative && lhs.digits == rhs.digits
        }
    }

    enum DetailLimit: Error {
        case field, rows, total

        var label: String {
            switch self {
            case .field: "A JSON path or value exceeds the \(BodyText.size(Display.fieldLimit)) display limit."
            case .rows: "There are more than \(JSONComparison.rowLimit) changed JSON paths."
            case .total: "The JSON changes exceed the \(BodyText.size(JSONComparison.totalLimit)) display limit."
            }
        }
    }

    private static let rowLimit = 512
    private static let totalLimit = 128 * 1024

    private var path: [JSONPathComponent] = []
    private var totalBytes = 0
    private(set) var changes: [SemanticJSONDiff.Change] = []

    mutating func compare(_ old: Value?, _ new: Value?, excluding paths: ExcludedPaths) throws {
        try Task.checkCancellation()
        guard !paths.containsHere else { return }
        switch (old, new) {
        case let (.object(a), .object(b)):
            let keys = Set(a.keys).union(b.keys).sorted { $0.lexicographicallyPrecedes($1) }
            for key in keys { try compare(a[key], b[key], at: .key(key), excluding: paths) }
        case let (.array(a), .array(b)):
            for index in 0..<max(a.count, b.count) {
                try compare(index < a.count ? a[index] : nil, index < b.count ? b[index] : nil,
                            at: .index(index), excluding: paths)
            }
        case let (.string(a), .string(b)) where a == b: return
        case let (.number(a), .number(b)) where a == b: return
        case let (.bool(a), .bool(b)) where a == b: return
        case (.null, .null): return
        default:
            guard changes.count < Self.rowLimit else { throw DetailLimit.rows }
            var name = Display()
            try name.append("$")
            for component in path { try component.append(to: &name) }
            let before = try old.map { try Self.display($0, excluding: paths) }
            let after = try new.map { try Self.display($0, excluding: paths) }
            totalBytes += name.bytes.count + (before?.utf8.count ?? 0) + (after?.utf8.count ?? 0)
            guard totalBytes <= Self.totalLimit else { throw DetailLimit.total }
            changes.append(.init(path: name.text, original: before, replay: after))
        }
    }

    private mutating func compare(_ old: Value?, _ new: Value?, at child: JSONPathComponent,
                                  excluding paths: ExcludedPaths) throws {
        path.append(child)
        defer { path.removeLast() }
        try compare(old, new, excluding: paths.below(child))
    }

    private static func display(_ value: Value, excluding paths: ExcludedPaths) throws -> String {
        var output = Display()
        try output.append(value, excluding: paths)
        return output.text
    }

    struct Display {
        static let fieldLimit = 2 * 1024
        let limit: Int
        private(set) var bytes: [UInt8] = []

        init(limit: Int = Self.fieldLimit) { self.limit = limit }

        var text: String { String(decoding: bytes, as: UTF8.self) }

        mutating func append(_ text: String) throws { try append(contentsOf: text.utf8) }

        mutating func append(contentsOf input: some Collection<UInt8>) throws {
            guard input.count <= limit - bytes.count else { throw DetailLimit.field }
            bytes.append(contentsOf: input)
        }

        mutating func append(quoted string: Data) throws {
            guard string.count <= limit - bytes.count - 2 else { throw DetailLimit.field }
            try append("\"")
            // Escape all non-ASCII code units, including format controls and canonically equivalent scalars.
            for unit in String(decoding: string, as: UTF8.self).utf16 {
                switch unit {
                case 8: try append("\\b")
                case 9: try append("\\t")
                case 10: try append("\\n")
                case 12: try append("\\f")
                case 13: try append("\\r")
                case 34: try append("\\\"")
                case 92: try append("\\\\")
                case 32...126: try append(contentsOf: CollectionOfOne(UInt8(unit)))
                default:
                    let hex = String(unit, radix: 16)
                    try append("\\u" + String(repeating: "0", count: 4 - hex.count) + hex)
                }
            }
            try append("\"")
        }

        mutating func append(_ value: Value, excluding paths: ExcludedPaths) throws {
            try Task.checkCancellation()
            if paths.containsHere {
                try append("<excluded>")
                return
            }
            switch value {
            case .object(let fields):
                try append("{")
                let entries = fields.sorted { $0.key.lexicographicallyPrecedes($1.key) }
                for (index, entry) in entries.enumerated() {
                    if index > 0 { try append(",") }
                    try append(quoted: entry.key)
                    try append(":")
                    try append(entry.value, excluding: paths.below(.key(entry.key)))
                }
                try append("}")
            case .array(let values):
                try append("[")
                for (index, value) in values.enumerated() {
                    if index > 0 { try append(",") }
                    try append(value, excluding: paths.below(.index(index)))
                }
                try append("]")
            case .string(let value): try append(quoted: value)
            case .number(let number): try append(number.spelling)
            case .bool(let bool): try append(bool ? "true" : "false")
            case .null: try append("null")
            }
        }
    }
}

private enum JSONPathComponent {
    case key(Data)
    case index(Int)

    func append(to output: inout JSONComparison.Display) throws {
        switch self {
        case .index(let index): try output.append("[\(index)]")
        case .key(let key):
            if let first = key.first, Self.identifierStart(first),
               key.dropFirst().allSatisfy({ Self.identifierStart($0) || (48...57).contains($0) }) {
                try output.append(".")
                try output.append(contentsOf: key)
            } else {
                try output.append("[")
                try output.append(quoted: key)
                try output.append("]")
            }
        }
    }

    private static func identifierStart(_ byte: UInt8) -> Bool {
        byte == 95 || (65...90).contains(byte) || (97...122).contains(byte)
    }
}

/// Track only suffixes that reach the current node. Matching a child never rehashes the full path.
private struct ExcludedPaths {
    private let suffixes: [ArraySlice<UInt8>]

    init(_ paths: Set<String>) throws {
        suffixes = try paths.compactMap { path in
            try Task.checkCancellation()
            let bytes = Array(path.utf8)
            return bytes.first == 36 ? bytes.dropFirst() : nil
        }
    }

    private init(suffixes: [ArraySlice<UInt8>]) { self.suffixes = suffixes }

    var containsHere: Bool { suffixes.contains(where: \.isEmpty) }

    func below(_ child: JSONPathComponent) throws -> Self {
        guard let limit = suffixes.map(\.count).max() else { return self }
        var segment = JSONComparison.Display(limit: limit)
        do {
            try child.append(to: &segment)
        } catch JSONComparison.DetailLimit.field {
            return Self(suffixes: [])
        }
        let matches = suffixes.compactMap { suffix -> ArraySlice<UInt8>? in
            guard suffix.starts(with: segment.bytes) else { return nil }
            let remaining = suffix.dropFirst(segment.bytes.count)
            guard remaining.isEmpty || remaining.first == 46 || remaining.first == 91 else { return nil }
            return remaining
        }
        return Self(suffixes: matches)
    }
}
