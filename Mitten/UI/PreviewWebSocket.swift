#if DEBUG
import Foundation

extension PreviewFixture {
    /// One order moves from a response into a URL, a header, a JSON request and the tracking feed.
    @MainActor
    static func seedTrace(_ store: FlowStore) {
        guard let session = store.sessionID else { return }
        seedWebSocket(store, closed: false)
        guard let history = store.selected?.webSocket, let last = history.messages.last else { return }
        let t = last.timestamp
        let created = FlowEvent(sessionID: session, type: .response, flowID: "trace-order", method: "POST",
                                url: "https://api.parcel.test/v1/orders", started: t - 3, ended: t - 2.85, status: 201,
                                request: .init(headers: [Header("Content-Type", "application/json")],
                                               body: .init(kind: .text, text: #"{"quantity":12}"#, truncated: false,
                                                           mime: "application/json", byteCount: 15, replayUTF8: true)),
                                response: .init(headers: [Header("Content-Type", "application/json")],
                                                body: .init(kind: .text, text: #"{"order":"parcel-4821"}"#, truncated: false)))
        let follow = FlowEvent(sessionID: session, type: .response, flowID: "trace-confirm", method: "POST",
                               url: "https://api.parcel.test/v1/orders/parcel-4821/confirm", started: t - 1, ended: t - 0.9,
                               status: 200, request: .init(headers: [Header("X-Order-ID", "parcel-4821")],
                                                          body: .init(kind: .text, text: #"{"id":"parcel-4821","next":"parcel-48210"}"#,
                                                                      truncated: false, mime: "application/json")))
        let data = Data(#"{"order":"parcel-4821","state":"delivered"}"#.utf8)
        let message = WebSocketEvent(kind: .text, sequence: last.sequence + 1, timestamp: t + 1,
                                     fromClient: false, byteCount: data.count, payload: data)
        store.apply([.event(created), .event(follow),
                     .event(.init(sessionID: session, type: .websocket, flowID: "parcel-tracking", webSocket: message))],
                    from: session)
        store.selectedID = "trace-order"
        if let source = store.selectedResponseReference {
            store.traceValue("parcel-4821", from: source)
        }
    }

    /// An offline Parcel tracking feed for --websocket-fixture, including in the busy preview.
    @MainActor
    static func seedWebSocket(_ store: FlowStore, closed: Bool) {
        guard let session = store.sessionID else { return }
        let id = "parcel-tracking"
        let start = Date().timeIntervalSince1970 - 9
        let headers = [Header("Connection", "Upgrade"), Header("Upgrade", "websocket")]
        let response = FlowEvent(sessionID: session, type: .response, flowID: id, method: "GET",
                                 url: "https://api.parcel.test/v1/tracking", started: start - 0.023, ended: start,
                                 status: 101, statusReason: "Switching Protocols",
                                 request: .init(headers: headers), response: .init(headers: headers),
                                 origin: .init(pid: target.pid, path: parcelPath))
        var frames: [EventFrame] = [.event(response)]
        func add(_ event: WebSocketEvent) {
            frames.append(.event(.init(sessionID: session, type: .websocket, flowID: id, webSocket: event)))
        }
        add(.init(kind: .open, sequence: 0, timestamp: start))
        let updates: [(Double, Bool, Data)] = [
            (0.015, true, Data(#"{"subscribe":"orders","id":17}"#.utf8)),
            (0.099, false, Data(#"{"order":17,"state":"packed"}"#.utf8)),
            (1.547, false, Data([0x50, 0x41, 0x52, 0x43, 0x45, 0x4c, 0, 0xff])),
            (2.301, true, Data("ping".utf8)),
            (2.369, false, Data("pong".utf8)),
            (3.150, false, Data(#"{"order":17,"state":"shipped","destination":"Bristol"}"#.utf8))
        ]
        for (index, update) in updates.enumerated() {
            let (offset, fromClient, data) = update
            add(.init(kind: index == 2 ? .binary : .text, sequence: index + 1, timestamp: start + offset,
                      fromClient: fromClient, byteCount: data.count, payload: data))
        }
        if closed {
            add(.init(kind: .close, sequence: updates.count + 1, timestamp: start + 7, code: 1000, reason: "Tracking complete"))
        }
        store.apply(frames, from: session)
        store.selectedID = id
    }

    /// Let the first message appear, then evict it while the inspector is still mounted.
    @MainActor
    static func playWebSocketEviction(in store: FlowStore) async {
        guard let session = store.sessionID, let flow = store.selected, let history = flow.webSocket,
              let last = history.messages.last, !history.ended else { return }
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        guard store.sessionID == session else { return }
        let frames = (1...WebSocketHistory.flowMessageLimit).map { offset -> EventFrame in
            let sequence = last.sequence + offset
            let data = Data(#"{"order":17,"update":\#(sequence)}"#.utf8)
            let message = WebSocketEvent(kind: .text, sequence: sequence, timestamp: last.timestamp + Double(offset) / 100,
                                         fromClient: false, byteCount: data.count, payload: data)
            return .event(.init(sessionID: session, type: .websocket, flowID: flow.id, webSocket: message))
        }
        store.apply(frames, from: session)
    }
}
#endif
