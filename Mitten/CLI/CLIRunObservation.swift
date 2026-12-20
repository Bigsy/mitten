import Foundation

/// One observation on a ready Loopback project. It retains only bounded CLI metadata.
@MainActor
final class CLIRunObservation {
    struct Origin: Equatable {
        static let host = "127.0.0.1"
        let port: UInt16
        var url: String { "https://\(Self.host):\(port)" }

        func matches(_ event: FlowEvent) -> Bool {
            guard event.urlTruncated != true, let url = event.url, url.hasPrefix("https://") else { return false }
            let authority = url.utf8.dropFirst(8).prefix { $0 != 47 && $0 != 63 && $0 != 35 }
            guard authority.elementsEqual("\(Self.host):\(port)".utf8) ||
                    (port == 443 && authority.elementsEqual(Self.host.utf8)) else { return false }
            guard let parsed = URL(string: url, encodingInvalidCharacters: false) else { return false }
            return parsed.fragment == nil
        }
    }

    private enum Phase {
        case observing(marker: String)
        case deliveringPrefix(marker: String, until: ContinuousClock.Instant)
        case draining(until: ContinuousClock.Instant)
        case finished(state: String)
    }

    private enum Reason: String, CaseIterable {
        case timeout, pending, limit, evicted, loss
    }

    private struct Entry {
        var row: CLIRow
        var evicted = false
    }

    private static let rowLimit = 100
    let id = UUID()
    private let origin: Origin
    private let deadline: ContinuousClock.Instant
    private var phase: Phase
    private var timer: Task<Void, Never>?
    private weak var fenceSocket: EventSocket?
    private var matched = 0
    private var entries: [Entry] = []
    private var indices: [String: Int] = [:]
    private struct OfferSource {
        let id: String
        var retained = true
    }
    private var offerSources: [String: OfferSource] = [:]
    private var reasons: Set<Reason> = []

    init(origin: Origin, deadline: ContinuousClock.Instant) {
        self.origin = origin
        self.deadline = deadline
        phase = .observing(marker: UUID().uuidString)
        schedule(at: deadline)
    }

    deinit { timer?.cancel() }

    func readiness(at now: ContinuousClock.Instant) -> CLIRunSummary {
        guard case .observing(let marker) = phase else { return summary }
        return CLIRunSummary(id: id.uuidString, state: "ready", marker: marker,
                             expiresIn: Int(now.duration(to: deadline).components.seconds))
    }

    var isActive: Bool {
        advance(at: .now)
        if case .finished = phase { return false }
        return true
    }

    private var pending: Int { entries.count { $0.row.state == "pending" } }

    private var needsDrain: Bool { entries.contains { !$0.evicted && $0.row.state == "pending" } }

    private var summary: CLIRunSummary {
        let state: String
        switch phase {
        case .observing: state = "ready"
        case .deliveringPrefix, .draining: state = "draining"
        case .finished(let result): state = result
        }
        return CLIRunSummary(id: id.uuidString, state: state, matched: matched, pending: pending,
                             reasons: Reason.allCases.filter(reasons.contains).map(\.rawValue))
    }

    func end(on socket: EventSocket, completion: @escaping EventSocket.FenceCompletion) -> CLIRunSummary {
        let now = ContinuousClock.now
        advance(at: now)
        if case .observing(let marker) = phase {
            let cutoff = min(deadline, now + .seconds(5))
            phase = .deliveringPrefix(marker: marker, until: cutoff)
            schedule(at: cutoff)
            fenceSocket = socket
            socket.fenceInput(id: id, until: cutoff, completion: completion)
        }
        return summary
    }

    func completeInputFence(delivered: Bool) {
        advance(at: .now)
        guard case .deliveringPrefix(_, let cutoff) = phase else { return }
        fenceSocket = nil
        if !delivered { noteInputLoss() }
        else if needsDrain { phase = .draining(until: cutoff) }
        else { finish() }
    }

    func releaseInputFence() {
        fenceSocket?.cancelInputFence(id: id)
        fenceSocket = nil
    }

    var isDeliveringPrefix: Bool {
        if case .deliveringPrefix = phase { return true }
        return false
    }

    func cancel() -> CLIRunSummary {
        offerSources.removeAll()
        if isActive {
            entries.removeAll()
            reasons.removeAll()
            finish(state: "cancelled")
        }
        return summary
    }

    func list(scope: CLIStatus) -> CLIReply {
        guard !isActive else { return CLIReply(error: "runBusy") }
        return CLIReply(scope: scope, rows: entries.map(\.row), truncated: reasons.contains(.limit), run: summary)
    }

    /// Retain only admitted aliases from this terminal observation. Later eviction is UI-only.
    func sourceForOffer(_ alias: String) -> String? {
        guard !isActive else { return nil }
        return offerSources[alias]?.id
    }

    func retainedSourceForOffer(_ alias: String) -> String? {
        guard let source = offerSources[alias], source.retained else { return nil }
        return source.id
    }

    func observe(_ flow: TrafficFlow, event: FlowEvent, inserted: Bool) {
        guard isActive else { return }
        if let index = indices[flow.id] {
            let entry = entries[index]
            guard !entry.evicted, entry.row.state == "pending", event.type == .response || event.type == .error else { return }
            var row = CLIRow(flow, alias: entry.row.id, includesApp: false)
            row.sequence = entry.row.sequence
            entries[index].row = row
            settleDrain()
            return
        }

        // The bridge emits one complete request head after admission. Its later
        // request event supplies only body evidence, even if the head was evicted.
        let marker: String
        switch phase {
        case .observing(let value), .deliveringPrefix(let value, _): marker = value
        default: return
        }
        guard inserted, event.type == .request, flow.tunnel == nil,
              origin.matches(event), let request = event.request, request.headersTruncated != true,
              let headers = request.headers else { return }
        let markers = headers.filter { $0.name.lowercased() == "x-mitten-run" }
        guard markers.count == 1, markers[0].value == marker else { return }
        matched += 1
        guard entries.count < Self.rowLimit else { reasons.insert(.limit); return }
        var row = CLIRow(flow, alias: UUID().uuidString, includesApp: false)
        row.sequence = matched
        indices[flow.id] = entries.count
        offerSources[row.id] = OfferSource(id: flow.id)
        entries.append(Entry(row: row))
    }

    func remove(_ id: String) {
        // Keep terminal metadata and receipts frozen, but never let reused source IDs retarget the UI.
        // The private map has at most 100 entries, including after the observation finishes.
        if let alias = offerSources.first(where: { $0.value.id == id })?.key {
            offerSources[alias]?.retained = false
        }
        guard isActive, let index = indices[id] else { return }
        entries[index].evicted = true
        reasons.insert(.evicted)
        settleDrain()
    }

    func noteInputLoss() {
        guard isActive else { return }
        reasons.insert(.loss)
        finish()
    }

    private func settleDrain() {
        if case .draining = phase, !needsDrain { finish() }
    }

    private func advance(at now: ContinuousClock.Instant) {
        switch phase {
        case .observing where now >= deadline:
            reasons.insert(.timeout)
            finish()
        case .deliveringPrefix(_, let cutoff) where now >= cutoff:
            reasons.insert(.loss)
            if cutoff == deadline { reasons.insert(.timeout) }
            finish()
        case .draining(let cutoff) where now >= cutoff:
            finish()
        default: break
        }
    }

    private func finish(state: String? = nil) {
        releaseInputFence()
        timer?.cancel()
        timer = nil
        indices.removeAll()
        if pending > 0 { reasons.insert(.pending) }
        phase = .finished(state: state ?? (reasons.isEmpty ? (matched == 0 ? "empty" : "observed") : "partial"))
    }

    private func schedule(at cutoff: ContinuousClock.Instant) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(until: cutoff, tolerance: .zero, clock: .continuous) } catch { return }
            self?.advance(at: .now)
        }
    }
}
