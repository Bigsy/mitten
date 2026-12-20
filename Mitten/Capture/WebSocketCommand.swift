import Foundation

/// This state belongs to the current control channel. A saved message can never hold a connection.
enum WebSocketBreak: Equatable {
    case armed
    case held(WebSocketEvent, expires: TimeInterval)
}

struct WebSocketCommand: Encodable {
    enum Action: String, Encodable { case send, arm, cancel, resume, drop }

    let action: Action
    var fromClient: Bool?
    var kind: WebSocketEvent.Kind?
    var payload: Data?
    var sequence: Int?

    func validate(current: WebSocketBreak?) throws {
        if let payload {
            guard payload.count <= WebSocketEvent.payloadLimit, kind == .binary ||
                    (kind == .text && String(validating: payload, as: UTF8.self) != nil) else {
                throw ControlError.rejected("invalidPayload")
            }
        }
        switch action {
        case .send:
            guard fromClient != nil, payload != nil, sequence == nil else {
                throw ControlError.rejected("invalidCommand")
            }
            if case .held = current { throw ControlError.rejected("busy") }
        case .arm, .cancel:
            guard kind == nil, payload == nil, sequence == nil, (fromClient != nil) == (action == .arm) else {
                throw ControlError.rejected("invalidCommand")
            }
            if action == .arm {
                guard current == nil else { throw ControlError.rejected("busy") }
            } else {
                guard current == .armed else { throw ControlError.rejected("notArmed") }
            }
        case .resume, .drop:
            guard case .held(let held, _) = current, held.sequence == sequence, fromClient == nil else {
                throw ControlError.rejected("notHeld")
            }
            if kind != nil || payload != nil {
                guard action == .resume, held.canResend, kind == held.kind, payload != nil else {
                    throw ControlError.rejected("bodyLocked")
                }
            }
        }
    }
}

/// Bind a sheet to the live channel and selection that opened it, including across capture restarts.
@MainActor
struct WebSocketControls {
    let engine: EngineControl
    let flowID: String
    let url: String
    let isCurrent: () -> Bool

    var breakpoint: WebSocketBreak? { engine.webSocketBreaks[flowID] }

    func perform(_ command: WebSocketCommand) async throws {
        guard isCurrent() else { throw MessageError("This WebSocket is no longer selected and live.") }
        do {
            try await engine.webSocket(command, flowID: flowID)
        } catch let error as ControlError {
            switch error {
            case .closed, .rejected("notLive"):
                throw MessageError("This WebSocket is no longer available.")
            case .timedOut:
                throw MessageError("No confirmation from the engine. Check the message history before trying again.")
            case .rejected("notHeld"):
                throw MessageError("This message is no longer paused.")
            case .rejected("notArmed"):
                throw MessageError("This breakpoint is no longer waiting for a message.")
            case .rejected("busy"):
                let message = switch command.action {
                case .send: "Mitten can’t send this message right now. Resolve any paused message or try again."
                case .arm: "Mitten can’t arm a WebSocket breakpoint right now. Try again in a moment."
                case .cancel: "Mitten can’t cancel this breakpoint right now. Try again."
                case .resume: "Mitten can’t resume this message right now. Try again."
                case .drop: "Mitten can’t drop this message right now. Try again."
                }
                throw MessageError(message)
            case .rejected("bodyLocked"):
                throw MessageError("Only complete messages can be edited.")
            case .oversized, .rejected("invalidPayload"), .rejected("tooLarge"):
                throw MessageError("Use up to 16 KiB of UTF-8 text or binary data.")
            case .queueFull, .unsent:
                throw MessageError("Mitten couldn’t send the command. Try again.")
            case .rejected:
                throw MessageError("The engine declined the WebSocket command.")
            }
        }
    }
}
