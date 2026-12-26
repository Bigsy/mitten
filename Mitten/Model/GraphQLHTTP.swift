import Foundation

/// Captured request fields and the selected operation, when the executable document establishes one.
struct GraphQLOperation: Equatable, Sendable {
    enum Kind: String, Sendable { case query, mutation, subscription }

    var kind: Kind?
    var name: String?
    var query: String?
    var variables: String?
    var requestedName: String?
    var problem: String?

    var title: String {
        guard let kind else { return "Operation unavailable" }
        return "\(kind.rawValue) \(name ?? "(unnamed)")"
    }

    /// The HTTP JSON envelope and WebSocket subscribe/start payload have the same operation fields.
    static func parse(_ object: [String: Any], variablesText: String? = nil) throws -> Self {
        var result = Self()
        var problems: [String] = []
        if let field = object["operationName"], !(field is NSNull) {
            if let name = field as? String, !name.isEmpty { result.requestedName = name }
            else { problems.append("Invalid operationName") }
        }
        if let field = object["variables"], !(field is NSNull) {
            if let variables = field as? [String: Any] {
                result.variables = try variablesText ?? GraphQLHTTP.pretty(variables)
            } else { problems.append("Variables must be a JSON object") }
        }
        if let query = object["query"] as? String, !query.isEmpty {
            guard query.utf8.count <= GraphQLHTTP.byteLimit else {
                result.problem = GraphQLHTTP.limitMessage
                return result
            }
            result.query = query
            do {
                var parser = try GraphQLDocument(query)
                let definitions = try parser.operations()
                if !problems.contains("Invalid operationName") {
                    let selected: GraphQLDocument.Operation?
                    if let requested = result.requestedName {
                        selected = definitions.first { $0.name == requested }
                        if selected == nil { problems.append("operationName does not select a captured operation") }
                    } else {
                        selected = definitions.count == 1 ? definitions.first : nil
                        if selected == nil { problems.append("Multiple operations require operationName") }
                    }
                    result.kind = selected?.kind
                    result.name = selected?.name
                }
            } catch let error as GraphQLDocument.Problem {
                problems.append(error.label)
            }
        } else {
            problems.append(object["query"] == nil || object["query"] is NSNull ? "No query document supplied" : "Invalid or empty query document")
        }
        result.problem = problems.isEmpty ? nil : problems.joined(separator: ". ")
        return result
    }
}

/// Read enough of the executable grammar to identify operation definitions without mistaking fragments,
/// nested fields, comments or string literals for operations. No schema is needed to identify a definition.
private struct GraphQLDocument {
    struct Operation {
        let kind: GraphQLOperation.Kind
        let name: String?
    }

    enum Problem: Error {
        case invalid, limit, ambiguous
        var label: String {
            switch self {
            case .invalid: "Invalid or unsupported GraphQL document"
            case .limit: "GraphQL document exceeds the inspection complexity limit"
            case .ambiguous: "GraphQL document has ambiguous operation definitions"
            }
        }
    }

    private enum Token: Equatable {
        case name(String), punctuation(UInt8), spread, scalar, end
    }
    private let bytes: [UInt8]
    private var position = 0
    private var tokenCount = 0
    private var token = Token.end
    private let nestingLimit = 64
    private let tokenLimit = 20_000

    init(_ query: String) throws {
        bytes = Array(query.utf8)
        try advance()
    }

    mutating func operations() throws -> [Operation] {
        var operations: [Operation] = []
        var names = Set<String>()
        var fragments = Set<String>()
        while token != .end {
            if token == .punctuation(123) {
                try selectionSet(depth: 0)
                operations.append(.init(kind: .query, name: nil))
            } else if token == .name("fragment") {
                try advance()
                let fragment = try name()
                guard fragment != "on", fragments.insert(fragment).inserted else { throw Problem.invalid }
                try expectName("on")
                _ = try name()
                try directives(depth: 0, allowVariable: true)
                try selectionSet(depth: 0)
            } else {
                guard let kind = GraphQLOperation.Kind(rawValue: try name()) else { throw Problem.invalid }
                var operationName: String?
                if case .name = token {
                    let value = try name()
                    guard names.insert(value).inserted else { throw Problem.ambiguous }
                    operationName = value
                }
                if try consume(40) {
                    repeat {
                        try expect(36)
                        _ = try name()
                        try expect(58)
                        try type(depth: 0)
                        if try consume(61) { try value(depth: 0, allowVariable: false) }
                        try directives(depth: 0, allowVariable: false)
                    } while !(try consume(41))
                }
                try directives(depth: 0, allowVariable: true)
                try selectionSet(depth: 0)
                operations.append(.init(kind: kind, name: operationName))
            }
        }
        guard !operations.isEmpty else { throw Problem.invalid }
        guard operations.count == 1 || operations.allSatisfy({ $0.name != nil }) else { throw Problem.ambiguous }
        return operations
    }

    private mutating func selectionSet(depth: Int) throws {
        guard depth < nestingLimit else { throw Problem.limit }
        try expect(123)
        repeat {
            if token == .spread {
                try advance()
                if token == .name("on") {
                    try advance()
                    _ = try name()
                    try directives(depth: depth, allowVariable: true)
                    try selectionSet(depth: depth + 1)
                } else if case .name = token {
                    _ = try name()
                    try directives(depth: depth, allowVariable: true)
                } else {
                    try directives(depth: depth, allowVariable: true)
                    try selectionSet(depth: depth + 1)
                }
            } else {
                _ = try name()
                if try consume(58) { _ = try name() }
                try arguments(depth: depth, allowVariable: true)
                try directives(depth: depth, allowVariable: true)
                if token == .punctuation(123) { try selectionSet(depth: depth + 1) }
            }
        } while !(try consume(125))
    }

    private mutating func arguments(depth: Int, allowVariable: Bool) throws {
        guard try consume(40) else { return }
        repeat {
            _ = try name()
            try expect(58)
            try value(depth: depth, allowVariable: allowVariable)
        } while !(try consume(41))
    }

    private mutating func directives(depth: Int, allowVariable: Bool) throws {
        while try consume(64) {
            _ = try name()
            try arguments(depth: depth, allowVariable: allowVariable)
        }
    }

    private mutating func type(depth: Int) throws {
        guard depth < nestingLimit else { throw Problem.limit }
        if try consume(91) {
            try type(depth: depth + 1)
            try expect(93)
        } else { _ = try name() }
        _ = try consume(33)
    }

    private mutating func value(depth: Int, allowVariable: Bool) throws {
        guard depth < nestingLimit else { throw Problem.limit }
        switch token {
        case .name, .scalar: try advance()
        case .punctuation(36) where allowVariable:
            try advance()
            _ = try name()
        case .punctuation(91):
            try advance()
            while !(try consume(93)) { try value(depth: depth + 1, allowVariable: allowVariable) }
        case .punctuation(123):
            try advance()
            while !(try consume(125)) {
                _ = try name()
                try expect(58)
                try value(depth: depth + 1, allowVariable: allowVariable)
            }
        default: throw Problem.invalid
        }
    }

    private mutating func name() throws -> String {
        guard case .name(let name) = token else { throw Problem.invalid }
        try advance()
        return name
    }

    private mutating func expectName(_ expected: String) throws {
        guard try name() == expected else { throw Problem.invalid }
    }

    private mutating func consume(_ punctuation: UInt8) throws -> Bool {
        guard token == .punctuation(punctuation) else { return false }
        try advance()
        return true
    }

    private mutating func expect(_ punctuation: UInt8) throws {
        guard try consume(punctuation) else { throw Problem.invalid }
    }

    private var next: UInt8? { position < bytes.count ? bytes[position] : nil }
    private func starts(_ value: [UInt8]) -> Bool { bytes[position...].starts(with: value) }

    private mutating func advance() throws {
        try Task.checkCancellation()
        tokenCount += 1
        guard tokenCount <= tokenLimit else { throw Problem.limit }
        while let byte = next {
            if [9, 10, 13, 32, 44].contains(byte) { position += 1 }
            else if byte == 35 {
                while let c = next, c != 10, c != 13 { position += 1 }
            } else if starts([239, 187, 191]) { position += 3 }
            else { break }
        }
        guard let byte = next else { token = .end; return }
        if Self.nameStart(byte) {
            let start = position
            repeat { position += 1 } while next.map(Self.nameContinue) == true
            token = .name(String(decoding: bytes[start..<position], as: UTF8.self))
        } else if "!$():=@[]{|}&".utf8.contains(byte) {
            token = .punctuation(byte)
            position += 1
        } else if starts([46, 46, 46]) {
            token = .spread
            position += 3
        } else if byte == 34 {
            try string()
            token = .scalar
        } else if byte == 45 || Self.digit(byte) {
            try number()
            token = .scalar
        } else { throw Problem.invalid }
    }

    private static func nameStart(_ byte: UInt8) -> Bool {
        byte == 95 || (65...90).contains(byte) || (97...122).contains(byte)
    }
    private static func digit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
    private static func nameContinue(_ byte: UInt8) -> Bool { nameStart(byte) || digit(byte) }

    private mutating func number() throws {
        if next == 45 { position += 1 }
        guard let first = next, Self.digit(first) else { throw Problem.invalid }
        if first == 48 { position += 1 }
        else { while next.map(Self.digit) == true { position += 1 } }
        if next == 46 {
            position += 1
            try digits()
        }
        if next == 69 || next == 101 {
            position += 1
            if next == 43 || next == 45 { position += 1 }
            try digits()
        }
        if next.map(Self.nameContinue) == true || next == 46 { throw Problem.invalid }
    }

    private mutating func digits() throws {
        guard next.map(Self.digit) == true else { throw Problem.invalid }
        while next.map(Self.digit) == true { position += 1 }
    }

    private mutating func unicodeEscape() throws {
        if next == 123 {
            position += 1
            let start = position
            var value: UInt32 = 0
            while let byte = next, let digit = JSONBytes.hexDigit(byte) {
                guard position - start < 8 else { throw Problem.invalid }
                value = (value << 4) | UInt32(digit)
                position += 1
            }
            guard position > start, next == 125, Unicode.Scalar(value) != nil else { throw Problem.invalid }
            position += 1
            return
        }

        // Fixed-width escapes are UTF-16 units. Only an adjacent low surrogate can finish a high one.
        let unit = try hexQuad()
        if UTF16.isLeadSurrogate(unit) {
            guard starts([92, 117]) else { throw Problem.invalid }
            position += 2
            guard UTF16.isTrailSurrogate(try hexQuad()) else { throw Problem.invalid }
        } else if UTF16.isTrailSurrogate(unit) {
            throw Problem.invalid
        }
    }

    private mutating func hexQuad() throws -> UInt16 {
        var unit: UInt16 = 0
        for _ in 0..<4 {
            guard let byte = next, let digit = JSONBytes.hexDigit(byte) else { throw Problem.invalid }
            unit = (unit << 4) | UInt16(digit)
            position += 1
        }
        return unit
    }

    private mutating func string() throws {
        if starts([34, 34, 34]) {
            position += 3
            while next != nil {
                if starts([92, 34, 34, 34]) { position += 4 }
                else if starts([34, 34, 34]) { position += 3; return }
                else { position += 1 }
            }
        } else {
            position += 1
            while let byte = next {
                position += 1
                if byte == 34 { return }
                if byte == 92 {
                    guard let escape = next else { throw Problem.invalid }
                    position += 1
                    if escape == 117 {
                        try unicodeEscape()
                    } else if ![34, 92, 47, 98, 102, 110, 114, 116].contains(escape) {
                        throw Problem.invalid
                    }
                } else if byte < 32 { throw Problem.invalid }
            }
        }
        throw Problem.invalid
    }
}

/// A response envelope. A missing/invalid errors field is distinguished from a valid response without errors.
struct GraphQLResponse: Equatable, Sendable {
    var errorCount: Int?
    var errors: String?
    var problem: String?

    static func parse(_ object: [String: Any], errorsText: String? = nil) throws -> Self {
        guard let errors = object["errors"] else {
            guard object["data"] is [String: Any] || object["data"] is NSNull else {
                return Self(problem: "No GraphQL data or errors found")
            }
            return Self(errorCount: 0)
        }
        guard let entries = errors as? [[String: Any]], !entries.isEmpty,
              entries.allSatisfy({ $0["message"] is String }) else {
            return Self(errors: errorsText, problem: "Invalid GraphQL errors field")
        }
        return Self(errorCount: entries.count, errors: try errorsText ?? GraphQLHTTP.pretty(entries))
    }
}

/// Inspection derives exclusively from the selected capture revision, using the same complete-body proof
/// as request/response comparison. The two sides can become available independently.
enum GraphQLHTTP {
    static let byteLimit = BodyPair.byteLimit
    static let limitMessage = "GraphQL inspection is limited to \(BodyText.size(byteLimit)) per body"
    static let batchLimit = 128

    struct Job: Sendable, Equatable {
        let flow: TrafficFlow
        let spool: BodySpool?
        let availability: CompleteBodies

        static func == (lhs: Self, rhs: Self) -> Bool {
            let a = lhs.flow, b = rhs.flow
            return lhs.spool === rhs.spool && lhs.availability == rhs.availability && a.id == b.id
                && a.method == b.method && a.methodTruncated == b.methodTruncated
                && UTF8Bytes.equal(a.url, b.url) && a.urlTruncated == b.urlTruncated && a.status == b.status
                && a.error == b.error && a.interrupted == b.interrupted && a.isLocallySent == b.isLocallySent
                && a.requestStreamed == b.requestStreamed && a.request == b.request && a.response == b.response
        }

        func load() async throws -> Inspection {
            try await offMain {
                try Task.checkCancellation()
                let request = try GraphQLHTTP.request(flow, spool: spool, availability: availability)
                try Task.checkCancellation()
                let response = try GraphQLHTTP.response(flow, spool: spool, availability: availability)
                try Task.checkCancellation()
                return Inspection(request: request, response: response)
            }
        }
    }

    enum Envelopes<Element: Equatable & Sendable>: Equatable, Sendable {
        case values([Element], batch: Bool)
        case unavailable(String)
    }

    struct Inspection: Equatable, Sendable {
        let request: Envelopes<GraphQLOperation>
        let response: Envelopes<GraphQLResponse>

        /// Equal-length batches can be stepped through by position. Never guess a correspondence
        /// for missing or differently shaped envelopes.
        var positionalResults: [GraphQLResponse]? {
            guard case .values(let operations, true) = request,
                  case .values(let results, true) = response,
                  operations.count == results.count else { return nil }
            return results
        }

        var batchMismatch: String? {
            guard case .values(let operations, let requestBatch) = request,
                  case .values(let results, let responseBatch) = response else { return nil }
            if requestBatch != responseBatch {
                return "Only one side contains a batch. Requests and results are shown separately."
            }
            if operations.count != results.count {
                return "The batch contains \(operations.count) requests and \(results.count) results. They are shown separately."
            }
            return nil
        }

        var operationSummary: String {
            switch request {
            case .unavailable: "Operation unavailable"
            case .values(let operations, let batch): batch ? "\(operations.count) operations · batch" : operations[0].title
            }
        }

        var responseSummary: String {
            guard case .values(let responses, _) = response else {
                if case .unavailable("Response pending") = response { return "Response pending" }
                return "Response unavailable"
            }
            let count = responses.compactMap(\.errorCount).reduce(0, +)
            let unknown = batchMismatch != nil || responses.contains { $0.errorCount == nil }
            if unknown {
                if count == 0 { return batchMismatch == nil ? "Errors unknown" : "Incomplete batch · errors unknown" }
                return count == 1 ? "1 reported error · incomplete results" : "\(count) reported errors · incomplete results"
            }
            return count == 0 ? "No GraphQL errors" : count == 1 ? "1 GraphQL error" : "\(count) GraphQL errors"
        }

        var hasErrors: Bool {
            guard case .values(let results, _) = response else { return false }
            return results.contains { ($0.errorCount ?? 0) > 0 }
        }
    }

    static func recognizes(_ flow: TrafficFlow) -> Bool {
        TrafficContentFilter.graphQL.matches(flow) && !TrafficProtocolFilter.webSocket.matches(flow)
    }

    static func request(_ flow: TrafficFlow, spool: BodySpool?, availability: CompleteBodies) throws -> Envelopes<GraphQLOperation> {
        guard !flow.methodTruncated else { return .unavailable("Request method is incomplete") }
        switch flow.method {
        case "GET": return try getRequest(flow)
        case "POST":
            let source = BodySource.inspection(of: flow, side: .request, spool: spool, availability: availability)
            let loaded = try source.load(allowHARText: true)
            guard case .text(let text) = loaded else {
                return .unavailable(loaded.label == BodyPair.sizeMessage ? limitMessage : loaded.label)
            }
            guard text.utf8.count <= byteLimit else { return .unavailable(limitMessage) }
            let mime = BodyRequest.mediaType(of: BodyRequest.contentType(of: flow.request) ?? flow.request.body?.mime).mime
            if mime == "application/graphql" {
                return .values([try GraphQLOperation.parse(["query": text])], batch: false)
            }
            return try envelopes(text, field: "variables", parse: { try GraphQLOperation.parse($0, variablesText: $1) }) {
                .init(problem: "Invalid operation envelope")
            }
        default: return .unavailable("Unsupported GraphQL request method")
        }
    }

    static func response(_ flow: TrafficFlow, spool: BodySpool?, availability: CompleteBodies) throws -> Envelopes<GraphQLResponse> {
        let source = BodySource.inspection(of: flow, side: .response, spool: spool, availability: availability)
        switch try source.load(allowHARText: true) {
        case .unavailable(let reason): return .unavailable(reason == BodyPair.sizeMessage ? limitMessage : reason)
        case .text(let text):
            guard text.utf8.count <= byteLimit else { return .unavailable(limitMessage) }
            return try envelopes(text, field: "errors", parse: { try GraphQLResponse.parse($0, errorsText: $1) }) {
                .init(problem: "Invalid response envelope")
            }
        }
    }

    private static func getRequest(_ flow: TrafficFlow) throws -> Envelopes<GraphQLOperation> {
        guard !flow.urlTruncated, let url = flow.url else { return .unavailable("Request URL is incomplete or missing") }
        guard url.utf8.count <= byteLimit else { return .unavailable(limitMessage) }
        guard let separator = url.prefix(while: { $0 != "#" }).firstIndex(of: "?") else { return .unavailable("No query parameters supplied") }
        let query = url[url.index(after: separator)...].prefix(while: { $0 != "#" })
        var object: [String: Any] = [:]
        var variablesText: String?
        var seen = Set<String>()
        for item in query.split(separator: "&", omittingEmptySubsequences: false) {
            try Task.checkCancellation()
            guard !item.isEmpty else { continue }
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let key = pair.first, let name = formDecode(key) else { return .unavailable("Invalid URL query encoding") }
            guard ["operationName", "query", "variables"].contains(name) else { continue }
            guard seen.insert(name).inserted else { return .unavailable("Duplicate GraphQL query parameter") }
            guard let value = formDecode(pair.count == 2 ? pair[1] : "") else { return .unavailable("Invalid URL query encoding") }
            guard !value.isEmpty else { continue }
            if name == "variables" {
                do {
                    object[name] = try json(value)
                    variablesText = value
                }
                catch is CancellationError { throw CancellationError() }
                catch { return .unavailable("Invalid JSON in variables parameter") }
            } else { object[name] = value }
        }
        return .values([try GraphQLOperation.parse(object, variablesText: variablesText)], batch: false)
    }

    private static func formDecode(_ value: Substring) -> String? {
        value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    private static func envelopes<Element: Equatable & Sendable>(
        _ text: String, field: String, parse: ([String: Any], String?) throws -> Element,
        invalid: () -> Element
    ) throws -> Envelopes<Element> {
        do {
            // Read the original field ranges from strict JSON so large numbers, escapes, and source
            // spelling remain intact for display, even when Foundation's decoded representation rounds them.
            var cursor = HARJSON(preview: text)
            let bytes = Array(text.utf8)
            try cursor.acceptBOM()
            if try cursor.nextValueByte() == 123 {
                let value = try envelope(&cursor, bytes: bytes, field: field, parse: parse, invalid: invalid)
                try cursor.verifyEnd()
                return .values([value], batch: false)
            }
            guard try cursor.nextValueByte() == 91 else {
                return .unavailable("Expected a GraphQL JSON object or nonempty batch")
            }
            var values: [Element] = []
            try cursor.array { cursor in
                try Task.checkCancellation()
                guard values.count < batchLimit else { throw GraphQLDocument.Problem.limit }
                let value = try envelope(&cursor, bytes: bytes, field: field, parse: parse, invalid: invalid)
                values.append(value)
            }
            try cursor.verifyEnd()
            guard !values.isEmpty else { return .unavailable("Expected a nonempty GraphQL batch") }
            return .values(values, batch: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch GraphQLDocument.Problem.limit {
            return .unavailable("GraphQL batch exceeds \(batchLimit) entries")
        } catch {
            return .unavailable(text.isEmpty ? "Empty body" : "Invalid or unsupported GraphQL JSON")
        }
    }

    private static func envelope<Element>(
        _ cursor: inout HARJSON, bytes: [UInt8], field: String,
        parse: ([String: Any], String?) throws -> Element, invalid: () -> Element
    ) throws -> Element {
        guard try cursor.nextValueByte() == 123 else {
            try validateJSON(&cursor)
            return invalid()
        }
        let start = cursor.offset
        let fieldKey = Data(field.utf8)
        var seen = Set<Data>()
        var rawField: String?
        try cursor.objectMembers { cursor, key in
            guard seen.insert(key).inserted else { throw cursor.problem("Duplicate object key.") }
            _ = try cursor.nextValueByte()
            let fieldStart = cursor.offset
            try validateJSON(&cursor)
            if key == fieldKey { rawField = String(decoding: bytes[fieldStart..<cursor.offset], as: UTF8.self) }
        }
        let data = Data(bytes[start..<cursor.offset])
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return invalid() }
        return try parse(object, rawField)
    }

    /// Validate complete JSON, bounded depth and unique object keys before Foundation decodes it.
    static func json(_ text: String) throws -> Any {
        guard text.utf8.count <= byteLimit else { throw GraphQLDocument.Problem.limit }
        var cursor = HARJSON(preview: text)
        try cursor.acceptBOM()
        try validateJSON(&cursor)
        try cursor.verifyEnd()
        return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
    }

    private static func validateJSON(_ cursor: inout HARJSON) throws {
        try Task.checkCancellation()
        switch try cursor.nextValueByte() {
        case 123:
            var keys = Set<Data>()
            try cursor.objectMembers { cursor, key in
                guard keys.insert(key).inserted else { throw cursor.problem("Duplicate object key.") }
                try validateJSON(&cursor)
            }
        case 91:
            try cursor.array { try validateJSON(&$0) }
        default: try cursor.skipValue()
        }
    }

    static func pretty(_ value: Any) throws -> String {
        try Task.checkCancellation()
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        // The decoded envelope is bounded already; its indentation can expand considerably.
        guard data.count <= byteLimit else { return "JSON exceeds the display limit" }
        return String(decoding: data, as: UTF8.self)
    }
}
