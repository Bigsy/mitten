import Foundation

/// Recheck the current flow at use time. Neither alias maps nor cursors retain payloads.
@MainActor
final class CLIWebSocketGrant {
    private struct Entry {
        let alias: String
        let ordinal: Int
    }
    private let host: String
    let permissions: CLIWebSocketPermissions
    let saved: CaptureSession.SavedCLIContext?
    private weak var run: CaptureSession.Run?
    private let window: UUID
    private let owner = UUID()
    private var entries: [String: Entry] = [:]
    private var sources: [String: String] = [:]
    private var nextOrdinal = 1
    private var stopped = false

    init(capture: CaptureSession, host: String, permissions: CLIWebSocketPermissions) {
        self.host = host
        self.permissions = permissions
        saved = capture.savedCLIContext
        run = capture.run
        window = capture.windowGeneration
    }

    func isCurrent(in capture: CaptureSession) -> Bool {
        guard !stopped, capture.windowGeneration == window else { return false }
        if let saved { return capture.matchesSavedCLIContext(saved) }
        return run != nil && capture.run === run && CLIInspector.canShareWebSockets(in: capture)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        run?.control?.releaseWebSocketBreaks(owner: owner)
        entries.removeAll()
        sources.removeAll()
    }

    func forget(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        sources.removeValue(forKey: entry.alias)
        run?.control?.releaseWebSocketBreaks(owner: owner, flowID: id)
    }

    private func matches(_ flow: TrafficFlow) -> Bool {
        flow.webSocket != nil && flow.canAttachWebSocketHistory &&
            CLISavedProjection.requestedHost(flow, webSocket: true) == host
    }

    private func list(in store: FlowStore, scope: CLIWebSocketScope, after: Int, limit: Int) -> CLIWebSocketReply {
        // Stable ordinals for this grant only. Never expose global traffic positions.
        for id in store.order where entries[id] == nil {
            guard let flow = store.flows[id], matches(flow) else { continue }
            let entry = Entry(alias: UUID().uuidString, ordinal: nextOrdinal)
            nextOrdinal += 1
            entries[id] = entry
            sources[entry.alias] = id
        }
        var reply = CLIWebSocketReply(scope: scope, cursor: after)
        for (id, entry) in entries.sorted(by: { $0.value.ordinal < $1.value.ordinal }) where entry.ordinal > after {
            guard let flow = store.flows[id], matches(flow), let history = flow.webSocket else { continue }
            if reply.connections.count == limit { reply.more = true; break }
            reply.connections.append(connection(entry.alias, flow, history, detail: false))
            reply.cursor = entry.ordinal
        }
        return reply
    }

    private func connection(_ alias: String, _ flow: TrafficFlow, _ history: WebSocketHistory,
                            detail: Bool) -> CLIWebSocketConnection {
        let state = history.closed != nil ? "closed" : (history.ended ? "ended" : "open")
        var row = CLIWebSocketConnection(id: alias, state: state, opened: history.opened.timestamp,
            secure: flow.url?.prefix(8).lowercased() == "https://", retained: history.messages.count,
            omitted: history.omitted, closed: history.closed?.timestamp, code: history.closed?.code,
            reason: detail && permissions.payloads ? history.closed?.reason : nil)
        if !history.ended, let pause = run?.control?.webSocketBreaks[flow.id] {
            switch pause {
            case .armed: row.breakpoint = "armed"
            case .held(let message, let expiry):
                row.breakpoint = "held"
                row.expires = expiry
                if detail { row.held = project(message) }
            }
        }
        return row
    }

    private func project(_ event: WebSocketEvent) -> CLIWebSocketMessage {
        var result = CLIWebSocketMessage(sequence: event.sequence, timestamp: event.timestamp,
            direction: event.fromClient == true ? .sent : .received, kind: event.kind.rawValue,
            byteCount: event.byteCount ?? 0, truncated: event.isTruncated,
            injected: event.injected, edited: event.edited, dropped: event.dropped,
            originalByteCount: event.originalByteCount)
        if permissions.payloads, let bytes = event.payload {
            if event.kind == .text, !event.isTruncated, let text = String(validating: bytes, as: UTF8.self) {
                result.text = text
            } else {
                result.base64 = bytes.base64EncodedString()
            }
        }
        return result
    }

    func reply(_ request: CLIWebSocketRequest, in capture: CaptureSession,
               scope: CLIWebSocketScope) async -> CLIWebSocketReply {
        switch request.action {
        case .list: return list(in: capture.store, scope: scope, after: request.after ?? 0, limit: request.limit ?? 20)
        case .send, .replay: guard permissions.send else { return .init(error: "denied") }
        case .arm, .cancel, .resume, .drop: guard permissions.breakpoints else { return .init(error: "denied") }
        case .search: guard permissions.payloads else { return .init(error: "denied") }
        case .watch: guard saved == nil else { return .init(error: "denied") }
        case .messages, .show: break
        }
        guard let id = request.id, let source = sources[id], let flow = capture.store.flows[source],
              matches(flow), let history = flow.webSocket else { return .init(error: "notFound") }
        if let receipt = request.action.receipt {
            guard !history.ended, saved == nil, capture.currentPolicy?.paused == false,
                  let engine = capture.engineControl, engine.session == capture.store.sessionID,
                  !Task.isCancelled else { return .init(error: "notLive") }
            do {
                let command = try makeCommand(request, history: history, pause: engine.webSocketBreaks[source])
                try await engine.webSocket(command, flowID: source, owner: owner)
                if stopped || sources[id] != source {
                    engine.releaseWebSocketBreaks(owner: owner, flowID: source)
                }
                return .init(scope: scope, result: receipt)
            } catch let error as ControlError {
                switch error {
                case .rejected("busy"): return .init(error: "busy")
                case .rejected("notHeld"): return .init(error: "notHeld")
                case .rejected("notArmed"): return .init(error: "notArmed")
                case .rejected("notFound"): return .init(error: "notFound")
                case .unsent, .queueFull: return .init(error: "notSent")
                case .rejected("notLive"): return .init(error: "notLive")
                case .rejected("bodyLocked"): return .init(error: "incomplete")
                case .rejected("tooLarge"), .oversized: return .init(error: "tooLarge")
                case .rejected: return .init(error: "invalidPayload")
                default: return .init(error: "unconfirmed")
                }
            } catch { return .init(error: "unconfirmed") }
        }

        let row = connection(id, flow, history, detail: request.action == .show || request.action == .watch)
        var reply = CLIWebSocketReply(scope: scope, connections: [row])
        if request.action == .show { return reply }
        let latest = history.omitted + history.messages.count
        if request.action == .watch && request.after == nil {
            reply.cursor = latest
            return reply
        }
        var cursor = request.after ?? 0
        guard cursor <= latest else { return .init(error: "notFound") }
        // Allow room for one held payload on watch. Each text byte may expand
        // into six characters in JSON. Keep the next match for the following page.
        var budget = 128 * 1024
        for event in history.messages where event.sequence > cursor {
            let matchesDirection = request.direction == nil || (event.fromClient == (request.direction == .sent))
            let include = matchesDirection && (request.text.map {
                event.kind == .text && event.retainedText().range(of: $0, options: .caseInsensitive) != nil
            } ?? true)
            if include {
                let cost = 512 + (permissions.payloads ? event.payloadBytes * 6 : 0)
                if reply.messages.count == (request.limit ?? 20) || cost > budget {
                    reply.more = true
                    break
                }
                budget -= cost
                reply.messages.append(project(event))
            }
            if event.sequence > cursor + 1 { reply.gap = true }
            cursor = event.sequence
        }
        if !reply.more && latest > cursor { reply.gap = true; cursor = latest }
        reply.cursor = cursor
        return reply
    }

    private func makeCommand(_ request: CLIWebSocketRequest, history: WebSocketHistory,
                             pause: WebSocketBreak?) throws -> WebSocketCommand {
        switch request.action {
        case .send:
            if let text = request.text {
                return .init(action: .send, fromClient: request.direction == .sent, kind: .text, payload: Data(text.utf8))
            }
            return .init(action: .send, fromClient: request.direction == .sent, kind: .binary,
                         payload: request.base64.flatMap { Data(base64Encoded: $0) })
        case .replay:
            guard let message = history.messages.first(where: { $0.sequence == request.message }) else {
                throw ControlError.rejected("notFound")
            }
            guard message.canResend else { throw ControlError.rejected("bodyLocked") }
            return .init(action: .send, fromClient: message.fromClient, kind: message.kind, payload: message.payload)
        case .arm: return .init(action: .arm, fromClient: request.direction == .sent)
        case .cancel: return .init(action: .cancel)
        case .drop: return .init(action: .drop, sequence: request.message)
        case .resume:
            guard case .held(let held, _) = pause, held.sequence == request.message else {
                throw ControlError.rejected("notHeld")
            }
            if let text = request.text {
                guard held.kind == .text else { throw ControlError.rejected("invalidPayload") }
                return .init(action: .resume, kind: .text, payload: Data(text.utf8), sequence: held.sequence)
            }
            if let base64 = request.base64 {
                guard held.kind == .binary else { throw ControlError.rejected("invalidPayload") }
                return .init(action: .resume, kind: .binary, payload: Data(base64Encoded: base64), sequence: held.sequence)
            }
            return .init(action: .resume, sequence: held.sequence)
        default: throw ControlError.rejected("invalidCommand")
        }
    }
}
