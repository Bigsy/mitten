import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CLIWebSocketReadTests: LiveCaptureTestCase {
    private let host = "api.parcel.test"

    private func message(_ sequence: Int, _ value: String, sent: Bool = false) -> WebSocketEvent {
        .init(kind: .text, sequence: sequence, timestamp: Double(sequence), fromClient: sent,
              byteCount: value.utf8.count, payload: Data(value.utf8))
    }

    private func savedCapture() async throws -> CaptureSession {
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 0)))
        history.append(message(1, "subscribe", sent: true))
        history.append(message(3, "PRIVATE-Parcel"))
        history.append(.init(kind: .binary, sequence: 4, timestamp: 4, fromClient: false,
                             byteCount: 2, payload: Data([0, 255])))
        history.append(.init(kind: .close, sequence: 5, timestamp: 5, code: 1000, reason: "PRIVATE-reason"))
        let urls = ["https://api.parcel.test/path-SECRET", "http://api.parcel.test:8080/path-SECRET",
                    "https://other.test/path-SECRET", "https://api.parcel.test@other.test/path-SECRET",
                    "https://api.parcel.test:70000/path-SECRET"]
        let flows = urls.enumerated().map { index, url in
            TrafficFlow(id: "SECRET-\(index)", method: "GET", url: url, status: 101, note: "SECRET", webSocket: history)
        }
        let file = try makeTemporaryDirectory().appendingPathComponent("Parcel.mitten")
        try CaptureFile(flows: flows, filter: "status:404", scope: .all, evicted: 0, released: 0).write(to: file)
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try await capture.openCapture(from: file)
        return capture
    }

    func testSavedMetadataDoesNotExposePayloadsReasonsOrRawIdentifiers() async throws {
        let capture = try await savedCapture()
        defer { capture.closeWindow() }
        XCTAssertThrowsError(try CLIInspector.startWebSockets(capture: capture, host: host,
                                                             permissions: .init(payloads: true, send: true)))
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: .init())
        let grant = try XCTUnwrap(capture.cliAccess)
        let list = await grant.replyWebSocket(.init(action: .list, limit: 1))
        let alias = try XCTUnwrap(list.connections.first?.id)
        XCTAssertEqual(list.scope?.saved, true)
        XCTAssertTrue(list.more)
        let next = await grant.replyWebSocket(.init(action: .list, after: list.cursor))
        XCTAssertEqual(next.connections.count, 1)
        XCTAssertEqual(next.connections.first?.secure, false)
        XCTAssertFalse(next.more)
        let show = await grant.replyWebSocket(.init(action: .show, id: alias))
        XCTAssertEqual(show.connections.first?.code, 1000)
        let messages = await grant.replyWebSocket(.init(action: .messages, id: alias))
        XCTAssertTrue(messages.gap)
        XCTAssertEqual(messages.messages.map(\.sequence), [1, 3, 4])
        XCTAssertTrue(messages.messages.allSatisfy { $0.text == nil && $0.base64 == nil })
        let json = String(decoding: try JSONEncoder().encode([list, next, show, messages]), as: UTF8.self)
        XCTAssertFalse(json.contains("SECRET"))
        XCTAssertFalse(json.contains("PRIVATE"))
        for request in [CLIWebSocketRequest(action: .search, id: alias, text: "Parcel"),
                        .init(action: .send, id: alias, direction: .sent, text: "send"),
                        .init(action: .watch, id: alias), .init(action: .arm, id: alias, direction: .sent)] {
            let denied = await grant.replyWebSocket(request)
            XCTAssertEqual(denied.error, "denied")
        }
        XCTAssertEqual(grant.reply(.init(action: "list")).error, "denied")
        XCTAssertEqual(grant.replySaved(.init(action: "savedList")).error, "denied")
    }

    func testExecutableReadsSavedTextBinarySearchAndCloseReason() async throws {
        let capture = try await savedCapture()
        defer { capture.closeWindow() }
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: .init(payloads: true))
        let invoke = try cliInvocation(grant: XCTUnwrap(capture.cliAccess?.grantPath))
        func read(_ args: [String]) async throws -> CLIWebSocketReply {
            let result = try await invoke(["ws"] + args)
            XCTAssertEqual(result.exit, 0)
            XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains("SECRET"))
            return try JSONDecoder().decode(CLIWebSocketReply.self, from: result.stdout)
        }
        let list = try await read(["list"])
        let id = try XCTUnwrap(list.connections.first?.id)
        let show = try await read(["show", id])
        XCTAssertEqual(show.connections.first?.reason, "PRIVATE-reason")
        let search = try await read(["search", id, "--text", "parcel", "--direction", "received"])
        XCTAssertEqual(search.messages.map(\.text), ["PRIVATE-Parcel"])
        let binary = try await read(["messages", id, "--after", "3"])
        XCTAssertFalse(binary.gap)
        XCTAssertEqual(binary.messages.first?.base64, "AP8=")
        let denied = try await invoke(["ws", "replay", id, "--message", "1"])
        XCTAssertEqual(denied.exit, 5)
    }

    func testLiveWatchStartsNowAndReportsMissingSequencesAndPageBoundaries() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: .init(payloads: true))
        let grant = try XCTUnwrap(capture.cliAccess)
        let flow = UUID().uuidString
        func receive(_ event: WebSocketEvent) {
            capture.receiveForTesting([.init(sessionID: session, type: .websocket, flowID: flow, webSocket: event)])
        }
        capture.receiveForTesting([.init(sessionID: session, type: .response, flowID: flow, method: "GET",
                                         url: "http://api.parcel.test/ws", status: 101)])
        receive(.init(kind: .open, sequence: 0, timestamp: 0))
        receive(message(1, "previous"))
        let list = await grant.replyWebSocket(.init(action: .list))
        let id = try XCTUnwrap(list.connections.first?.id)
        let ready = await grant.replyWebSocket(.init(action: .watch, id: id))
        XCTAssertEqual(ready.cursor, 1)
        XCTAssertTrue(ready.messages.isEmpty)
        receive(message(2, "skip", sent: true))
        receive(message(3, "first"))
        receive(message(5, "next"))
        let page = await grant.replyWebSocket(.init(action: .watch, id: id, after: ready.cursor, limit: 1, direction: .received))
        XCTAssertEqual(page.messages.map(\.sequence), [3])
        XCTAssertTrue(page.more)
        XCTAssertFalse(page.gap)
        let tail = await grant.replyWebSocket(.init(action: .watch, id: id, after: page.cursor, direction: .received))
        XCTAssertTrue(tail.gap)
        XCTAssertEqual(tail.messages.map(\.sequence), [5])
        XCTAssertFalse(tail.more)
        let old = grant.grantPath
        grant.revoke()
        try CLIInspector.start(capture: capture, host: host, allowsError: true)
        XCTAssertNotEqual(old, capture.cliAccess?.grantPath)
        let denied = await capture.cliAccess?.replyWebSocket(.init(action: .list))
        XCTAssertEqual(denied?.error, "denied")
    }
}
