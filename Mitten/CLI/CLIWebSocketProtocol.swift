import Foundation

enum CLIWebSocketHost {
    static func canonical(_ input: String) -> String? {
        CLISavedHost.canonical(input, allowUnderscores: true)
    }
}

struct CLIWebSocketPermissions: Codable, Equatable, Sendable {
    var payloads = false
    var send = false
    var breakpoints = false

    func valid(saved: Bool) -> Bool { (!send && !breakpoints) || (payloads && !saved) }
}

enum CLIWebSocketDirection: String, Codable, Sendable { case sent, received }

/// Dedicated commands keep older grants from interpreting a WebSocket request as an HTTP operation.
struct CLIWebSocketRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable {
        case list = "wsList", show = "wsShow", messages = "wsMessages", search = "wsSearch", watch = "wsWatch"
        case send = "wsSend", replay = "wsReplay", arm = "wsArm", cancel = "wsCancel", resume = "wsResume", drop = "wsDrop"

        var receipt: String? {
            switch self {
            case .send: "sent"
            case .replay: "replayed"
            case .arm: "armed"
            case .cancel: "cancelled"
            case .resume: "resumed"
            case .drop: "dropped"
            default: nil
            }
        }
    }

    var version = 1
    let action: Action
    var id: String?
    var after: Int?
    var limit: Int?
    var direction: CLIWebSocketDirection?
    var text: String?
    var base64: String?
    var message: Int?

    static func decode(_ data: Data) throws -> Self {
        let keys: Set<String> = ["version", "action", "id", "after", "limit", "direction", "text", "base64", "message"]
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: keys), !object.values.contains(where: { $0 is NSNull })
        else { throw CLITransport.Failure.invalidMessage }
        var json = HARJSON(preview: String(decoding: data, as: UTF8.self))
        try json.object(keys) { parser, _ in try parser.skipValue() }
        try json.verifyEnd()
        let request = try JSONDecoder().decode(Self.self, from: data)
        guard request.isValid else { throw CLITransport.Failure.invalidMessage }
        return request
    }

    var isValid: Bool {
        guard version == 1, limit.map({ (1...100).contains($0) }) ?? true,
              (after ?? 0) >= 0, (message ?? 1) > 0,
              action == .list ? id == nil : id.flatMap(UUID.init(uuidString:)) != nil else { return false }
        let plain = text == nil && base64 == nil
        let unpaged = after == nil && limit == nil
        switch action {
        case .list: return plain && message == nil && direction == nil
        case .messages, .watch: return plain && message == nil
        case .search: return message == nil && base64 == nil && text.map { (1...1024).contains($0.utf8.count) } == true
        case .show, .cancel: return plain && unpaged && direction == nil && message == nil
        case .arm: return plain && unpaged && direction != nil && message == nil
        case .drop, .replay: return plain && unpaged && direction == nil && message != nil
        case .send, .resume:
            guard unpaged, (action == .send) == (direction != nil),
                  (action == .resume) == (message != nil) else { return false }
            if plain { return action == .resume }
            if let text { return base64 == nil && text.utf8.count <= WebSocketEvent.payloadLimit }
            guard let base64, let bytes = Data(base64Encoded: base64) else { return false }
            return bytes.count <= WebSocketEvent.payloadLimit && bytes.base64EncodedString() == base64
        }
    }
}

struct CLIWebSocketScope: Codable, Equatable, Sendable {
    let host: String
    let saved: Bool
    let permissions: CLIWebSocketPermissions
    let expiresIn: Int
}

struct CLIWebSocketMessage: Codable, Equatable, Sendable {
    let sequence: Int
    let timestamp: Double
    let direction: CLIWebSocketDirection
    let kind: String
    let byteCount: Int
    let truncated: Bool
    var text: String?
    var base64: String?
    var injected: Bool?
    var edited: Bool?
    var dropped: Bool?
    var originalByteCount: Int?

    func valid(payloads: Bool) -> Bool {
        guard sequence > 0, WebSocketEvent.isValidTimestamp(timestamp), byteCount >= 0,
              truncated == (byteCount > WebSocketEvent.payloadLimit), ["text", "binary"].contains(kind) else { return false }
        if !payloads { return text == nil && base64 == nil }
        if let text { return kind == "text" && base64 == nil && !truncated && text.utf8.count == byteCount }
        guard let base64, let bytes = Data(base64Encoded: base64) else { return false }
        return bytes.count == min(byteCount, WebSocketEvent.payloadLimit)
    }
}

struct CLIWebSocketConnection: Codable, Equatable, Sendable {
    let id: String
    let state: String
    var opened: Double = 0
    var secure = false
    var retained = 0
    var omitted = 0
    var closed: Double?
    var code: Int?
    var reason: String?
    var breakpoint: String?
    var held: CLIWebSocketMessage?
    var expires: Double?
}

struct CLIWebSocketReply: Codable, Sendable {
    var version = 1
    var error: String?
    var scope: CLIWebSocketScope?
    var connections: [CLIWebSocketConnection] = []
    var messages: [CLIWebSocketMessage] = []
    var cursor: Int?
    var more = false
    var gap = false
    var result: String?

    func isValid(for request: CLIWebSocketRequest) -> Bool {
        guard version == 1 else { return false }
        if let error {
            return !error.isEmpty && scope == nil && connections.isEmpty && messages.isEmpty &&
                result == nil && cursor == nil && !more && !gap
        }
        guard let scope, CLIWebSocketHost.canonical(scope.host) == scope.host,
              (1...300).contains(scope.expiresIn), scope.permissions.valid(saved: scope.saved),
              result == request.action.receipt else { return false }
        if result != nil {
            let sending = request.action == .send || request.action == .replay
            return !scope.saved && (sending ? scope.permissions.send : scope.permissions.breakpoints) &&
                connections.isEmpty && messages.isEmpty && !more && !gap && cursor == nil
        }
        let payloads = scope.permissions.payloads
        for row in connections {
            guard UUID(uuidString: row.id) != nil, ["open", "closed", "ended"].contains(row.state),
                  !scope.saved || row.state != "open", row.retained >= 0, row.omitted >= 0,
                  payloads || row.reason == nil, row.held?.valid(payloads: payloads) != false,
                  row.held == nil || request.action != .list,
                  row.breakpoint.map({ ["armed","held"].contains($0) }) ?? true else { return false }
        }
        if request.action == .list {
            return connections.count <= (request.limit ?? 20) && messages.isEmpty && !gap &&
                (cursor ?? -1) >= (request.after ?? 0) && (!more || !connections.isEmpty)
        }
        guard connections.count == 1, connections[0].id == request.id else { return false }
        if request.action == .show { return messages.isEmpty && cursor == nil && !gap && !more }
        guard request.action != .search || payloads, request.action != .watch || !scope.saved,
              let cursor, cursor >= (request.after ?? 0), !more || cursor > (request.after ?? 0),
              messages.count <= (request.limit ?? 20) else { return false }
        var last = request.after ?? 0
        for message in messages {
            guard message.sequence > last, message.sequence <= cursor, message.valid(payloads: payloads),
                  request.direction == nil || message.direction == request.direction else { return false }
            last = message.sequence
        }
        return true
    }
}
