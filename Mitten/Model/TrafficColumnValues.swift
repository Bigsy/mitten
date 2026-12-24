import Foundation
import Observation

/// Only requested rows are queued. Scrolling requests visible cells, sorting requests the entire
/// filtered list. Keep one bounded batch of body sources in flight, never a capture of full bodies.
@MainActor @Observable
final class TrafficColumnValues {
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var definitions: [TrafficCustomColumn] = []
    @ObservationIgnored private var selections: [JSONColumns] = []
    @ObservationIgnored private var entries: [String: Entry] = [:]
    @ObservationIgnored private var pending: [String: Entry] = [:]
    @ObservationIgnored private var metadataSort: TrafficCustomColumn?
    @ObservationIgnored private var sortValues: [String: TrafficHeaderCellValue] = [:]
    @ObservationIgnored private var lastDelivery = ContinuousClock.now
    @ObservationIgnored private var worker: Task<Void, Never>?

    private final class Entry {
        var values: [UUID: TrafficHeaderCellValue] = [:]
    }

    func configure(_ columns: [TrafficCustomColumn], sorting active: TrafficCustomColumn? = nil) {
        let metadata = active?.jsonSide == nil ? active : nil
        if metadata != metadataSort {
            metadataSort = metadata
            sortValues.removeAll()
        }
        let paths = columns.filter { $0.jsonSide != nil }
        guard paths != definitions else { return }
        clear()
        definitions = paths
        selections = StoredRecord.Side.allCases.compactMap { JSONColumns(side: $0, definitions: paths) }
    }

    func clear() {
        worker?.cancel()
        worker = nil
        pending.removeAll()
        entries.removeAll()
        sortValues.removeAll()
    }

    func invalidate(_ id: String) {
        if metadataSort != nil { sortValues[id] = nil }
        guard entries.removeValue(forKey: id) != nil else { return }
        pending.removeValue(forKey: id)
        revision &+= 1
    }

    func value(for column: TrafficCustomColumn, id: String, store: FlowStore) -> TrafficHeaderCellValue {
        guard column.jsonSide != nil else {
            // Avoid reparsing every retained URL on each live refresh of a sorted table.
            guard metadataSort == column else { return column.value(flow: store.flows[id]) }
            if let cached = sortValues[id] { return cached }
            guard let flow = store.flows[id] else { return column.value(flow: nil) }
            let value = column.value(flow: flow)
            sortValues[id] = value
            return value
        }
        if let value = entries[id]?.values[column.id] { return value }
        if entries[id] == nil, store.flows[id] != nil {
            let entry = Entry()
            entries[id] = entry
            pending[id] = entry
            if worker == nil {
                worker = Task { [weak self, weak store] in
                    while !Task.isCancelled, let self, let store, !self.pending.isEmpty {
                        await self.runBatch(store)
                    }
                    if !Task.isCancelled { self?.worker = nil }
                }
            }
        }
        return .init(text: "…", spokenValue: "Checking JSON path.")
    }

    private struct JSONColumns: Sendable {
        let side: StoredRecord.Side
        let ids: [UUID]
        let selection: TrafficJSONPath.Selection

        init?(side: StoredRecord.Side, definitions: [TrafficCustomColumn]) {
            let columns = definitions.compactMap { column -> (UUID, TrafficJSONPath)? in
                guard column.jsonSide == side, let path = TrafficJSONPath(column.name) else { return nil }
                return (column.id, path)
            }
            guard !columns.isEmpty else { return nil }
            self.side = side
            ids = columns.map(\.0)
            selection = .init(columns.map(\.1))
        }
    }

    private struct Job: Sendable {
        let id: String
        let source: BodySource
        let columns: JSONColumns

        func resolve() throws -> [UUID: TrafficHeaderCellValue] {
            let body = try source.load(allowHARText: true)
            try Task.checkCancellation()
            let values: [TrafficHeaderCellValue]
            switch body {
            case .unavailable(let reason):
                let large = reason == BodyPair.sizeMessage
                let value = TrafficHeaderCellValue(text: large ? "Too large" : "—",
                                                   spokenValue: large ? "Body exceeds the 256 KiB column limit." : reason)
                values = Array(repeating: value, count: columns.ids.count)
            case .text(let text) where text.isEmpty:
                let value = TrafficHeaderCellValue(text: "—", spokenValue: "Empty body.")
                values = Array(repeating: value, count: columns.ids.count)
            case .text(let text):
                values = try columns.selection.values(in: text)
            }
            return Dictionary(zip(columns.ids, values), uniquingKeysWith: { _, new in new })
        }
    }

    private func runBatch(_ store: FlowStore) async {
        let batch = Array(pending.prefix(32))
        var jobs: [Job] = []
        for (id, _) in batch {
            pending[id] = nil
            guard let flow = store.flows[id] else { continue }
            for columns in selections {
                let source = BodySource.inspection(of: flow, side: columns.side, spool: store.bodySpool(for: flow),
                                                   availability: store.completeBodies(for: flow))
                jobs.append(Job(id: id, source: source, columns: columns))
            }
        }
        let task = Task.detached(priority: .utility) { [jobs] in
            var results: [String: [UUID: TrafficHeaderCellValue]] = [:]
            for job in jobs {
                results[job.id, default: [:]].merge(try job.resolve()) { _, new in new }
            }
            return results
        }
        let results = await withTaskCancellationHandler {
            try? await task.value
        } onCancel: { task.cancel() }
        guard !Task.isCancelled, let results else { return }
        // Evictions, late responses and re-opened recordings can reuse a flow ID.
        for (id, entry) in batch where entries[id] === entry {
            entry.values = results[id] ?? [:]
        }
        // Coalesce progress so a sort over thousands of rows does not redraw for every batch.
        let now = ContinuousClock.now
        if pending.isEmpty || now - lastDelivery >= .milliseconds(100) {
            lastDelivery = now
            revision &+= 1
        }
    }
}
