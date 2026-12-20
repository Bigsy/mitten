#if DEBUG
import Foundation

extension PreviewFixture {
    /// Measured intervals in seconds. Connection setup overlaps the request-to-response wait.
    @MainActor
    static func seedTiming(_ store: FlowStore, selected: String?) {
        guard let session = store.sessionID else { return }
        let complete = MessageSnapshot(headers: [Header("Content-Type", "application/json")],
                                       body: .init(kind: .text, text: #"{"state":"packed"}"#,
                                                   truncated: false, mime: "application/json", byteCount: 18))
        func response(_ id: String, index: Int, elapsed: Double, timing: RequestTiming?) -> EventFrame {
            let time = 1_790_000_000.0 + Double(index)
            return .event(.init(sessionID: session, type: .response, flowID: id,
                                method: "GET", url: "https://api.parcel.test/v1/orders/\(index + 17)",
                                started: time, ended: time + elapsed, status: 200, statusReason: "OK",
                                request: .init(headers: [], body: .init(kind: .empty, byteCount: 0)),
                                response: complete, origin: .init(pid: target.pid, path: parcelPath), timing: timing))
        }
        let t = 1_790_000_000.0
        let fresh = RequestTiming(requestEnd: t + 0.018, responseStart: t + 0.370, responseEnd: t + 0.500,
                                  connectStart: t + 0.020, tcpEstablished: t + 0.080,
                                  tlsEstablished: t + 0.145, connection: .new, upstreamTLS: true)
        let reused = RequestTiming(requestEnd: t + 1.015, responseStart: t + 1.160, responseEnd: t + 1.250, connection: .reused, upstreamTLS: true)
        let part = RequestTiming(responseStart: t + 2.265, responseEnd: t + 2.400)
        store.apply([response("timing-new", index: 0, elapsed: 0.500, timing: fresh),
                     response("timing-reused", index: 1, elapsed: 0.250, timing: reused),
                     response("timing-partial", index: 2, elapsed: 0.400, timing: part),
                     response("timing-legacy", index: 3, elapsed: 0.225, timing: nil)], from: session)
        store.selectedID = selected ?? "timing-new"
    }
}
#endif
