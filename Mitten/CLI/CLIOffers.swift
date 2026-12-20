import Foundation
import Observation

/// Grant-owned references only. Neither user actions nor filter membership affect receipts.
@MainActor
@Observable
final class CLIOffers {
    struct Target: Identifiable, Equatable {
        let id: UUID
        let alias: String
        let source: String
        let window: UUID
        let presentation: String
        let generation: UUID
        let deadline: ContinuousClock.Instant
    }

    private(set) var pending: Target?
    private(set) var revision = 0
    private var generation = UUID()
    @ObservationIgnored private var records: [UUID: Target] = [:]
    @ObservationIgnored private var timers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastOffer: ContinuousClock.Instant?
    private struct ReadObserver {
        let target: Target
        let isCurrent: () -> Bool
        let invalidate: () -> Void
    }
    @ObservationIgnored private var readers: [UUID: ReadObserver] = [:]

    deinit { for timer in timers.values { timer.cancel() } }

    func previous(_ id: UUID) -> Target? { records[id] }

    func accept(id: UUID, alias: String, source: String, window: UUID, presentation: String,
                deadline: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) -> Bool {
        // Deduplication lives for the grant; exhausting it fails closed instead of forgetting old operations.
        guard records[id] == nil, records.count < 64,
              lastOffer.map({ now - $0 >= .seconds(1) }) ?? true else { return false }
        let target = Target(id: id, alias: alias, source: source, window: window, presentation: presentation,
                            generation: generation, deadline: min(deadline, now + .seconds(60)))
        records[id] = target
        lastOffer = now
        pending = target
        timers[id] = Task { [weak self] in
            do { try await Task.sleep(until: target.deadline, tolerance: .zero, clock: .continuous) } catch { return }
            guard let self else { return }
            self.timers[id] = nil
            if self.pending?.id == id { self.pending = nil }
            self.invalidateReaders { $0.target.id == id }
            self.revision &+= 1
        }
        return true
    }

    func isCurrent(_ target: Target) -> Bool {
        target.generation == generation && records[target.id] == target && .now < target.deadline
    }

    func dismiss(_ target: Target) {
        if pending?.id == target.id { pending = nil }
    }

    func invalidate() {
        generation = UUID()
        pending = nil
        for timer in timers.values { timer.cancel() }
        timers.removeAll()
        invalidateReaders { _ in true }
        revision &+= 1
    }

    func contentChanged() {
        invalidateReaders { !$0.isCurrent() }
        if !timers.isEmpty { revision &+= 1 }
    }

    /// UI-only cleanup subscriptions. These never affect receipts, limits or pending references.
    func observeReads(for target: Target, isCurrent: @escaping () -> Bool,
                      invalidate: @escaping () -> Void) -> UUID {
        let id = UUID()
        guard readers.count < 128, self.isCurrent(target), isCurrent() else { invalidate(); return id }
        readers[id] = ReadObserver(target: target, isCurrent: isCurrent, invalidate: invalidate)
        return id
    }

    func removeReadObserver(_ id: UUID) { readers[id] = nil }

    private func invalidateReaders(where invalid: (ReadObserver) -> Bool) {
        let expired = readers.filter { invalid($0.value) }
        for (id, _) in expired { readers[id] = nil }
        for (_, reader) in expired { reader.invalidate() }
    }
}
