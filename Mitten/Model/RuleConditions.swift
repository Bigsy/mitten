import Foundation

/// Optional request predicates narrow an existing rule's match. Nil on the rule means unconditional.
struct RuleConditions: Codable, Equatable, Sendable {
    static let maximumItems = 8

    enum Mode: String, Codable, CaseIterable, Sendable { case all, any }
    enum Source: String, Codable, CaseIterable, Sendable { case header, query, json }
    enum Comparison: String, Codable, CaseIterable, Sendable {
        case equals, notEquals, contains, exists, missing, greaterThan, lessThan
    }

    struct Item: Codable, Equatable, Sendable {
        var source: Source
        var name: String
        var comparison: Comparison
        var value: String?

        static func == (lhs: Self, rhs: Self) -> Bool {
            // A saved definition retains the original spelling, including a header's case.
            // Header name matching in the engine is case insensitive.
            lhs.source == rhs.source && lhs.name.utf8.elementsEqual(rhs.name.utf8)
                && lhs.comparison == rhs.comparison
                && lhs.value.map { Data($0.utf8) } == rhs.value.map { Data($0.utf8) }
        }

        func validate() throws {
            guard (1...256).contains(name.utf8.count), !RuleConditions.hasControls(name) else {
                throw ReplayProblem(message: "Enter a condition name of 1–256 UTF-8 bytes without control characters.")
            }
            switch source {
            case .header:
                guard Header.isToken(name) else { throw ReplayProblem(message: "Enter a valid HTTP header name.") }
            case .query: break
            case .json:
                guard name.wholeMatch(of: #/\$(?:\.[A-Za-z_][A-Za-z_0-9]*|\[(?:0|[1-9][0-9]{0,5})\]){0,32}/#.matchingSemantics(.unicodeScalar)) != nil else {
                    throw ReplayProblem(message: "Enter a JSON path using $ and up to 32 property names or array indices (0–999999).")
                }
            }
            if comparison == .exists || comparison == .missing {
                guard value == nil else { throw ReplayProblem(message: "Existence conditions do not take a value.") }
                return
            }
            guard let value, value.utf8.count <= 512, !RuleConditions.hasControls(value) else {
                throw ReplayProblem(message: "Enter a condition value of up to 512 UTF-8 bytes without control characters.")
            }
            if comparison == .contains && value.isEmpty {
                throw ReplayProblem(message: "Enter text to look for, or choose “exists” to match any value.")
            }
            if source == .header, !value.unicodeScalars.allSatisfy({ $0.value <= 255 }) {
                throw ReplayProblem(message: "Enter a header value using Latin-1 characters as shown in the request inspector.")
            }
            if comparison == .greaterThan || comparison == .lessThan {
                guard value.utf8.count <= 64,
                      let number = value.wholeMatch(of: #/-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE]([+-]?[0-9]+))?/#.matchingSemantics(.unicodeScalar)),
                      number.1.map({ Int($0).map((-10_000...10_000).contains) ?? false }) ?? true else {
                    throw ReplayProblem(message: "Enter a JSON number of up to 64 bytes with an exponent from −10000 to 10000.")
                }
            }
        }

        fileprivate enum CodingKeys: String, CodingKey { case source, name, comparison, value }
    }

    var mode: Mode
    var items: [Item]

    func validate() throws {
        guard (1...Self.maximumItems).contains(items.count) else {
            throw ReplayProblem(message: "Use between 1 and 8 request conditions.")
        }
        for item in items { try item.validate() }
    }

    fileprivate enum CodingKeys: String, CodingKey { case mode, items }

    fileprivate struct Field: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    private static func hasControls(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }
}

extension RuleConditions {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard fields.allKeys.count == values.allKeys.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown condition fields."))
        }
        mode = try values.decode(Mode.self, forKey: .mode)
        items = try values.decode([Item].self, forKey: .items)
        try validate()
    }
}

extension RuleConditions.Item {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: RuleConditions.Field.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard fields.allKeys.count == values.allKeys.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown condition item fields."))
        }
        source = try values.decode(RuleConditions.Source.self, forKey: .source)
        name = try values.decode(String.self, forKey: .name)
        comparison = try values.decode(RuleConditions.Comparison.self, forKey: .comparison)
        value = values.contains(.value) ? try values.decode(String.self, forKey: .value) : nil
        try validate()
    }
}

extension KeyedDecodingContainer {
    // A malformed optional condition field must not become an unconditional rule.
    func decodeIfPresent(_ type: RuleConditions.Type, forKey key: Key) throws -> RuleConditions? {
        guard contains(key) else { return nil }
        return try decode(type, forKey: key)
    }
}
