import Foundation
import Observation

enum ValueTraceInput {
    static func normalized(_ selection: String) -> String? {
        guard selection.utf16.count <= 512 else { return nil }
        var value = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.count >= 2, value.first == "\"", value.last == "\"" {
            value = (try? JSONDecoder().decode(String.self, from: Data(value.utf8)))
                ?? String(value.dropFirst().dropLast())
        }
        guard (1...256).contains(value.utf8.count),
              value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !value.allSatisfy(\.isWhitespace) else { return nil }
        return value
    }
}

struct ValueTraceDestination: Equatable {
    let location: ValueTrace.Location
    let revision: UUID
}

/// A snapshot of all retained traffic. Only the running task needs the selected value or body readers.
@MainActor
@Observable
final class ValueTraceSession {
    let arrivals: [String: Int]
    private(set) var result: ValueTrace.Result?
    private(set) var failed = false
    private(set) var destination: ValueTraceDestination?
    private(set) var position: Int?
    private var changed = Set<String>()
    private var firstRetained: [String: Int] = [:]
    @ObservationIgnored private var matchedIDs: Set<String>?
    @ObservationIgnored private(set) var task: Task<Void, Never>?

    init(value: String, snapshot: [TrafficFlow], spools: [String: BodySpool], arrivals: [String: Int]) {
        self.arrivals = arrivals
        task = Task { [weak self] in
            let outcome = await offMainResult { try ValueTrace.scan(value, flows: snapshot, spools: spools) }
            guard let self, !Task.isCancelled else { return }
            task = nil
            switch outcome {
            case .success(let response):
                matchedIDs = Set(response.hits.map(\.flowID))
                result = response
            case .failure:
                failed = true
            }
        }
    }

    deinit { task?.cancel() }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func invalidate(_ id: String) {
        guard arrivals[id] != nil, matchedIDs?.contains(id) != false, !changed.contains(id) else { return }
        changed.insert(id)
        if let position, result?.hits[position].flowID == id { clearDestination() }
    }

    // Message records are immutable. A new message by itself cannot invalidate a previous link.
    func discardMessages(_ id: String, before sequence: Int) {
        guard arrivals[id] != nil, matchedIDs?.contains(id) != false else { return }
        firstRetained[id] = sequence
        if let position, let hit = result?.hits[position], !canOpen(hit) { clearDestination() }
    }

    func canOpen(_ hit: ValueTrace.Hit) -> Bool {
        guard !changed.contains(hit.flowID) else { return false }
        if case .webSocket(let sequence, _) = hit.location {
            return sequence >= (firstRetained[hit.flowID] ?? 0)
        }
        return true
    }

    func clearDestination() {
        if position != nil {
            position = nil
            destination = nil
        }
    }

    func open(_ index: Int, in store: FlowStore) {
        guard store.valueTrace === self, let hits = result?.hits, hits.indices.contains(index) else { return }
        let hit = hits[index]
        guard canOpen(hit), let flow = store.flows[hit.flowID],
              store.rows[hit.flowID]?.arrival == arrivals[hit.flowID] else { return }
        if case .webSocket(let sequence, let fromClient) = hit.location {
            guard flow.webSocket?.messages.contains(where: { $0.sequence == sequence && $0.fromClient == fromClient }) == true
            else { return }
        }
        store.selectOriginal(hit.flowID)
        position = index
        destination = ValueTraceDestination(location: hit.location, revision: UUID())
    }
}

extension FlowStore {
    func traceValue(_ selection: String, from source: ResponseReference) {
        guard retainsResponseRow(source), selected?.id == source.flowID,
              let value = ValueTraceInput.normalized(selection) else { return }
        valueTrace?.cancel()
        var spools: [String: BodySpool] = [:]
        let snapshot = order.compactMap { flows[$0] }
        for flow in snapshot where flow.request.stored?.onDisk == true || flow.response.stored?.onDisk == true {
            spools[flow.id] = bodySpool(for: flow)
        }
        valueTrace = ValueTraceSession(value: value, snapshot: snapshot, spools: spools, arrivals: rows.mapValues(\.arrival))
    }

    func dismissValueTrace() {
        guard let valueTrace else { return }
        valueTrace.cancel()
        self.valueTrace = nil
    }
}
