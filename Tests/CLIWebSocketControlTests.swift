import Foundation
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class CLIWebSocketControlTests: LiveCaptureTestCase {
    private let host = "api.parcel.test"
    private let permissions = CLIWebSocketPermissions(payloads: true, send: true, breakpoints: true)

    func testTransportListsMatchingConnectionsAndSendsAndReplaysInTheExpectedDirections() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        let first = addSocket(capture, session: session, host: host)
        let captured = Data([0, 255, 23])
        addMessage(capture, session: session, flow: first, sequence: 1, fromClient: false, kind: .binary, data: captured)
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: permissions)
        let grant = try credential(for: capture)
        let original = try await call(.init(action: .list), grant: grant)
        let alias = try connectionID(original)
        XCTAssertEqual(original.scope?.host, host)
        XCTAssertNotEqual(alias.lowercased(), first.lowercased())

        _ = addSocket(capture, session: session, host: "other.parcel.test")
        let second = addSocket(capture, session: session, host: host)
        let updated = try await call(.init(action: .list), grant: grant)
        let ids = Set(updated.connections.map(\.id))
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(ids.contains(alias))
        XCTAssertFalse(ids.map { $0.lowercased() }.contains(second.lowercased()))

        let sent = try await forward(
            .init(action: .send, id: alias, direction: .sent, text: "café"),
            engineAction: "send", result: "sent", flow: first, grant: grant, engine: engine, session: session
        )
        XCTAssertEqual(sent["fromClient"] as? Bool, true)
        XCTAssertEqual(sent["kind"] as? String, "text")
        XCTAssertEqual(sent["payload"] as? String, Data("café".utf8).base64EncodedString())

        let received = try await forward(
            .init(action: .send, id: alias, direction: .received, base64: "AP8="),
            engineAction: "send", result: "sent", flow: first, grant: grant, engine: engine, session: session
        )
        XCTAssertEqual(received["fromClient"] as? Bool, false)
        XCTAssertEqual(received["kind"] as? String, "binary")
        XCTAssertEqual(received["payload"] as? String, "AP8=")

        let replay = try await forward(
            .init(action: .replay, id: alias, message: 1),
            engineAction: "send", result: "replayed", flow: first, grant: grant, engine: engine, session: session
        )
        XCTAssertEqual(replay["fromClient"] as? Bool, false)
        XCTAssertEqual(replay["kind"] as? String, "binary")
        XCTAssertEqual(replay["payload"] as? String, captured.base64EncodedString())
    }

    func testSendAndReplayWhileArmedPreserveTheBreakpointAndBOM() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        let flow = addSocket(capture, session: session, host: "api_gateway")
        let bytes = Data("\u{FEFF}ping".utf8)
        addMessage(capture, session: session, flow: flow, sequence: 1, fromClient: true, kind: .text, data: bytes)
        try CLIInspector.startWebSockets(capture: capture, host: "API_GATEWAY", permissions: permissions)
        let grant = try credential(for: capture)
        let invoke = try cliInvocation(grant: XCTUnwrap(capture.cliAccess?.grantPath))
        let listing = try await invoke(["ws", "list"])
        XCTAssertEqual(listing.exit, 0)
        let alias = try connectionID(JSONDecoder().decode(CLIWebSocketReply.self, from: listing.stdout))
        let messages = try await invoke(["ws", "messages", alias])
        XCTAssertEqual(messages.exit, 0)
        let decoded = try JSONDecoder().decode(CLIWebSocketReply.self, from: messages.stdout)
        XCTAssertEqual(try XCTUnwrap(decoded.messages.first?.text).utf8.count, bytes.count)
        let watchRequest = CLIWebSocketRequest(action: .watch, id: alias, after: 0)
        let watch = try await call(watchRequest, grant: grant)
        XCTAssertTrue(watch.isValid(for: watchRequest))
        XCTAssertEqual(Data(try XCTUnwrap(watch.messages.first?.text).utf8), bytes)

        _ = try await forward(.init(action: .arm, id: alias, direction: .received),
            engineAction: "arm", result: "armed", flow: flow, grant: grant, engine: engine, session: session,
            state: "armed")
        for request in [CLIWebSocketRequest(action: .send, id: alias, direction: .sent, text: "\u{FEFF}ping"),
                        .init(action: .replay, id: alias, message: 1)] {
            let command = try await forward(request, engineAction: "send",
                result: request.action == .send ? "sent" : "replayed", flow: flow, grant: grant, engine: engine, session: session)
            XCTAssertEqual(command["payload"] as? String, bytes.base64EncodedString())
            XCTAssertEqual(capture.engineControl?.webSocketBreaks[flow], .armed)
        }
        let held = WebSocketEvent(kind: .text, sequence: 2, timestamp: 10, fromClient: false,
                                  byteCount: bytes.count, payload: bytes)
        capture.receiveForTesting([.init(sessionID: session, type: .websocketControl, flowID: flow,
            expires: Date().timeIntervalSince1970 + 30, state: "held", webSocket: held)])
        let show = try await invoke(["ws", "show", alias])
        XCTAssertEqual(show.exit, 0)
        let status = try JSONDecoder().decode(CLIWebSocketReply.self, from: show.stdout)
        XCTAssertEqual(Data(try XCTUnwrap(status.connections.first?.held?.text).utf8), bytes)
        let blocked = try await call(.init(action: .replay, id: alias, message: 1), grant: grant)
        XCTAssertEqual(blocked.error, "busy")
    }

    func testTransportArmsTheSocketOnceAndResumesEditedOrDropsTheMatchingMessage() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        let flow = addSocket(capture, session: session, host: host)
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: permissions)
        let grant = try credential(for: capture)
        let listing = try await call(.init(action: .list), grant: grant)
        let alias = try connectionID(listing)

        let firstArm = try await forward(.init(action: .arm, id: alias, direction: .received),
            engineAction: "arm", result: "armed", flow: flow, grant: grant, engine: engine, session: session,
            state: "armed")
        XCTAssertEqual(firstArm["fromClient"] as? Bool, false)
        await hold(capture, engine: engine, session: session, flow: flow, sequence: 1, fromClient: false)
        let stale = try await call(.init(action: .drop, id: alias, message: 2), grant: grant)
        XCTAssertEqual(stale.error, "notHeld")

        let resumed = try await forward(.init(action: .resume, id: alias, text: "changed", message: 1),
            engineAction: "resume", result: "resumed", flow: flow, grant: grant, engine: engine, session: session,
            state: "idle")
        XCTAssertEqual(resumed["sequence"] as? Int, 1)
        XCTAssertEqual(resumed["kind"] as? String, "text")
        XCTAssertEqual(resumed["payload"] as? String, Data("changed".utf8).base64EncodedString())

        let consumed = try await call(.init(action: .drop, id: alias, message: 1), grant: grant)
        XCTAssertEqual(consumed.error, "notHeld")
        let secondArm = try await forward(.init(action: .arm, id: alias, direction: .sent),
            engineAction: "arm", result: "armed", flow: flow, grant: grant, engine: engine, session: session,
            state: "armed")
        XCTAssertEqual(secondArm["fromClient"] as? Bool, true)
        await hold(capture, engine: engine, session: session, flow: flow, sequence: 2, fromClient: true)
        let dropped = try await forward(.init(action: .drop, id: alias, message: 2),
            engineAction: "drop", result: "dropped", flow: flow, grant: grant, engine: engine, session: session,
            state: "idle")
        XCTAssertEqual(dropped["sequence"] as? Int, 2)
        XCTAssertNil(dropped["payload"])

        _ = try await forward(.init(action: .arm, id: alias, direction: .sent),
            engineAction: "arm", result: "armed", flow: flow, grant: grant, engine: engine, session: session,
            state: "armed")
        _ = try await forward(.init(action: .cancel, id: alias),
            engineAction: "cancel", result: "cancelled", flow: flow, grant: grant, engine: engine, session: session,
            state: "idle")
    }

    func testTransportDenialsForHostPermissionAndIncompleteReplayNeverSendAnEngineCommand() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        let commands = recordUnexpectedCommands(capture, session: session)
        let visible = addSocket(capture, session: session, host: host)
        let hidden = addSocket(capture, session: session, host: "other.parcel.test")
        let maximum = WebSocketEvent.payloadLimit
        addMessage(capture, session: session, flow: visible, sequence: 1, fromClient: true,
                   kind: .binary, data: Data(repeating: 1, count: maximum), fullSize: maximum + 1)
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: permissions)
        let grant = try credential(for: capture)
        let listing = try await call(.init(action: .list), grant: grant)
        let alias = try connectionID(listing)
        XCTAssertEqual(listing.connections.count, 1)
        let mismatch = try await call(.init(action: .send, id: hidden, direction: .sent, text: "outside"), grant: grant)
        XCTAssertEqual(mismatch.error, "notFound")
        let incomplete = try await call(.init(action: .replay, id: alias, message: 1), grant: grant)
        XCTAssertEqual(incomplete.error, "incomplete")
        let missing = try await call(.init(action: .replay, id: alias, message: 2), grant: grant)
        XCTAssertEqual(missing.error, "notFound")
        let nothingArmed = try await call(.init(action: .cancel, id: alias), grant: grant)
        XCTAssertEqual(nothingArmed.error, "notArmed")

        capture.cliAccess?.revoke()
        try CLIInspector.startWebSockets(capture: capture, host: host,
            permissions: .init(payloads: true, send: false, breakpoints: false))
        let readOnly = try credential(for: capture)
        let readOnlyListing = try await call(.init(action: .list), grant: readOnly)
        let readOnlyAlias = try connectionID(readOnlyListing)
        let unsent = try await call(.init(action: .send, id: readOnlyAlias, direction: .sent, text: "outside"), grant: readOnly)
        let unarmed = try await call(.init(action: .arm, id: readOnlyAlias, direction: .received), grant: readOnly)
        XCTAssertEqual(unsent.error, "denied")
        XCTAssertEqual(unarmed.error, "denied")
        XCTAssertEqual(commands.value.withLock { $0 }, 0)
    }

    func testRevocationResumesOnlyTheCLIHeldMessageUnchanged() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        let flow = addSocket(capture, session: session, host: host)
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: permissions)
        let grant = try credential(for: capture)
        let alias = try await connectionID(call(.init(action: .list), grant: grant))
        _ = try await forward(.init(action: .arm, id: alias, direction: .sent),
                              engineAction: "arm", result: "armed", flow: flow, grant: grant, engine: engine,
                              session: session, state: "armed")
        await hold(capture, engine: engine, session: session, flow: flow, sequence: 1, fromClient: true)
        let status = try await call(.init(action: .show, id: alias), grant: grant)
        XCTAssertEqual(status.connections.first?.held?.text, "held")
        let manual = addSocket(capture, session: session, host: host)
        await hold(capture, engine: engine, session: session, flow: manual, sequence: 4, fromClient: false)
        capture.cliAccess?.revoke()
        let next = await engine.command()
        let release = try XCTUnwrap(next)
        XCTAssertEqual(release["flowID"] as? String, flow)
        let command = try XCTUnwrap(release["webSocket"] as? [String: Any])
        XCTAssertEqual(command["action"] as? String, "resume")
        XCTAssertEqual(command["sequence"] as? Int, 1)
        XCTAssertNil(command["payload"])
        engine.answer(release, session: session)
        XCTAssertNotNil(capture.engineControl?.webSocketBreaks[manual])
    }

    func testDefiniteWriteFailuresAreNotAmbiguous() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        _ = addSocket(capture, session: session, host: host)
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: permissions)
        let grant = try credential(for: capture)
        let listing = try await call(.init(action: .list), grant: grant)
        let alias = try connectionID(listing)
        for failure in [ControlError.queueFull, .unsent, .closed] {
            capture.run?.control = EngineControl(session: session) { _, completion in completion(failure) }
            let result = try await call(.init(action: .send, id: alias, direction: .sent, text: "ping"), grant: grant)
            XCTAssertEqual(result.error, "notSent")
        }
    }

    func testPausedCaptureRejectsAnOtherwiseAuthorizedSend() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        _ = addSocket(capture, session: session, host: host)
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: permissions)
        let grant = try credential(for: capture)
        let listing = try await call(.init(action: .list), grant: grant)
        let alias = try connectionID(listing)

        let pause = Task { await capture.setPaused(true) }
        let next = await engine.command()
        let policy = try XCTUnwrap(next)
        XCTAssertEqual(policy["type"] as? String, "setPolicy")
        XCTAssertEqual(policy["paused"] as? Bool, true)
        engine.answer(policy, session: session)
        try await pause.value.requireInstalled()
        XCTAssertEqual(capture.currentPolicy?.paused, true)

        let commands = recordUnexpectedCommands(capture, session: session)
        let refused = try await call(.init(action: .send, id: alias, direction: .sent, text: "paused"), grant: grant)
        XCTAssertEqual(refused.error, "notLive")
        XCTAssertEqual(commands.value.withLock { $0 }, 0)
    }

    func testRevocationAndExpiryCloseTheTransportAndRejectRetainedGrantReferences() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        let commands = recordUnexpectedCommands(capture, session: session)
        _ = addSocket(capture, session: session, host: host)
        for expires in [false, true] {
            try CLIInspector.startWebSockets(capture: capture, host: host, permissions: permissions,
                                            lifetime: expires ? .seconds(1) : .seconds(300))
            let access = try XCTUnwrap(capture.cliAccess)
            let grant = try credential(for: capture)
            // Resolve the alias in-process so this short grant's first use doesn't depend on
            // Unix-socket scheduling under a parallel test run.
            let listing = await access.replyWebSocket(.init(action: .list))
            let alias = try connectionID(listing)
            let request = CLIWebSocketRequest(action: .send, id: alias, direction: .sent, text: "expired-or-revoked")
            if expires {
                await eventually("WebSocket grant expiry") { capture.cliAccess == nil }
            } else {
                access.revoke()
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: access.grantPath))
            let denied = await access.replyWebSocket(request)
            XCTAssertEqual(denied.error, "staleSession")
            do {
                _ = try await call(request, grant: grant)
                XCTFail("A stale credential connected to a WebSocket grant")
            } catch {
                XCTAssertEqual(error as? CLITransport.Failure, .unavailable)
            }
        }
        XCTAssertEqual(commands.value.withLock { $0 }, 0)
    }

    private func credential(for capture: CaptureSession) throws -> String {
        try CLITransport.readGrant(XCTUnwrap(capture.cliAccess?.grantPath))
    }

    private func call(_ request: CLIWebSocketRequest, grant: String) async throws -> CLIWebSocketReply {
        try await offMain { try CLITransport.callWebSocket(request, grant: grant) }
    }

    private func connectionID(_ list: CLIWebSocketReply) throws -> String {
        XCTAssertNil(list.error)
        let id = try XCTUnwrap(list.connections.first).id
        XCTAssertNotNil(UUID(uuidString: id))
        return id
    }

    private func addSocket(_ capture: CaptureSession, session: String, host: String) -> String {
        let id = UUID().uuidString.lowercased()
        let now = Date().timeIntervalSince1970
        capture.receiveForTesting([
            .init(sessionID: session, type: .response, flowID: id, method: "GET",
                  url: "https://\(host)/subscription", started: now, ended: now, status: 101,
                  response: .init(headers: [Header("Upgrade", "websocket")])),
            .init(sessionID: session, type: .websocket, flowID: id,
                  webSocket: .init(kind: .open, sequence: 0, timestamp: now))
        ])
        return id
    }

    private func addMessage(_ capture: CaptureSession, session: String, flow: String, sequence: Int,
                            fromClient: Bool, kind: WebSocketEvent.Kind, data: Data, fullSize: Int? = nil) {
        let event = WebSocketEvent(kind: kind, sequence: sequence, timestamp: Date().timeIntervalSince1970,
                                   fromClient: fromClient, byteCount: fullSize ?? data.count, payload: data)
        capture.receiveForTesting([.init(sessionID: session, type: .websocket, flowID: flow, webSocket: event)])
    }

    private func forward(_ request: CLIWebSocketRequest, engineAction: String, result: String, flow: String,
                         grant: String, engine: FakeEngine, session: String, state: String? = nil) async throws -> [String: Any] {
        let pending = Task { try await call(request, grant: grant) }
        defer { pending.cancel() }
        let next = await engine.command()
        let command = try XCTUnwrap(next)
        XCTAssertEqual(command["type"] as? String, "websocketControl")
        XCTAssertEqual(command["flowID"] as? String, flow)
        let message = try XCTUnwrap(command["webSocket"] as? [String: Any])
        XCTAssertEqual(message["action"] as? String, engineAction)
        if let state {
            engine.send(WireLine.event("websocketControl", session, #","flowID":"\#(flow)","state":"\#(state)""#))
        }
        engine.answer(command, session: session)
        let reply = try await pending.value
        XCTAssertNil(reply.error)
        XCTAssertEqual(reply.result, result)
        return message
    }

    private func hold(_ capture: CaptureSession, engine: FakeEngine, session: String, flow: String,
                      sequence: Int, fromClient: Bool) async {
        let now = Date().timeIntervalSince1970
        let fields = #","flowID":"\#(flow)","state":"held","expires":\#(now + 30)"#
        let message = #","webSocket":{"kind":"text","sequence":\#(sequence),"timestamp":\#(now),"fromClient":\#(fromClient),"byteCount":4,"payload":"aGVsZA=="}"#
        engine.send(WireLine.event("websocketControl", session, fields + message))
        await eventually("engine to report held message \(sequence)") {
            guard case .held(let event, _)? = capture.run?.control?.webSocketBreaks[flow] else { return false }
            return event.sequence == sequence
        }
    }

    private final class CommandCount: Sendable {
        let value = Mutex(0)
    }

    private func recordUnexpectedCommands(_ capture: CaptureSession, session: String) -> CommandCount {
        let commands = CommandCount()
        capture.run?.control = EngineControl(session: session) { _, completion in
            commands.value.withLock { $0 += 1 }
            completion(.unsent)
        }
        return commands
    }
}
