import Foundation
import Observation

/// One body read for the selected pane: one load at a time, started when the pane's request changes and
/// cancelled when it changes again. A result arriving for a request that is no longer showing is dropped.
/// `BodyPane` (complete text) and `ImagePane` (an image) are this with their own loaders.
@MainActor
@Observable
final class LoadedPane<Value: Equatable & Sendable> {
    enum State: Equatable {
        case idle, loading
        case loaded(Value)
        case failed(String)
    }

    typealias Loader = @Sendable (BodyRequest, BodySpool) async throws -> Value

    private(set) var state = State.idle
    /// Changes with every request and result, so formatting can key on it without comparing values.
    private(set) var revision = 0
    @ObservationIgnored private(set) var request: BodyRequest?
    @ObservationIgnored private var spoolID: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var isCurrent: () -> Bool = { true }

    init(loader: @escaping Loader) {
        self.loader = loader
    }

    var value: Value? {
        guard isCurrent() else { return nil }
        if case .loaded(let value) = state { return value }
        return nil
    }

    func isShowing(_ request: BodyRequest?, in spoolID: String?) -> Bool {
        isCurrent() && self.request == request && self.spoolID == spoolID
    }

    /// Shows `request` from `spool`, or nothing. The same request again keeps the work under way.
    func show(_ request: BodyRequest?, in spool: BodySpool?, isCurrent: @escaping () -> Bool = { true }) {
        self.isCurrent = isCurrent
        let request = spool == nil || !isCurrent() ? nil : request
        guard request != self.request || spool?.id != spoolID else { return }
        task?.cancel()
        task = nil
        self.request = request
        spoolID = spool?.id
        generation += 1
        revision += 1
        guard let request, let spool else {
            state = .idle
            return
        }
        state = .loading
        let generation = generation
        let loader = loader
        task = Task { [weak self] in
            let result: Result<Value, Error>
            do { result = .success(try await loader(request, spool)) } catch { result = .failure(error) }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            guard self.isCurrent() else { self.show(nil, in: nil); return }
            switch result {
            case .success(let value): state = .loaded(value)
            case .failure(is CancellationError): state = .idle
            case .failure(let error):
                state = .failed((error as? LocalizedError)?.errorDescription ?? BodyLoader.Problem.unreadable.errorDescription!)
            }
            revision += 1
            task = nil
        }
    }

    #if DEBUG
    /// Waits for the load under way. For tests.
    func settle() async {
        await task?.value
    }
    #endif
}
