import Foundation
import Observation

/// Only requested rows are queued. Scrolling requests visible cells, sorting requests the entire
/// filtered list. Keep one bounded batch of body sources in flight, never a capture of full bodies.
@MainActor @Observable
final class TrafficColumnValues {
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var definitions: [TrafficCustomColumn] = []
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

    private struct Job: Sendable {
        let id: String
        let source: BodySource
        let columns: [TrafficCustomColumn]

        func resolve() throws -> [UUID: TrafficHeaderCellValue] {
            let body = try source.load(allowHARText: true)
            var result: [UUID: TrafficHeaderCellValue] = [:]
            for column in columns {
                try Task.checkCancellation()
                switch body {
                case .unavailable(let reason):
                    let large = reason == BodyPair.sizeMessage
                    result[column.id] = .init(text: large ? "Too large" : "—",
                                              spokenValue: large ? "Body exceeds the 256 KiB column limit." : reason)
                case .text(let text) where text.isEmpty:
                    result[column.id] = .init(text: "—", spokenValue: "Empty body.")
                case .text(let text):
                    result[column.id] = TrafficJSONPath(column.name)?.value(in: text)
                }
            }
            return result
        }
    }

    private func runBatch(_ store: FlowStore) async {
        let batch = Array(pending.prefix(32))
        let sides = StoredRecord.Side.allCases.map { side in
            (side, definitions.filter { $0.jsonSide == side })
        }
        var jobs: [Job] = []
        for (id, _) in batch {
            pending[id] = nil
            guard let flow = store.flows[id] else { continue }
            for (side, columns) in sides where !columns.isEmpty {
                let source = BodySource.inspection(of: flow, side: side, spool: store.bodySpool(for: flow),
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
