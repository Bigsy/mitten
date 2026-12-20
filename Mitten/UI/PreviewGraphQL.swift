#if DEBUG
import Foundation

extension PreviewFixture {
    @MainActor
    static func seedGraphQL(_ store: FlowStore) {
        guard let session = store.sessionID else { return }
        let endpoint = "https://api.parcel.test/graphql"
        func message(_ text: String, truncated: Bool = false) -> MessageSnapshot {
            .init(headers: [Header("Content-Type", "application/json")],
                  body: .init(kind: .text, text: text, truncated: truncated,
                              mime: "application/json", byteCount: text.utf8.count))
        }
        var rows: [EventFrame] = []
        func add(_ name: String, request: String?, response: String, query: String = "", partial: Bool = false) {
            let time = 1_790_000_000.0 + Double(rows.count)
            let event = FlowEvent(sessionID: session, type: .response, flowID: "graphql-" + name,
                                  method: request == nil ? "GET" : "POST", url: endpoint + query,
                                  started: time, ended: time + 0.042, status: 200, statusReason: "OK",
                                  request: request.map { message($0) } ?? .init(headers: [], body: .init(kind: .empty)),
                                  response: message(response, truncated: partial),
                                  origin: .init(pid: target.pid, path: parcelPath))
            rows.append(.event(event))
        }
        let order = #"{"query":"query Order($id: ID!) { order(id: $id) { id state } }","operationName":"Order","variables":{"id":"P17"}}"#
        let shipped = #"{"data":{"order":{"id":"P17","state":"SHIPPED"}}}"#
        add("order", request: order, response: shipped)
        add("error", request: #"{"operationName":"ShipOrder","query":"mutation ShipOrder($id: ID!, $quantity: Int!) { ship(id: $id, quantity: $quantity) { state } }","variables":{"id":"P17","quantity":0}}"#,
            response: #"{"data":{"ship":null},"errors":[{"message":"Quantity must be positive","path":["ship"],"extensions":{"code":"BAD_USER_INPUT"}}]}"#)
        add("batch", request: "[" + order + #",{"query":"{ warehouses { name } }"}]"#,
            response: "[" + shipped + #",{"errors":[{"message":"Warehouse unavailable"}]}]"#)
        add("get", request: nil, response: shipped,
            query: "?operationName=Order&query=query%20Order(%24id%3AID!)%7Border(id%3A%24id)%7Bid%20state%7D%7D&variables=%7B%22id%22%3A%22P17%22%7D")
        add("partial", request: order, response: #"{"data":{"order":"#, partial: true)
        store.apply(rows, from: session)
        store.selectedID = "graphql-error"
    }

    @MainActor
    static func seedGraphQLSubscription(_ store: FlowStore) {
        guard let session = store.sessionID else { return }
        let id = "graphql-tracking"
        let time = Date().timeIntervalSince1970 - 10
        let headers = [Header("Upgrade", "websocket"), Header("Connection", "Upgrade"),
                       Header("Sec-WebSocket-Protocol", "graphql-transport-ws")]
        var frames: [EventFrame] = [.event(.init(sessionID: session, type: .response, flowID: id,
            method: "GET", url: "https://api.parcel.test/graphql", started: time, ended: time + 0.02, status: 101,
            statusReason: "Switching Protocols", request: .init(headers: headers), response: .init(headers: headers),
            origin: .init(pid: target.pid, path: parcelPath)))]
        func add(_ event: WebSocketEvent) {
            frames.append(.event(.init(sessionID: session, type: .websocket, flowID: id, webSocket: event)))
        }
        add(.init(kind: .open, sequence: 0, timestamp: time + 0.02))
        let messages: [(Bool, String)] = [
            (true, #"{"type":"subscribe","id":"p17","payload":{"operationName":"TrackOrder","query":"subscription TrackOrder { order(id: 17) { state } }"}}"#),
            (true, #"{"type":"subscribe","id":"p18","payload":{"operationName":"TrackDelivery","query":"subscription TrackDelivery { delivery(id: 18) { state } }"}}"#),
            (false, #"{"type":"next","id":"p17","payload":{"data":{"order":{"state":"PACKED"}}}}"#),
            (false, #"{"type":"error","id":"p18","payload":[{"message":"No courier assigned"}]}"#),
            (false, #"{"type":"next","id":"p17","payload":{"data":{"order":{"state":"SHIPPED"}}}}"#),
            (false, #"{"type":"complete","id":"p17"}"#)
        ]
        for (index, pair) in messages.enumerated() {
            let data = Data(pair.1.utf8)
            add(.init(kind: .text, sequence: index + 1, timestamp: time + Double(index + 1),
                      fromClient: pair.0, byteCount: data.count, payload: data))
        }
        store.apply(frames, from: session)
        store.selectedID = id
    }
}
#endif
