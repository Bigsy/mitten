import Foundation
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class WebSocketControlTests: XCTestCase {
    private func event(_ kind: WebSocketEvent.Kind, bytes: Data, length: Int? = nil) -> WebSocketEvent {
        WebSocketEvent(kind: kind, sequence: 3, timestamp: 1, fromClient: false,
                       byteCount: length ?? bytes.count, payload: bytes)
    }

    func testDraftPreservesBytesAndRequiresUTF8ForText() throws {
        let binary = Data([0, 0xff, 13, 10])
        var draft = WebSocketDraft(event(.binary, bytes: binary))
        XCTAssertTrue(draft.binary)
        XCTAssertEqual(draft.payload, .success(binary))
        draft.text = "invalid"
        XCTAssertEqual(draft.payload, .failure(MessageError("Enter valid Base64, including padding if needed.")))
        let original = Data("a\u{202e}hidden".utf8)
        var text = WebSocketDraft(event(.text, bytes: original))
        XCTAssertFalse(text.binary)
        XCTAssertTrue(text.useBase64)
        XCTAssertEqual(text.payload, .success(original))
        text.text = binary.base64EncodedString()
        XCTAssertEqual(text.payload, .failure(MessageError("Enter Base64 that decodes to valid UTF-8 text.")))
        var empty = WebSocketDraft()
        XCTAssertEqual(empty.payload, .success(Data()))
        empty.text = String(repeating: "é", count: WebSocketEvent.payloadLimit / 2)
        XCTAssertEqual(try empty.payload.get().count, WebSocketEvent.payloadLimit)
        empty.text += "!"
        XCTAssertEqual(empty.payload, .failure(MessageError("Shorten the text to 16 KiB or less.")))
    }

    func testDraftRevalidatesWhenFormatAndTextChange() {
        var draft = WebSocketDraft()
        draft.text = "parcel"
        XCTAssertEqual(draft.payload, .success(Data("parcel".utf8)))
        draft.binary = true
        XCTAssertEqual(draft.payload, .failure(MessageError("Enter valid Base64, including padding if needed.")))
        let maxBytes = Data(repeating: 0xff, count: WebSocketEvent.payloadLimit)
        draft.text = maxBytes.base64EncodedString()
        XCTAssertEqual(draft.payload, .success(maxBytes))
        draft.text = (maxBytes + Data([0xff])).base64EncodedString()
        XCTAssertEqual(draft.payload, .failure(MessageError("Use Base64 that decodes to 16 KiB or less.")))
    }

    func testDraftChangeDetectionIncludesDirectionFormatAndExactUTF8() {
        var original = WebSocketDraft()
        original.text = "\u{e9}"
        var draft = original
        draft.fromClient.toggle()
        XCTAssertNotEqual(draft, original)
        draft = original
        draft.binary.toggle()
        XCTAssertNotEqual(draft, original)
        draft = original
        draft.text = "e\u{301}"
        XCTAssertEqual(draft.text, original.text)
        XCTAssertNotEqual(draft, original)
    }

    func testEditsRequireCompleteMatchingHeldMessage() throws {
        let original = Data(repeating: 65, count: WebSocketEvent.payloadLimit)
        let incomplete = event(.text, bytes: original, length: original.count + 1)
        let truncated = WebSocketBreak.held(incomplete, expires: 20)
        let current = WebSocketBreak.held(event(.text, bytes: original), expires: 20)
        let edit = WebSocketCommand(action: .resume, kind: .text, payload: Data(), sequence: 3)
        XCTAssertThrowsError(try edit.validate(current: nil))
        XCTAssertThrowsError(try edit.validate(current: .armed))
        XCTAssertThrowsError(try edit.validate(current: truncated))
        XCTAssertNoThrow(try edit.validate(current: current))
        XCTAssertNoThrow(try WebSocketCommand(action: .resume, sequence: 3).validate(current: truncated))
        XCTAssertNoThrow(try WebSocketCommand(action: .drop, sequence: 3).validate(current: truncated))
        XCTAssertThrowsError(try WebSocketCommand(action: .drop, sequence: 2).validate(current: current))
        XCTAssertThrowsError(try WebSocketCommand(action: .cancel).validate(current: current)) {
            XCTAssertEqual($0 as? ControlError, .rejected("notArmed"))
        }
        let send = WebSocketCommand(action: .send, fromClient: true, kind: .text, payload: Data())
        XCTAssertNoThrow(try send.validate(current: .armed))
        XCTAssertThrowsError(try send.validate(current: current)) {
            XCTAssertEqual($0 as? ControlError, .rejected("busy"))
        }
        XCTAssertThrowsError(try WebSocketCommand(action: .resume, kind: .binary, payload: Data(), sequence: 3)
            .validate(current: current))
        for bytes in [Data([0xff]), original + Data([1])] {
            XCTAssertThrowsError(try WebSocketCommand(action: .send, fromClient: true, kind: .text, payload: bytes)
                .validate(current: nil))
        }
    }

    func testEngineRejectionsDescribeTheActionAndPayloadLimit() async throws {
        let (stream, writer) = AsyncStream.makeStream(of: Data.self)
        let engine = EngineControl(session: "here") { data, done in writer.yield(data); done(nil) }
        defer { engine.close(); writer.finish() }
        let controls = WebSocketControls(engine: engine, flowID: "ws", url: "https://parcel.test/live") { true }
        let send = WebSocketCommand(action: .send, fromClient: true, kind: .text, payload: Data())
        let arm = WebSocketCommand(action: .arm, fromClient: false)
        let payloadLimit = "Use up to 16 KiB of UTF-8 text or binary data."
        let scenarios = [
            (send, "busy", "Mitten can’t send this message right now. Resolve any paused message or try again."),
            (arm, "busy", "Mitten can’t arm a WebSocket breakpoint right now. Try again in a moment."),
            (send, "invalidPayload", payloadLimit),
            (send, "tooLarge", payloadLimit),
        ]
        var iterator = stream.makeAsyncIterator()
        for (command, code, message) in scenarios {
            let sent = Task { try await controls.perform(command) }
            let next = await iterator.next()
            let data = try XCTUnwrap(next)
            let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let id = try XCTUnwrap(envelope["id"] as? String)
            engine.receive([.event(.init(sessionID: "here", type: .answer, id: id, ok: false, error: code))])
            do {
                try await sent.value
                XCTFail("Expected engine rejection \(code)")
            } catch {
                XCTAssertEqual(error as? MessageError, MessageError(message))
            }
        }
    }

    func testLiveCommandsUseTheOriginalSessionAndOnlyMatchingHolds() async throws {
        let (stream, writer) = AsyncStream.makeStream(of: Data.self)
        let engine = EngineControl(session: "here") { data, done in writer.yield(data); done(nil) }
        defer { engine.close(); writer.finish() }
        let controls = WebSocketControls(engine: engine, flowID: "ws", url: "https://parcel.test/live") { true }
        let stale = WebSocketControls(engine: engine, flowID: "ws", url: controls.url) { false }
        let bytes = Data([0, 255])
        let send = WebSocketCommand(action: .send, fromClient: false, kind: .binary, payload: bytes)
        do { try await stale.perform(send); XCTFail("Stale send accepted") } catch is MessageError {}
        let sent = Task { try await controls.perform(send) }
        var iterator = stream.makeAsyncIterator()
        let next = await iterator.next()
        let data = try XCTUnwrap(next)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(envelope["type"] as? String, "websocketControl")
        XCTAssertEqual(envelope["flowID"] as? String, "ws")
        let command = try XCTUnwrap(envelope["webSocket"] as? [String: Any])
        XCTAssertEqual(command["action"] as? String, "send")
        XCTAssertEqual(command["payload"] as? String, bytes.base64EncodedString())
        XCTAssertEqual(command["kind"] as? String, "binary")
        XCTAssertEqual(command["fromClient"] as? Bool, false)
        engine.receive([.event(.init(sessionID: "here", type: .answer, id: envelope["id"] as? String, ok: true))])
        try await sent.value
        let original = event(.binary, bytes: bytes)
        let held = FlowEvent(sessionID: "here", type: .websocketControl, flowID: "ws",
                             expires: 20, state: "held", webSocket: original)
        engine.receive([.event(.init(sessionID: "here", type: .websocketControl, flowID: "ws", state: "armed"))])
        XCTAssertEqual(controls.breakpoint, .armed)
        engine.receive([.event(held),
                        .event(.init(sessionID: "there", type: .websocketControl, flowID: "ws", state: "idle")),
                        .event(.init(sessionID: "here", type: .websocketControl, flowID: "other", state: "idle"))])
        XCTAssertEqual(controls.breakpoint, .held(original, expires: 20))
        engine.receive([.event(.init(sessionID: "here", type: .websocket, flowID: "ws",
                                     webSocket: .init(kind: .close, sequence: 4, timestamp: 22)))])
        XCTAssertNil(controls.breakpoint)
        engine.receive([.event(held)])
        engine.close()
        XCTAssertNil(controls.breakpoint)
    }

    func testTimedOutArmKeepsOwnershipUntilLateAcceptanceAndCanBeCancelled() async throws {
        let (engine, writes) = makeRecordingEngine()
        defer { engine.close() }
        let owner = UUID()
        let arm = Task { try await engine.webSocket(.init(action: .arm, fromClient: true), flowID: "ws", owner: owner) }
        let original = try await writes.command(at: 0, in: self, action: "arm")
        await expectFailure(arm, .timedOut)
        let competing = Task { try await engine.webSocket(.init(action: .arm, fromClient: false), flowID: "ws") }
        await expectFailure(competing, .rejected("busy"))
        XCTAssertEqual(writes.count, 1)

        engine.receive([.event(state("armed")), .event(answer(original))])
        let cancel = Task { try await engine.webSocket(.init(action: .cancel), flowID: "ws", owner: owner) }
        let cancelling = try await writes.command(at: 1, in: self, action: "cancel")
        engine.receive([.event(state("idle")), .event(answer(cancelling))])
        try await cancel.value
        XCTAssertNil(engine.webSocketBreaks["ws"])
    }

    func testGrantRevocationCleansUpAnArmThatWasStillAwaitingConfirmation() async throws {
        for becomesHeld in [false, true] {
            let (engine, writes) = makeRecordingEngine()
            defer { engine.close() }
            let owner = UUID()
            let arm = Task { try await engine.webSocket(.init(action: .arm, fromClient: true), flowID: "ws", owner: owner) }
            let original = try await writes.command(at: 0, in: self, action: "arm")
            if !becomesHeld { engine.releaseWebSocketBreaks(owner: owner) }
            await expectFailure(arm, .timedOut)
            if becomesHeld { engine.releaseWebSocketBreaks(owner: owner, flowID: "ws") }
            XCTAssertEqual(writes.count, 1)

            engine.receive([.event(state("armed")), .event(answer(original))])
            let cancel = try await writes.command(at: 1, in: self, action: "cancel")
            if becomesHeld {
                let held = event(.text, bytes: Data("original".utf8))
                engine.receive([.event(state("held", message: held)), .event(answer(cancel, error: "notArmed"))])
                let resume = try await writes.command(at: 2, in: self, action: "resume")
                let resolution = try XCTUnwrap(resume["webSocket"] as? [String: Any])
                XCTAssertEqual(resolution["sequence"] as? Int, held.sequence)
                XCTAssertNil(resolution["payload"])
                XCTAssertNil(resolution["kind"])
                engine.receive([.event(state("idle")), .event(answer(resume))])
            } else {
                engine.receive([.event(state("idle")), .event(answer(cancel))])
            }
            XCTAssertNil(engine.webSocketBreaks["ws"])
        }
    }

    func testLateRefusalAllowsRetryAndOldCleanupLeavesTheManualArmAlone() async throws {
        let (engine, writes) = makeRecordingEngine()
        defer { engine.close() }
        let owner = UUID()
        let first = Task { try await engine.webSocket(.init(action: .arm, fromClient: true), flowID: "ws", owner: owner) }
        let original = try await writes.command(at: 0, in: self, action: "arm")
        await expectFailure(first, .timedOut)
        engine.receive([.event(answer(original, error: "busy"))])

        let retry = Task { try await engine.webSocket(.init(action: .arm, fromClient: true), flowID: "ws", owner: owner) }
        let retried = try await writes.command(at: 1, in: self, action: "arm")
        engine.receive([.event(state("armed")), .event(answer(retried))])
        try await retry.value
        engine.releaseWebSocketBreaks(owner: owner)
        // Settle the old arm before its scheduled cleanup has a chance to run.
        engine.receive([.event(state("idle"))])
        let manual = Task { try await engine.webSocket(.init(action: .arm, fromClient: false), flowID: "ws") }
        let manualArm = try await writes.command(at: 2, in: self, action: "arm")
        engine.receive([.event(answer(original, error: "busy")), .event(state("armed")), .event(answer(manualArm))])
        try await manual.value
        engine.releaseWebSocketBreaks(owner: owner)
        let wrongOwner = Task { try await engine.webSocket(.init(action: .cancel), flowID: "ws", owner: owner) }
        await expectFailure(wrongOwner, .rejected("notHeld"))

        let manualCancel = Task { try await engine.webSocket(.init(action: .cancel), flowID: "ws") }
        let cancelling = try await writes.command(at: 3, in: self, action: "cancel")
        engine.receive([.event(state("idle")), .event(answer(cancelling))])
        try await manualCancel.value
        XCTAssertEqual(writes.count, 4)
    }

    func testWebSocketDistinguishesPreSendFailureFromAnInFlightChannelClose() async throws {
        let (engine, writes) = makeRecordingEngine()
        defer { engine.close() }
        let owner = UUID()
        let command = WebSocketCommand(action: .arm, fromClient: true)
        writes.failure.withLock { $0 = .closed }
        let notQueued = Task { try await engine.webSocket(command, flowID: "ws", owner: owner) }
        await expectFailure(notQueued, .unsent)
        writes.failure.withLock { $0 = nil }

        let queued = Task { try await engine.webSocket(command, flowID: "ws", owner: owner) }
        _ = try await writes.command(at: 1, in: self, action: "arm")
        engine.close()
        await expectFailure(queued, .closed)
        let afterClose = Task { try await engine.webSocket(command, flowID: "ws", owner: owner) }
        await expectFailure(afterClose, .unsent)
        XCTAssertEqual(writes.count, 2)
    }

    private func makeRecordingEngine() -> (EngineControl, RecordedWrites) {
        let writes = RecordedWrites()
        let engine = EngineControl(session: "here", timeout: .milliseconds(250)) { frame, done in
            writes.frames.withLock { $0.append(frame) }
            done(writes.failure.withLock { $0 })
        }
        return (engine, writes)
    }

    private func state(_ value: String, message: WebSocketEvent? = nil) -> FlowEvent {
        .init(sessionID: "here", type: .websocketControl, flowID: "ws",
              expires: message == nil ? nil : 20, state: value, webSocket: message)
    }

    private func answer(_ command: [String: Any], error: String? = nil) -> FlowEvent {
        .init(sessionID: "here", type: .answer, id: command["id"] as? String, ok: error == nil, error: error)
    }

    private func expectFailure(_ task: Task<Void, Error>, _ expected: ControlError,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await task.value
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ControlError, expected, file: file, line: line)
        }
    }

    private final class RecordedWrites: Sendable {
        let frames = Mutex<[Data]>([])
        let failure = Mutex<ControlError?>(nil)
        var count: Int { frames.withLock { $0.count } }

        @MainActor
        func command(at index: Int, in test: XCTestCase, action: String,
                     file: StaticString = #filePath, line: UInt = #line) async throws -> [String: Any] {
            await test.eventually("WebSocket \(action) command", file: file, line: line) { count > index }
            let frame = try XCTUnwrap(frames.withLock { $0.indices.contains(index) ? $0[index] : nil },
                                      file: file, line: line)
            let command = try XCTUnwrap(JSONSerialization.jsonObject(with: frame) as? [String: Any], file: file, line: line)
            let fields = try XCTUnwrap(command["webSocket"] as? [String: Any], file: file, line: line)
            XCTAssertEqual(command["type"] as? String, "websocketControl", file: file, line: line)
            XCTAssertEqual(fields["action"] as? String, action, file: file, line: line)
            return command
        }
    }
}
