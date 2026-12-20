import Foundation

/// Use the server's negotiated subprotocol, since an offered protocol or an arbitrary
/// JSON message with a type and an ID does not identify a GraphQL connection.
enum GraphQLWebSocketProtocol: String, Sendable {
    case transport = "graphql-transport-ws"
    case legacy = "graphql-ws"

    init?(negotiatedHeaders: [Header]) {
        let fields = negotiatedHeaders.filter { $0.name.caseInsensitiveCompare("Sec-WebSocket-Protocol") == .orderedSame }
        guard fields.count == 1 else { return nil }
        self.init(rawValue: fields[0].value.trimmingCharacters(in: CharacterSet(charactersIn: " \t")))
    }
}

/// An index of the retained messages in one connection. Its lifetime key is the
/// sequence of the observed start, so a reused protocol ID cannot merge operations.
/// Parsing is bounded by the WebSocket history's preview and retention limits.
struct GraphQLWebSocketIndex: Sendable {
    enum State: Equatable, Sendable {
        case started, completed, stopped, failed, ended, uncertain, ambiguous

        var title: String {
            switch self {
            case .started: return "Started"
            case .completed: return "Completed"
            case .stopped: return "Stopped"
            case .failed: return "Error"
            case .ended: return "Connection ended"
            case .uncertain: return "History incomplete"
            case .ambiguous: return "ID conflict"
            }
        }
    }

    struct Operation: Sendable {
        let name: String?
        let kind: GraphQLOperation.Kind?

        var title: String {
            guard let kind else { return "GraphQL operation" }
            return "\(kind.rawValue.capitalized) \(name.map { Self.preview($0) } ?? "(unnamed)")"
        }

        fileprivate static func preview(_ value: String) -> String {
            let prefix = value.unicodeScalars.prefix(96)
            return FormattedPayload.visibleText(String(prefix)) + (prefix.endIndex == value.unicodeScalars.endIndex ? "" : "…")
        }
    }

    struct Message: Sendable {
        let type: String
        // Use the decoded UTF-8 bytes because protocol IDs need exact equality, including
        // different Unicode scalar spellings which Swift String considers equivalent.
        let id: Data
        let operation: Operation?

        let displayID: String
    }

    struct Lifetime: Sendable {
        let start: Int
        let operation: Operation?
        var messages: [Int]
        var state = State.started
    }

    struct Link: Sendable {
        let message: Message
        let lifetime: Lifetime?
        let unmatchedState: State?

        private var operation: Operation? { lifetime?.operation ?? message.operation }
        var title: String { operation?.title ?? "GraphQL operation" }
        var shortTitle: String { operation?.name.map(Operation.preview) ?? title }
        var stateTitle: String { lifetime?.state.title ?? unmatchedState?.title ?? "No matching start" }
    }

    private enum Envelope: Sendable {
        case ignored
        case uncertain
        case terminate
        case operation(Message)
    }

    let revision: WebSocketHistory.Revision
    let subprotocol: GraphQLWebSocketProtocol
    private let envelopes: [Int: Envelope]
    private let starts: [Int: Int]
    private let lifetimes: [Int: Lifetime]
    private let unmatchedStates: [Int: State]

    /// Reuse parsed envelopes for retained sequences, but reconstruct the links from
    /// only the current history. Eviction cannot keep alive an otherwise missing start.
    init(history: WebSocketHistory, subprotocol: GraphQLWebSocketProtocol,
         previous: GraphQLWebSocketIndex? = nil) throws {
        revision = history.revision
        self.subprotocol = subprotocol
        let previous = previous?.subprotocol == subprotocol ? previous : nil
        var parsed: [Int: Envelope] = [:]
        var starts: [Int: Int] = [:]
        var lifetimes: [Int: Lifetime] = [:]
        var unmatchedStates: [Int: State] = [:]
        var active: [Data: Int] = [:]
        var stopped: [Data: Int] = [:]
        var clientEnded = Set<Data>()
        var untrusted: [Data: State] = [:]
        var last = 0

        func finishActive(_ state: State) {
            for (id, start) in active {
                lifetimes[start]?.state = state
                if state == .uncertain { untrusted[id] = .uncertain }
            }
            if state == .uncertain {
                for id in stopped.keys { untrusted[id] = .uncertain }
                for id in clientEnded { untrusted[id] = .uncertain }
            }
            active.removeAll()
            stopped.removeAll()
            clientEnded.removeAll()
        }

        for event in history.messages {
            try Task.checkCancellation()
            if event.sequence != last + 1 { finishActive(.uncertain) }
            last = event.sequence
            let envelope = try previous?.envelopes[event.sequence] ?? Self.parse(event, subprotocol: subprotocol)
            parsed[event.sequence] = envelope
            switch envelope {
            case .ignored: continue
            case .uncertain: finishActive(.uncertain)
            case .terminate: finishActive(.ended)
            case .operation(let message):
                let id = message.id
                let sequence = event.sequence
                if message.type == "subscribe" || message.type == "start" {
                    if let start = active.removeValue(forKey: id) {
                        lifetimes[start]?.state = .ambiguous
                        untrusted[id] = .ambiguous
                    }
                    // A client-side termination may have server results still in flight.
                    // Reuse before an observed server terminal message is ambiguous, as is
                    // every later message for an ID whose overlapping lifetimes we saw.
                    if stopped.removeValue(forKey: id) != nil || clientEnded.remove(id) != nil {
                        untrusted[id] = .ambiguous
                    }
                    if let state = untrusted[id] {
                        unmatchedStates[sequence] = state
                    } else {
                        active[id] = sequence
                        starts[sequence] = sequence
                        lifetimes[sequence] = Lifetime(start: sequence, operation: message.operation, messages: [sequence])
                    }
                    continue
                }
                let terminal = message.type == "complete" || message.type == "error" || message.type == "stop"
                if let state = untrusted[id] {
                    unmatchedStates[sequence] = state
                    continue
                }
                // Legacy stop ends data delivery, but the matching acknowledgement can
                // still be linked if the operation ID has not been used again.
                if message.type == "complete", let start = stopped.removeValue(forKey: id) {
                    starts[sequence] = start
                    lifetimes[start]?.messages.append(sequence)
                    continue
                }
                // Modern client complete is already terminal locally. A later server
                // terminal before any reuse establishes the old operation has ended there too.
                if terminal, event.fromClient == false, clientEnded.remove(id) != nil { continue }
                guard let start = active[id] else { continue }
                starts[sequence] = start
                lifetimes[start]?.messages.append(sequence)
                if terminal {
                    active.removeValue(forKey: id)
                    switch message.type {
                    case "error": lifetimes[start]?.state = .failed
                    case "stop":
                        lifetimes[start]?.state = .stopped
                        stopped[id] = start
                    default:
                        lifetimes[start]?.state = .completed
                        if event.fromClient == true { clientEnded.insert(id) }
                    }
                }
            }
        }
        // A close can itself reveal a missing tail of data messages.
        if let close = history.closed, close.sequence != last + 1 { finishActive(.uncertain) }
        if history.ended { finishActive(.ended) }
        envelopes = parsed
        self.starts = starts
        self.lifetimes = lifetimes
        self.unmatchedStates = unmatchedStates
    }

    func link(for sequence: Int) -> Link? {
        guard case .operation(let message)? = envelopes[sequence] else { return nil }
        return Link(message: message, lifetime: starts[sequence].flatMap { lifetimes[$0] }, unmatchedState: unmatchedStates[sequence])
    }

    private static func parse(_ event: WebSocketEvent, subprotocol: GraphQLWebSocketProtocol) throws -> Envelope {
        if event.dropped == true { return .ignored }
        guard event.kind == .text, !event.isTruncated, let data = event.payload,
              let text = String(validating: data, as: UTF8.self), let sent = event.fromClient else { return .uncertain }
        // The shared strict JSON reader rejects duplicate envelope fields, trailing garbage,
        // invalid escapes and excess nesting. Only a start needs to materialize the payload.
        var json = HARJSON(preview: text)
        var type: String?
        var id: Data?
        var payload: Range<Int>?
        var payloadType: UInt8?
        do {
            try json.object(["type", "id", "payload"]) { json, field in
                switch field {
                case "type": type = try json.string(limit: WebSocketEvent.payloadLimit)
                case "id":
                    if try json.nextValueByte() == 34 { id = try json.stringBytes() }
                    else { try json.skipValue() }
                default:
                    payloadType = try json.nextValueByte()
                    let start = json.offset
                    try json.skipValue()
                    payload = start..<json.offset
                }
            }
            try json.verifyEnd()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .uncertain
        }
        guard let type else { return .uncertain }
        let startType = subprotocol == .transport ? "subscribe" : "start"
        let updateType = subprotocol == .transport ? "next" : "data"
        if subprotocol == .legacy, type == "connection_terminate", sent { return .terminate }
        // Connection messages and messages in the wrong direction cannot mutate an
        // operation's lifetime. Modern complete is bidirectional; legacy complete is not.
        switch type {
        case startType where sent, updateType where !sent, "error" where !sent,
             "complete" where !sent || subprotocol == .transport,
             "stop" where sent && subprotocol == .legacy: break
        default: return .ignored
        }
        guard let id else { return .uncertain }
        var operation: Operation?
        switch type {
        case startType:
            guard payloadType == 123, let payload else { return .uncertain }
            // A GraphQL syntax error can still have a valid protocol lifetime (e.g. it gets
            // a terminal error reply). Never require a parsed document in order to link it.
            do {
                if let object = try GraphQLHTTP.json(String(decoding: data[payload], as: UTF8.self)) as? [String: Any] {
                    let parsed = try GraphQLOperation.parse(object)
                    operation = Operation(name: parsed.name, kind: parsed.kind)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                operation = nil
            }
        case updateType:
            guard payloadType == 123 else { return .uncertain }
        case "error":
            guard payloadType == 91 || (subprotocol == .legacy && payloadType == 123) else { return .uncertain }
        default: break
        }
        let displayID = id.isEmpty ? "\"\"" : Operation.preview(String(decoding: id, as: UTF8.self))
        return .operation(Message(type: type, id: id, operation: operation, displayID: displayID))
    }
}
