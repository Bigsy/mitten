import Foundation

struct ResponseReference: Equatable {
    let presentationID: String
    let flowID: String
}

enum ResponseBaseline: Equatable {
    case none
    case marked(ResponseReference, ResponseComparison.RequestIdentity)
    case evicted

    var reference: ResponseReference? {
        if case .marked(let reference, _) = self { return reference }
        return nil
    }
}

struct BaselineComparison: Equatable {
    struct Pair: Identifiable, Equatable {
        let id = UUID()
        let baseline: ResponseReference
        let destination: ResponseReference
    }

    let pair: Pair
    let responses: ResponseComparison
}

struct ResponseComparison: Equatable {
    enum Section: String, CaseIterable {
        case requests = "Requests"
        case responses = "Responses"
    }

    enum Kind {
        case replay, baseline

        var title: String { self == .replay ? "Compare with Original" : "Compare with Baseline" }
        var before: String { self == .replay ? "Original" : "Baseline" }
        var after: String { self == .replay ? "Replay" : "Selected Response" }
    }

    let kind: Kind
    let original: Side
    let replay: Side
    let requests: RequestComparison

    var initialSection: Section {
        original.status == nil || replay.status == nil ? .requests : .responses
    }

    func bodies(for section: Section) -> BodyPair {
        section == .requests ? requests.bodies : bodies
    }

    @MainActor
    init?(replay: TrafficFlow, in store: FlowStore) {
        guard let original = store.selectedOriginal, original.id == replay.replayOf, original.tunnel == nil else { return nil }
        self.init(.replay, before: original, after: replay, in: store)
    }

    @MainActor
    init(_ kind: Kind, before: TrafficFlow, after: TrafficFlow, in store: FlowStore) {
        self.kind = kind
        requests = RequestComparison(before: before, after: after, in: store)
        original = Side(before, spool: store.bodySpool(for: before), availability: store.completeBodies(for: before))
        replay = Side(after, spool: store.bodySpool(for: after), availability: store.completeBodies(for: after))
    }

    struct RequestIdentity: Equatable {
        let id: String
        let method: String
        let url: String
        let started: Double?

        init(_ flow: TrafficFlow) {
            id = flow.id
            method = FormattedPayload.visibleText(flow.method ?? "—")
            url = FormattedPayload.visibleText(flow.url ?? "URL unavailable")
            started = flow.started
        }
    }

    struct Side: Equatable {
        let request: RequestIdentity
        let status: Int?
        let statusLabel: String
        let headers: [Header]?
        let headersTruncated: Bool
        let headersMayBeCombined: Bool
        let isHARRepresentation: Bool
        let body: BodySource

        init(_ flow: TrafficFlow, spool: BodySpool?, availability: CompleteBodies) {
            request = RequestIdentity(flow)
            status = flow.status
            if status != nil { statusLabel = FormattedPayload.visibleText(flow.detailStatus) }
            else if flow.missingHARResponse { statusLabel = "No response recorded" }
            else if flow.isPending { statusLabel = "Pending" }
            else if flow.error != nil { statusLabel = "Failed" }
            else { statusLabel = "Interrupted" }
            headers = flow.response.headers
            headersTruncated = flow.response.headersTruncated == true
            // URLSession reports a dictionary. Saved locally sent rows keep that same snapshot.
            headersMayBeCombined = flow.isLocallySent && headers != nil
            isHARRepresentation = flow.response.harBody == .text || flow.response.harBody == .base64
            body = BodySource(flow, spool: spool, availability: availability)
        }

        var hasHeaderList: Bool { headers != nil && !headersTruncated }

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.request == rhs.request, lhs.status == rhs.status, lhs.statusLabel == rhs.statusLabel,
                  lhs.headersTruncated == rhs.headersTruncated, lhs.headersMayBeCombined == rhs.headersMayBeCombined,
                  lhs.isHARRepresentation == rhs.isHARRepresentation, lhs.body == rhs.body else { return false }
            switch (lhs.headers, rhs.headers) {
            case (nil, nil): return true
            case let (a?, b?):
                return a.elementsEqual(b) { first, second in
                    first.name.utf8.elementsEqual(second.name.utf8) && first.value.utf8.elementsEqual(second.value.utf8)
                }
            default: return false
            }
        }
    }

    var statusChange: String {
        guard let a = original.status, let b = replay.status else { return "Status unavailable" }
        return a == b ? "Same status code" : "Changed"
    }

    var headersMayBeCombined: Bool { original.headersMayBeCombined || replay.headersMayBeCombined }

    struct HeaderChange: Identifiable {
        let id: String
        let original: [String]
        let replay: [String]
        let kind: String
    }

    var headerChanges: [HeaderChange] { compareHeaders(includingMatches: false) }

    func compareHeaders(includingMatches: Bool) -> [HeaderChange] {
        func fields(_ side: Side) -> [String: [String]] {
            Dictionary(grouping: side.headers ?? []) { $0.name.lowercased() }.mapValues { $0.map(\.value) }
        }
        let before = fields(original)
        let after = fields(replay)
        return Set(before.keys).union(after.keys).sorted().compactMap { name in
            let a = before[name] ?? []
            let b = after[name] ?? []
            let differs = !a.elementsEqual(b) { $0.utf8.elementsEqual($1.utf8) }
            guard differs || includingMatches else { return nil }
            let kind: String
            if !original.hasHeaderList || !replay.hasHeaderList { kind = "Incomplete" }
            else if !differs { kind = headersMayBeCombined ? "Reported values match" : "Unchanged" }
            else if a.isEmpty { kind = "Added" }
            else if b.isEmpty { kind = "Removed" }
            else { kind = headersMayBeCombined ? "Reported values differ" : "Changed" }
            return HeaderChange(id: name, original: a, replay: b, kind: kind)
        }
    }

    var bodies: BodyPair { BodyPair(original: original.body, replay: replay.body) }
}
