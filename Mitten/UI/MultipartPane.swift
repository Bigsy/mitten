import Foundation
import Observation

/// A single request-mode read. Its result and reader are discarded with the current job.
@MainActor
@Observable
final class MultipartPane {
    struct Job: Equatable {
        let presentation: String?
        let spool: String
        let input: MultipartForm.Input

        @MainActor
        func isCurrent(in store: FlowStore) -> Bool {
            isCurrent(flow: store.selected, in: store)
        }

        @MainActor
        func isCurrent(flow: TrafficFlow?, in store: FlowStore) -> Bool {
            guard store.presentationID == presentation, let flow,
                  flow.id == input.request.flowID, !flow.importedFromHAR, flow.tunnel == nil,
                  store.bodySpool(for: flow)?.id == spool else { return false }
            return MultipartForm.RequestType(flow.request).availability(
                flowID: flow.id, message: flow.request, canWait: false, hasSpool: true
            ) == .ready(input)
        }
    }

    enum State: Equatable {
        case loading, loaded([MultipartPart]), failed(String)
    }

    private var job: Job?
    private var state = State.loading
    @ObservationIgnored private var task: Task<Void, Never>?

    deinit { task?.cancel() }

    func result(for job: Job?) -> State {
        job != nil && self.job == job ? state : .loading
    }

    func show(_ job: Job?, in spool: BodySpool?,
              isCurrent: @escaping () -> Bool = { true },
              load: @escaping (MultipartForm.Input, BodySpool) async throws -> [MultipartPart] = MultipartForm.load) {
        task?.cancel()
        task = nil
        self.job = job
        state = .loading
        guard let job, let spool, job.spool == spool.id, isCurrent() else { return }
        task = Task { [weak self] in
            let result: State
            do {
                try Task.checkCancellation()
                result = .loaded(try await load(job.input, spool))
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled, let self, self.job == job, isCurrent() else { return }
            self.state = result
        }
    }
}
