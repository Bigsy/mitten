import Foundation

extension FlowStore {
    var selectedResponseReference: ResponseReference? {
        guard let presentationID, let tableSelection else { return nil }
        return ResponseReference(presentationID: presentationID, flowID: tableSelection.id)
    }

    func retainsResponseRow(_ reference: ResponseReference) -> Bool {
        reference.presentationID == presentationID && flows[reference.flowID] != nil
    }

    private func eligibleExchange(_ reference: ResponseReference) -> TrafficFlow? {
        guard reference.presentationID == presentationID, let flow = flows[reference.flowID],
              flow.canCompareExchange else { return nil }
        return flow
    }

    func canSetResponseBaseline(_ reference: ResponseReference) -> Bool {
        eligibleExchange(reference) != nil
    }

    func setResponseBaseline(_ reference: ResponseReference) {
        guard let flow = eligibleExchange(reference) else { return }
        if responseBaseline.reference != reference { dismissBaselineComparison() }
        responseBaseline = .marked(reference, .init(flow))
    }

    func canCompareWithBaseline(_ destination: ResponseReference) -> Bool {
        baselinePairFlows(destination) != nil
    }

    func compareWithBaseline(_ destination: ResponseReference) {
        guard let baseline = responseBaseline.reference, let (before, after) = baselinePairFlows(destination) else { return }
        baselineComparison = BaselineComparison(pair: .init(baseline: baseline, destination: destination),
                                                responses: ResponseComparison(.baseline, before: before, after: after, in: self))
    }

    func isCurrentBaselineComparison(_ pair: BaselineComparison.Pair, section: ResponseComparison.Section = .responses,
                                     bodies: BodyPair) -> Bool {
        guard let current = baselineComparison, current.pair == pair else { return false }
        return current.responses.bodies(for: section) == bodies
    }

    func dismissBaselineComparison() {
        if baselineComparison != nil { baselineComparison = nil }
    }

    func resetResponseBaseline() {
        dismissBaselineComparison()
        if responseBaseline != .none { responseBaseline = .none }
    }

    private func baselinePairFlows(_ destination: ResponseReference) -> (TrafficFlow, TrafficFlow)? {
        guard let baseline = responseBaseline.reference, baseline != destination,
              let before = eligibleExchange(baseline), let after = eligibleExchange(destination) else { return nil }
        return (before, after)
    }

    func refreshResponseBaseline() {
        guard let reference = responseBaseline.reference else { return }
        guard let baseline = eligibleExchange(reference) else {
            dismissBaselineComparison()
            responseBaseline = retainsResponseRow(reference) ? .none : .evicted
            return
        }
        let mark = ResponseBaseline.marked(reference, .init(baseline))
        if responseBaseline != mark { responseBaseline = mark }
        guard let open = baselineComparison else { return }
        guard let destination = eligibleExchange(open.pair.destination) else {
            dismissBaselineComparison()
            return
        }
        let responses = ResponseComparison(.baseline, before: baseline, after: destination, in: self)
        if responses != open.responses { baselineComparison = BaselineComparison(pair: open.pair, responses: responses) }
    }
}

extension TrafficFlow {
    // An outgoing request can be compared before a response arrives, or after transport failure.
    var canCompareExchange: Bool {
        tunnel == nil && (status != nil || method?.isEmpty == false || url?.isEmpty == false)
    }
}
