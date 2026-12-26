import Foundation

struct RequestImport: Sendable {
    struct ManualURL: Sendable {
        let reason: String
        let target: String
    }

    struct Entry: Identifiable, Sendable {
        let id: Int
        let name: String
        let context: String?
        let request: Result<ReplayDraft, Problem>
        var manualURL: ManualURL? = nil
    }

    typealias Problem = MessageError

    typealias Object = [String: Any]
    static let maximumBytes = 8 * 1024 * 1024
    let name: String
    let entries: [Entry]

    static func readJSON(from url: URL, invalid: Problem) throws -> Object {
        try Task.checkCancellation()
        guard url.isFileURL else { throw Problem("Choose a local JSON file.") }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let tooLarge = Problem("JSON import files can be up to \(ByteSize.text(maximumBytes)).")
        let file: RegularFile
        do { file = try RegularFile.open(url, limit: maximumBytes) }
        catch RegularFile.Failure.unopenable { throw Problem("Could not open the JSON file.") }
        catch RegularFile.Failure.tooLarge { throw tooLarge }
        catch { throw Problem("Choose a regular JSON file.") }
        defer { file.close() }
        let data: Data
        do { data = try file.readBounded(limit: maximumBytes, checkCancellation: true) }
        catch RegularFile.Failure.tooLarge { throw tooLarge }
        try Task.checkCancellation()
        guard let text = jsonText(data) else { throw invalid }
        var json = HARJSON(preview: text)
        do {
            try json.acceptBOM()
            guard let object = try readValue(&json) as? Object else { throw invalid }
            try json.verifyEnd()
            return object
        } catch HARImport.Problem.invalid(_, let reason) {
            throw Problem("\(invalid.message) \(reason)")
        }
    }

    /// Preserve the UTF-16 and UTF-32 exports that Foundation accepts, with or without a BOM.
    /// The first JSON token or whitespace is ASCII, so the first four bytes identify the byte order.
    private static func jsonText(_ data: Data) -> String? {
        let bytes = Array(data.prefix(4))
        let encoding: String.Encoding
        if bytes.starts(with: [0, 0, 0xfe, 0xff]) || bytes.starts(with: [0xff, 0xfe, 0, 0]) { encoding = .utf32 }
        else if bytes.starts(with: [0xfe, 0xff]) || bytes.starts(with: [0xff, 0xfe]) { encoding = .utf16 }
        else if bytes.starts(with: [0, 0, 0]) { encoding = .utf32BigEndian }
        else if bytes.dropFirst().starts(with: [0, 0, 0]) { encoding = .utf32LittleEndian }
        else if bytes.first == 0 { encoding = .utf16BigEndian }
        else if bytes.dropFirst().first == 0 { encoding = .utf16LittleEndian }
        else { return String(validating: data, as: UTF8.self) }
        let width = [String.Encoding.utf16, .utf16BigEndian, .utf16LittleEndian].contains(encoding) ? 2 : 4
        guard data.count.isMultiple(of: width) else { return nil }
        return String(data: data, encoding: encoding)
    }

    /// Foundation dictionaries silently collapse repeated fields. Check them while parsing and
    /// keep numbers as literals so an inline example cannot round an identifier or decimal.
    private struct NumberLiteral {
        let spelling: String
    }

    private static func readValue(_ json: inout HARJSON) throws -> Any {
        try Task.checkCancellation()
        switch try json.nextValueByte() {
        case 123:
            var object: Object = [:]
            try json.objectMembers { json, key in
                let name = String(decoding: key, as: UTF8.self)
                guard object[name] == nil else { throw Problem("The JSON file contains duplicate object keys.") }
                object[name] = try readValue(&json)
            }
            return object
        case 91:
            var array: [Any] = []
            try json.array { array.append(try readValue(&$0)) }
            return array
        case 34: return String(decoding: try json.stringBytes(), as: UTF8.self)
        case 116: try json.literal("true".utf8); return true
        case 102: try json.literal("false".utf8); return false
        case 110: try json.literal("null".utf8); return NSNull()
        default:
            return NumberLiteral(spelling: try json.number(limit: maximumBytes))
        }
    }

    static func boolean(_ value: Any?) -> Bool? { value as? Bool }

    /// Compact, deterministic JSON for the draft. Only validated number tokens bypass the encoder.
    static func exampleData(_ example: Any) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = Data()
        func append(_ value: Any) throws {
            try Task.checkCancellation()
            guard data.count <= BodyPreview.limit else { throw Problem("Edited request exceeds the replay size limit.") }
            switch value {
            case let object as Object:
                data.append(123)
                for (index, field) in object.sorted(by: { $0.key < $1.key }).enumerated() {
                    if index > 0 { data.append(44) }
                    data.append(try encoder.encode(field.key))
                    data.append(58)
                    try append(field.value)
                }
                data.append(125)
            case let array as [Any]:
                data.append(91)
                for (index, item) in array.enumerated() {
                    if index > 0 { data.append(44) }
                    try append(item)
                }
                data.append(93)
            case let number as NumberLiteral: data.append(contentsOf: number.spelling.utf8)
            case let text as String: data.append(try encoder.encode(text))
            case let flag as Bool: data.append(contentsOf: (flag ? "true" : "false").utf8)
            case is NSNull: data.append(contentsOf: "null".utf8)
            default: throw Problem("Invalid JSON example.")
            }
        }
        try append(example)
        return data
    }

    static func label(_ value: Any?, fallback: String) -> String {
        guard let text = value as? String, !text.isEmpty else { return fallback }
        return String(text.unicodeScalars.prefix(160))
    }
}
