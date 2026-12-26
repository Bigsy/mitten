import Foundation
import Observation

struct TrafficHeaderColumn: Equatable, Sendable {
    typealias Side = StoredRecord.Side

    let side: Side
    let name: String
    private let foldedName: [UInt8]

    init?(side: Side, name: String) {
        let name = name.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard name.utf8.count <= 128, ReplayDraft.token(name) else { return nil }
        self.side = side
        self.name = name
        foldedName = name.utf8.map(Self.foldASCII)
    }

    var title: String { "\(side.title) · \(name)" }

    func matches(_ retainedName: String) -> Bool {
        let bytes = retainedName.utf8
        return bytes.count == foldedName.count && zip(bytes, foldedName).allSatisfy { Self.foldASCII($0) == $1 }
    }

    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
}

struct TrafficCustomColumn: Identifiable, Equatable, Sendable {
    enum Source: String, CaseIterable, Codable, Sendable {
        case requestHeader, responseHeader, query, requestJSON, responseJSON

        var title: String {
            switch self {
            case .requestHeader: "Request Header"
            case .responseHeader: "Response Header"
            case .query: "Query Parameter"
            case .requestJSON: "Request JSON"
            case .responseJSON: "Response JSON"
            }
        }
    }

    let id: UUID
    let source: Source
    let name: String
    let label: String
    let header: TrafficHeaderColumn?

    // Stable identity for single-column preview fixtures.
    static let previewID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    init?(id: UUID = UUID(), source: Source, name: String, label: String = "") {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.utf8.count <= 128 else { return nil }
        switch source {
        case .requestHeader, .responseHeader:
            guard let header = TrafficHeaderColumn(side: source == .requestHeader ? .request : .response, name: name)
            else { return nil }
            self.name = header.name
            self.header = header
        case .query:
            guard !name.isEmpty, name.utf8.count <= 256 else { return nil }
            self.name = name
            header = nil
        case .requestJSON, .responseJSON:
            guard TrafficJSONPath(name) != nil else { return nil }
            self.name = name
            header = nil
        }
        self.id = id
        self.source = source
        self.label = label
    }

    init(header: TrafficHeaderColumn) {
        id = Self.previewID
        source = header.side == .request ? .requestHeader : .responseHeader
        name = header.name
        label = ""
        self.header = header
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.source == rhs.source
            && lhs.name.utf8.elementsEqual(rhs.name.utf8) && lhs.label.utf8.elementsEqual(rhs.label.utf8)
    }

    var detail: String {
        header?.title ?? "\(source.title) · \(FormattedPayload.visibleText(name))"
    }

    var title: String { label.isEmpty ? detail : FormattedPayload.visibleText(label) }

    var jsonSide: StoredRecord.Side? {
        switch source {
        case .requestJSON: .request
        case .responseJSON: .response
        default: nil
        }
    }

    func value(flow: TrafficFlow?) -> TrafficHeaderCellValue {
        if let header { return TrafficHeaderCellValue(column: header, flow: flow) }
        guard source == .query else {
            return TrafficHeaderCellValue(text: "—", spokenValue: "JSON value unavailable.")
        }
        return TrafficHeaderCellValue(queryName: name, flow: flow)
    }
}

struct TrafficHeaderCellValue: Equatable, Sendable {
    let text: String
    let repeats: Int
    let partial: Bool
    let hasMatch: Bool
    let spokenValue: String

    init(column: TrafficHeaderColumn, flow: TrafficFlow?) {
        let message = flow?.message(column.side)
        if flow?.tunnel != nil {
            self.init(text: "—", spokenValue: "No HTTP headers.")
            return
        }

        var first: String?
        var count = 0
        if let headers = message?.headers {
            for header in headers where column.matches(header.name) {
                if count == 0 { first = header.value }
                count += 1
            }
        }
        let partial = message?.headersTruncated == true
        guard let first else {
            if partial {
                self.init(text: "Partial", partial: true,
                          spokenValue: "Header not found in retained fields. Headers were truncated.")
            } else if message?.headers != nil {
                self.init(text: "—", spokenValue: "Header not present in retained headers.")
            } else if column.side == .response && flow?.isPending == true {
                self.init(text: "—", spokenValue: "Response headers pending.")
            } else {
                self.init(text: "—", spokenValue: "Headers unavailable.")
            }
            return
        }

        self.init(first: first, count: count, partial: partial, inspectorLocation: "Headers",
                  partialNote: "Headers were truncated.")
    }

    init(queryName: String, flow: TrafficFlow?) {
        guard flow?.tunnel == nil else {
            self.init(text: "—", spokenValue: "No HTTP query parameters.")
            return
        }
        let partial = flow?.urlTruncated == true
        guard let url = flow?.url else {
            self.init(text: partial ? "Partial" : "—", partial: partial,
                      spokenValue: partial ? "Request URL was truncated." : "Request URL unavailable.")
            return
        }

        // Split the captured bytes before decoding. URLComponents can re-escape the entire
        // query when even one unrelated field contains a malformed escape or raw Unicode.
        let bytes = url.utf8
        let fragment = bytes.firstIndex(of: 0x23) ?? bytes.endIndex
        var first: String?
        var count = 0
        if let question = bytes[..<fragment].firstIndex(of: 0x3f) {
            var start = bytes.index(after: question)
            while start < fragment {
                let end = bytes[start..<fragment].firstIndex(of: 0x26) ?? fragment
                // A separator or fragment proves the last retained field wasn't cut short.
                if partial && end == bytes.endIndex { break }
                let equals = bytes[start..<end].firstIndex(of: 0x3d) ?? end
                let name = String(decoding: bytes[start..<equals], as: UTF8.self)
                if name.removingPercentEncoding?.utf8.elementsEqual(queryName.utf8) == true {
                    if count == 0 {
                        first = String(decoding: bytes[equals..<end].dropFirst(), as: UTF8.self)
                    }
                    count += 1
                }
                if end == fragment { break }
                start = bytes.index(after: end)
            }
        }
        guard let first else {
            self.init(text: partial ? "Partial" : "—", partial: partial,
                      spokenValue: partial ? "Query parameter not found in retained fields. Request URL was truncated."
                      : "Query parameter not present in the request URL.")
            return
        }
        guard let value = first.removingPercentEncoding else {
            self.init(text: "—", repeats: count - 1, partial: partial,
                      spokenValue: "Query parameter value could not be decoded." + (partial ? " Request URL was truncated." : ""))
            return
        }
        self.init(first: value, count: count, partial: partial, inspectorLocation: "the request URL",
                  partialNote: "Request URL was truncated.")
    }

    private init(first: String, count: Int, partial: Bool, inspectorLocation: String, partialNote: String) {
        let prefix = first.unicodeScalars.prefix(256)
        let capped = prefix.endIndex != first.unicodeScalars.endIndex
        let value = FormattedPayload.visibleText(String(prefix)) + (capped ? "…" : "")
        let repeats = count - 1
        let spoken = (first.isEmpty ? "Empty value." : (capped ? "Value preview: \(value)" : value))
            + (repeats == 0 ? "" : " · \(repeats) additional retained \(repeats == 1 ? "occurrence" : "occurrences"). See \(inspectorLocation) in the inspector.")
            + (partial ? " · Partial. \(partialNote)" : "")
        self.init(text: first.isEmpty ? "Empty" : value, repeats: repeats, partial: partial, hasMatch: true, spokenValue: spoken)
    }

    init(text: String, repeats: Int = 0, partial: Bool = false, hasMatch: Bool = false, spokenValue: String) {
        self.text = text
        self.repeats = repeats
        self.partial = partial
        self.hasMatch = hasMatch
        self.spokenValue = spokenValue
    }
}

@Observable
final class TrafficHeaderColumnPreference {
    private struct SavedCustom: Codable {
        let id: UUID
        let source: TrafficCustomColumn.Source
        let name: String
        let label: String

        init(_ column: TrafficCustomColumn) {
            id = column.id
            source = column.source
            name = column.name
            label = column.label
        }

        var validated: TrafficCustomColumn? {
            guard let column = TrafficCustomColumn(id: id, source: source, name: name, label: label),
                  column.name.utf8.elementsEqual(name.utf8), column.label.utf8.elementsEqual(label.utf8) else { return nil }
            return column
        }
    }

    private struct SavedEntry: Decodable {
        let column: TrafficCustomColumn?

        init(from decoder: Decoder) {
            column = (try? SavedCustom(from: decoder))?.validated
        }
    }

    static let limit = 8
    private static let customKey = "trafficCustomColumns.v1"
    @ObservationIgnored private let defaults: UserDefaults?
    private(set) var columns: [TrafficCustomColumn] = []
    var column: TrafficHeaderColumn? { columns.first?.header }

    // Previews can override the setting without reading or writing the user's preferences.
    init(defaults: UserDefaults? = .standard, override: TrafficHeaderColumn? = nil) {
        self.defaults = defaults
        if let defaults {
            if let data = defaults.data(forKey: Self.customKey),
               let entries = try? JSONDecoder().decode([SavedEntry].self, from: data) {
                columns = Self.normalized(entries.compactMap(\.column))
            }
        } else {
            columns = override.map { [TrafficCustomColumn(header: $0)] } ?? []
        }
    }

    func setColumns(_ columns: [TrafficCustomColumn]) {
        self.columns = Self.normalized(columns)
        if let data = try? JSONEncoder().encode(self.columns.map(SavedCustom.init)) {
            defaults?.set(data, forKey: Self.customKey)
        }
    }

    func set(_ column: TrafficHeaderColumn?) {
        setColumns(column.map { [TrafficCustomColumn(header: $0)] } ?? [])
    }

    private static func normalized(_ columns: [TrafficCustomColumn]) -> [TrafficCustomColumn] {
        var ids = Set<UUID>()
        return Array(columns.filter { ids.insert($0.id).inserted }.prefix(limit))
    }
}
