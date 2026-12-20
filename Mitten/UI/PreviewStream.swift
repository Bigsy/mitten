#if DEBUG
import Foundation

extension PreviewFixture {
    @MainActor
    static func seedStream(_ store: FlowStore, format: StreamFormat, interrupted: Bool, stored: Bool) async {
        guard let session = store.sessionID else { return }
        let id = "parcel-live-stream"
        let start = Date().timeIntervalSince1970 - 8
        let mime = format == .sse ? "text/event-stream" : "application/x-ndjson"
        let text: String
        if format == .sse {
            text = "id: 17\nevent: packed\ndata: Bristol\ndata: Ready for collection 📦\n\n"
                + ": tracking heartbeat\n\nid: 18\nevent: dispatched\ndata: Out for delivery\n\n"
                + "id: 19\ndata: Delivery in progress"
        } else {
            text = "{\"order\":17,\"state\":\"packed 📦\"}\n{\"order\":18,\"state\":\"shipped\"}\r\n"
                + "malformed line\n{\"order\":19,\"state\":\"arriving"
        }
        let url = "https://api.parcel.test/v1/tracking/" + (format == .sse ? "events" : "orders.ndjson")
        let head = FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: url,
                             started: start, request: .init(headers: [Header("Accept", mime)],
                                                           body: .init(kind: .empty, byteCount: 0)),
                             origin: .init(pid: target.pid, path: parcelPath))
        let bytes = Data(text.utf8)
        let split = bytes.firstIndex(of: 0xf0).map { $0 + 1 } ?? 12
        let first = FlowEvent(sessionID: session, type: .preview, flowID: id,
                              streamWindow: .init(format: format, offset: 0, data: Data(bytes.prefix(split))))
        let rest = FlowEvent(sessionID: session, type: .preview, flowID: id,
                             response: .init(body: .init(kind: .text, text: text, truncated: true, mime: mime)),
                             streamWindow: .init(format: format, offset: split, data: Data(bytes.dropFirst(split))))
        store.apply([.event(head), .event(first), .event(rest)], from: session)
        if interrupted {
            let error = FlowEvent(sessionID: session, type: .error, flowID: id,
                                  ended: start + 6, reason: "Client disconnected during delivery",
                                  streamEnd: .init(format: format, byteCount: bytes.count))
            store.apply([.event(error)], from: session)
        } else if stored, let spool = store.bodies {
            let record = StoredRecord(flowID: id, side: .response, bytes: bytes.count,
                                      diskBytes: BodyFormat.diskSize(bytes.count), complete: true, contentType: mime)
            let size = await Task.detached { try? spool.write(record.name, contents: bytes) }.value
            guard !Task.isCancelled, size == record.diskBytes, store.sessionID == session else { return }
            let final = FlowEvent(sessionID: session, type: .response, flowID: id, ended: start + 6,
                                  status: 200, statusReason: "OK",
                                  response: .init(headers: [Header("Content-Type", mime)], body: .init(kind: .unavailable, mime: mime)),
                                  streamEnd: .init(format: format, byteCount: bytes.count))
            store.apply([.event(final), .event(.init(sessionID: session, type: .stored, bodies: [record]))], from: session)
        }
        store.selectedID = id
    }
}
#endif
