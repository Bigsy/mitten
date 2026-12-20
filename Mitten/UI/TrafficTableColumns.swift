import AppKit
import SwiftUI

@MainActor
final class TrafficColumnLayout {
    private static let widthsKey = "trafficColumnWidths"
    private static let visibleKey = "trafficVisibleColumns"
    private static let defaultColumns = Set(TrafficTableSort.Column.standard)
    private let defaults: UserDefaults?
    private var widths: [String: Double]
    private var visible: Set<TrafficTableSort.Column>

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        widths = defaults?.dictionary(forKey: Self.widthsKey) as? [String: Double] ?? [:]
        if let saved = defaults?.stringArray(forKey: Self.visibleKey) {
            visible = Set(saved.compactMap(TrafficTableSort.Column.init(rawValue:))).subtracting([.header])
        } else {
            visible = Self.defaultColumns
        }
        if visible.isEmpty { visible = Self.defaultColumns }
    }

    var visibleCount: Int { visible.count }
    var hasChanges: Bool { !widths.isEmpty || visible != Self.defaultColumns }

    func isHidden(_ column: TrafficTableSort.Column) -> Bool { !visible.contains(column) }

    func toggle(_ column: TrafficTableSort.Column) {
        guard column != .header else { return }
        if visible.contains(column) {
            guard visibleCount > 1 else { return }
            visible.remove(column)
        } else {
            visible.insert(column)
        }
        defaults?.set(TrafficTableSort.Column.builtIn.filter(visible.contains).map(\.rawValue), forKey: Self.visibleKey)
    }

    func width(for identifier: NSUserInterfaceItemIdentifier) -> CGFloat? {
        guard let width = widths[identifier.rawValue], width.isFinite, width > 0 else { return nil }
        return CGFloat(width)
    }

    func save(_ column: NSTableColumn) {
        widths[column.identifier.rawValue] = Double(column.width)
        defaults?.set(widths, forKey: Self.widthsKey)
    }

    func forgetWidth(_ identifier: NSUserInterfaceItemIdentifier) {
        if widths.removeValue(forKey: identifier.rawValue) != nil {
            defaults?.set(widths, forKey: Self.widthsKey)
        }
    }

    func reset() {
        widths.removeAll()
        visible = Self.defaultColumns
        defaults?.removeObject(forKey: Self.widthsKey)
        defaults?.removeObject(forKey: Self.visibleKey)
    }
}

extension TrafficCustomColumn {
    var identifier: NSUserInterfaceItemIdentifier {
        id == Self.previewID ? TrafficTableSort.Column.header.identifier : .init("Custom-" + id.uuidString)
    }
}

extension NSTableColumn {
    /// The traffic column this table column shows, by its identifier.
    var kind: TrafficTableSort.Column? {
        identifier.rawValue.hasPrefix("Custom-") ? .header : TrafficTableSort.Column(rawValue: identifier.rawValue)
    }
}

struct TrafficTableSort: Equatable {
    /// Arrival order, ascending: the table's default.
    static let arrival = TrafficTableSort()

    enum Column: String, CaseIterable {
        case arrival = "#", method = "Method", url = "URL", app = "App"
        case status = "Status", duration = "Duration", size = "Size"
        case transport = "Protocol", host = "Host", path = "Path", query = "Query"
        case code = "Status Code", statusText = "Status Text"
        case date = "Date", started = "Started", finished = "Finished"
        case requestBody = "Request Body Size", responseBody = "Response Body Size"
        case destination = "Destination", tools = "Tools", note = "Note", header = "TrafficHeader"

        static let standard: [Self] = [.arrival, .method, .url, .app, .status, .duration, .size]
        static let builtIn = allCases.filter { $0 != .header }
        static let extra = builtIn.filter { !standard.contains($0) }
        var identifier: NSUserInterfaceItemIdentifier { .init(rawValue) }

        var widths: (initial: CGFloat, minimum: CGFloat) {
            switch self {
            case .arrival: return (42, 38)
            case .method: return (50, 46)
            case .url: return (132, 132)
            case .app: return (76, 56)
            case .status: return (62, 54)
            case .duration: return (64, 56)
            case .size: return (54, 42)
            case .transport, .code: return (88, 70)
            case .date, .started, .finished: return (105, 72)
            case .requestBody, .responseBody: return (140, 96)
            case .host, .path, .query, .destination, .note: return (180, 72)
            case .statusText, .tools: return (144, 72)
            case .header: return (144, 75)
            }
        }

        func text(for row: TrafficRow) -> String? {
            switch self {
            case .transport: return row.transport
            case .host: return row.hostname
            case .path: return row.urlPath
            case .query: return row.urlQuery
            case .code: return row.statusCode.map(String.init)
            case .statusText: return row.statusDescription
            case .date:
                return row.started.map { Date(timeIntervalSince1970: $0).formatted(date: .numeric, time: .omitted) }
            case .started, .finished:
                let timestamp = self == .started ? row.started : row.ended
                return timestamp.map { Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .standard) }
            case .destination: return row.destination
            case .tools: return row.tools
            case .note: return row.note
            default: return nil
            }
        }
    }

    var column: Column = .arrival
    var ascending = true
    var customKey: String?
    var key: String { customKey ?? column.rawValue }

    func sorted(_ rows: [TrafficRow], customValue: (String) -> TrafficHeaderCellValue? = { _ in nil }) -> [TrafficRow] {
        switch column {
        case .arrival:
            guard rows.count > 1 else { return rows }
            var previous = rows[0].arrival
            for index in 1..<rows.count {
                let arrival = rows[index].arrival
                // The store orders rows by start time, which can diverge from arrival order.
                guard previous < arrival else {
                    return rows.sorted { ascending ? $0.arrival < $1.arrival : $0.arrival > $1.arrival }
                }
                previous = arrival
            }
            return ascending ? rows : Array(rows.reversed())
        case .method: return ordered(rows) { $0.method }
        case .url: return ordered(rows) { $0.host.lowercased() + $0.path }
        case .app: return ordered(rows) { $0.appName.lowercased() }
        case .status: return ordered(rows) { $0.statusCode.map(String.init) ?? $0.status }
        case .duration:
            let now = Date().timeIntervalSince1970
            return ordered(rows) { row in
                row.milliseconds ?? row.openTunnelStarted.map { max(0, (now - $0) * 1000) }
            }
        case .size: return ordered(rows) { $0.bytes }
        case .requestBody: return ordered(rows) { $0.requestBytes }
        case .responseBody: return ordered(rows) { $0.responseBytes }
        case .code: return ordered(rows) { $0.statusCode }
        case .date, .started: return ordered(rows) { $0.started }
        case .finished: return ordered(rows) { $0.ended }
        case .transport, .host, .path, .query, .statusText, .destination, .tools, .note:
            return ordered(rows) { row in
                let value = column.text(for: row)
                return column == .path || column == .query ? value : value?.lowercased()
            }
        case .header:
            return ordered(rows) { row -> String? in
                guard let value = customValue(row.id) else { return nil }
                return value.hasMatch ? value.text.lowercased() : nil
            }
        }
    }

    private func ordered<Key: Comparable>(_ rows: [TrafficRow], by key: (TrafficRow) -> Key?) -> [TrafficRow] {
        rows.map { (row: $0, key: key($0)) }.sorted { left, right in
            switch (left.key, right.key) {
            case (let a?, let b?) where a != b: return ascending ? a < b : a > b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return left.row.arrival < right.row.arrival
            }
        }.map(\.row)
    }
}
