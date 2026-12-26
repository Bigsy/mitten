import Foundation
import XCTest
@testable import Mitten

final class GraphQLWebSocketTests: XCTestCase {
    func testNegotiatedProtocolMustBeKnownAndUnambiguous() {
        XCTAssertEqual(GraphQLWebSocketProtocol(negotiatedHeaders: [.init("sec-websocket-protocol", " graphql-transport-ws\t")]), .transport)
        XCTAssertEqual(GraphQLWebSocketProtocol(negotiatedHeaders: [.init("Sec-WebSocket-Protocol", "graphql-ws")]), .legacy)
        XCTAssertNil(GraphQLWebSocketProtocol(negotiatedHeaders: [.init("Sec-WebSocket-Protocol", "graphql-ws, graphql-transport-ws")]))
        XCTAssertNil(GraphQLWebSocketProtocol(negotiatedHeaders: [.init("Sec-WebSocket-Protocol", "graphql-ws"), .init("SEC-WEBSOCKET-PROTOCOL", "graphql-ws")]))
        XCTAssertNil(GraphQLWebSocketProtocol(negotiatedHeaders: [.init("Sec-WebSocket-Protocol", "GRAPHQL-WS")]))
        XCTAssertNil(GraphQLWebSocketProtocol(negotiatedHeaders: []))
    }

    func testInvalidUnicodeInDocumentDoesNotNameTheSubscriptionOrBreakItsLink() throws {
        let history = try history([
            text(1, true, #"{"type":"subscribe","id":"1","payload":{"query":"subscription Track { order(id: \"\\uD800\") }"}}"#),
            text(2, false, #"{"type":"error","id":"1","payload":[]}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        let lifetime = try XCTUnwrap(index.link(for: 2)?.lifetime)
        XCTAssertNil(lifetime.operation?.name)
        XCTAssertEqual(lifetime.messages, [1, 2])
        XCTAssertEqual(lifetime.state, .failed)
    }

    func testInterleavedOperationsTerminalErrorsAndIDReuse() throws {
        let history = try history([
            start(1, id: "order", name: "TrackOrder"),
            start(2, id: "delivery", name: "TrackDelivery"),
            text(3, false, #"{"type":"next","id":"order","payload":{"data":{"state":"PACKED"}}}"#),
            text(4, false, #"{"type":"error","id":"delivery","payload":[{"message":"Unavailable"}]}"#),
            text(5, false, #"{"type":"next","id":"delivery","payload":{}}"#),
            text(6, true, #"{"type":"complete","id":"order"}"#),
            text(7, false, #"{"type":"next","id":"order","payload":{}}"#),
            text(8, false, #"{"type":"complete","id":"order"}"#),
            start(9, id: "order", name: "TrackAnotherOrder"),
            text(10, false, #"{"type":"next","id":"order","payload":{}}"#),
            text(11, false, #"{"type":"complete","id":"order"}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        let first = try XCTUnwrap(index.link(for: 3)?.lifetime)
        XCTAssertEqual(first.start, 1)
        XCTAssertEqual(first.operation?.name, "TrackOrder")
        XCTAssertEqual(index.link(for: 3)?.shortTitle, "TrackOrder")
        XCTAssertEqual(first.operation?.kind, .subscription)
        XCTAssertEqual(first.messages, [1, 3, 6])
        XCTAssertEqual(first.state, .completed)
        XCTAssertEqual(index.link(for: 4)?.lifetime?.messages, [2, 4])
        XCTAssertEqual(index.link(for: 4)?.lifetime?.state, .failed)
        XCTAssertNil(index.link(for: 5)?.lifetime)
        XCTAssertNil(index.link(for: 7)?.lifetime)
        XCTAssertNil(index.link(for: 8)?.lifetime)
        XCTAssertEqual(index.link(for: 10)?.lifetime?.start, 9)
        XCTAssertEqual(index.link(for: 10)?.lifetime?.operation?.name, "TrackAnotherOrder")
        XCTAssertEqual(index.link(for: 11)?.lifetime?.messages, [9, 10, 11])
    }

    func testLegacyStopAndServerCompletionRespectDirection() throws {
        let history = try history([
            start(1, type: "start", id: "a", name: "Track"),
            text(2, false, #"{"type":"ka"}"#),
            text(3, true, #"{"type":"complete","id":"a"}"#),
            text(4, true, #"{"type":"data","id":"a","payload":{}}"#),
            text(5, false, #"{"type":"data","id":"a","payload":{"data":null}}"#),
            text(6, true, #"{"type":"stop","id":"a"}"#),
            text(7, false, #"{"type":"data","id":"a","payload":{}}"#),
            text(8, false, #"{"type":"complete","id":"a"}"#),
            start(9, type: "start", id: "a", name: "NewTrack"),
            text(10, false, #"{"type":"error","id":"a","payload":{"message":"Unavailable"}}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .legacy)
        XCTAssertNil(index.link(for: 2))
        XCTAssertNil(index.link(for: 3))
        XCTAssertNil(index.link(for: 4))
        XCTAssertEqual(index.link(for: 5)?.lifetime?.messages, [1, 5, 6, 8])
        XCTAssertEqual(index.link(for: 8)?.lifetime?.state, .stopped)
        XCTAssertNil(index.link(for: 7)?.lifetime)
        XCTAssertEqual(index.link(for: 10)?.lifetime?.start, 9)
        XCTAssertEqual(index.link(for: 10)?.lifetime?.state, .failed)
        XCTAssertNil(try GraphQLWebSocketIndex(history: history, subprotocol: .transport).link(for: 1))
    }

    func testDuplicateActiveIDAndReuseAfterLegacyStopWithoutAcknowledgmentAreAmbiguous() throws {
        let history = try history([
            start(1, id: "a", name: "First"),
            start(2, id: "a", name: "Second"),
            text(3, false, #"{"type":"next","id":"a","payload":{}}"#),
            text(4, false, #"{"type":"complete","id":"a"}"#),
            start(5, id: "a", name: "Third"),
            text(6, false, #"{"type":"next","id":"a","payload":{}}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        XCTAssertEqual(index.link(for: 1)?.lifetime?.state, .ambiguous)
        XCTAssertEqual(index.link(for: 1)?.lifetime?.messages, [1])
        XCTAssertNil(index.link(for: 2)?.lifetime)
        XCTAssertEqual(index.link(for: 3)?.unmatchedState, .ambiguous)
        XCTAssertEqual(index.link(for: 6)?.unmatchedState, .ambiguous)
        XCTAssertNil(index.link(for: 6)?.lifetime)

        let legacy = try self.history([
            start(1, type: "start", id: "a", name: "Original"),
            text(2, true, #"{"type":"stop","id":"a"}"#),
            start(3, type: "start", id: "a", name: "Reused"),
            text(4, false, #"{"type":"complete","id":"a"}"#)
        ])
        let legacyIndex = try GraphQLWebSocketIndex(history: legacy, subprotocol: .legacy)
        XCTAssertEqual(legacyIndex.link(for: 1)?.lifetime?.messages, [1, 2])
        XCTAssertEqual(legacyIndex.link(for: 4)?.unmatchedState, .ambiguous)
        XCTAssertNil(legacyIndex.link(for: 4)?.lifetime)
    }

    func testModernReuseAfterServerCompletionAndErrorIsSafeButClientCompletionMayHaveLateResults() throws {
        let history = try history([
            start(1, id: "a", name: "Original"),
            text(2, true, #"{"type":"complete","id":"a"}"#),
            start(3, id: "a", name: "Reused"),
            text(4, false, #"{"type":"next","id":"a","payload":{}}"#),
            text(5, false, #"{"type":"complete","id":"a"}"#),
            start(6, id: "a", name: "LateReuse"),
            text(7, false, #"{"type":"next","id":"a","payload":{}}"#),
            start(8, id: "b", name: "Second"),
            text(9, false, #"{"type":"complete","id":"b"}"#),
            start(10, id: "b", name: "Third"),
            text(11, false, #"{"type":"error","id":"b","payload":[]}"#),
            start(12, id: "b", name: "Fourth"),
            text(13, false, #"{"type":"next","id":"b","payload":{}}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        XCTAssertEqual(index.link(for: 1)?.lifetime?.messages, [1, 2])
        XCTAssertEqual(index.link(for: 1)?.lifetime?.state, .completed)
        for sequence in 3...7 {
            XCTAssertNil(index.link(for: sequence)?.lifetime)
            XCTAssertEqual(index.link(for: sequence)?.unmatchedState, .ambiguous)
        }
        XCTAssertEqual(index.link(for: 9)?.lifetime?.start, 8)
        XCTAssertEqual(index.link(for: 11)?.lifetime?.start, 10)
        XCTAssertEqual(index.link(for: 13)?.lifetime?.start, 12)
    }

    func testObservedActiveIDsCannotBeRelinkedAcrossMissingFrames() throws {
        let history = try history([
            start(1, id: "a", name: "First"),
            start(3, id: "a", name: "ReuseAfterGap"),
            text(4, false, #"{"type":"next","id":"a","payload":{}}"#),
            start(5, id: "b", name: "Second"),
            text(6, false, "{"),
            start(7, id: "b", name: "ReuseAfterMalformed"),
            text(8, false, #"{"type":"next","id":"b","payload":{}}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        XCTAssertEqual(index.link(for: 1)?.lifetime?.state, .uncertain)
        XCTAssertEqual(index.link(for: 5)?.lifetime?.state, .uncertain)
        for sequence in [3, 4, 7, 8] {
            XCTAssertNil(index.link(for: sequence)?.lifetime)
            XCTAssertEqual(index.link(for: sequence)?.unmatchedState, .uncertain)
        }
    }

    func testGapTruncationAndEvictionDiscardOnlyUnsupportedLinks() throws {
        let truncated = #"{"type":"complete","id":"a"}"#
        let padded = truncated + String(repeating: " ", count: WebSocketEvent.payloadLimit - truncated.utf8.count)
        var history = try history([
            start(1, id: "a", name: "First"),
            text(2, false, #"{"type":"next","id":"a","payload":{}}"#),
            text(4, false, #"{"type":"next","id":"a","payload":{}}"#),
            start(5, id: "b", name: "Second"),
            text(6, false, padded, byteCount: WebSocketEvent.payloadLimit + 1),
            text(7, false, #"{"type":"next","id":"b","payload":{}}"#),
            start(8, id: "c", name: "Third"),
            text(9, false, #"{"type":"next","id":"c","payload":{}}"#)
        ])
        let first = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        XCTAssertEqual(first.link(for: 2)?.lifetime?.messages, [1, 2])
        XCTAssertEqual(first.link(for: 1)?.lifetime?.state, .uncertain)
        XCTAssertNil(first.link(for: 4)?.lifetime)
        XCTAssertEqual(first.link(for: 5)?.lifetime?.state, .uncertain)
        XCTAssertNil(first.link(for: 6))
        XCTAssertNil(first.link(for: 7)?.lifetime)
        XCTAssertEqual(first.link(for: 9)?.lifetime?.start, 8)
        history.discardOldest(bytesOver: 0, messagesOver: 7)
        let evicted = try GraphQLWebSocketIndex(history: history, subprotocol: .transport, previous: first)
        XCTAssertNil(evicted.link(for: 8))
        XCTAssertNil(evicted.link(for: 9)?.lifetime)
        XCTAssertNotNil(evicted.link(for: 9))
    }

    func testDirectionDroppedMessagesAndMalformedFramesCannotCreateLinks() throws {
        let history = try history([
            start(1, id: "a", name: "First"),
            text(2, true, #"{"type":"complete","id":"a"}"#, dropped: true),
            text(3, true, #"{"type":"next","id":"a","payload":{}}"#),
            text(4, false, #"{"type":"subscribe","id":"a","payload":{"query":"subscription Other { order }"}}"#),
            text(5, false, #"{"type":"next","id":"a","payload":{}}"#),
            text(6, false, #"{"type":"complete","id":"a","id":"b"}"#),
            text(7, false, #"{"type":"next","id":"a","payload":{}}"#),
            text(8, true, #"{"type":"subscribe","id":5,"payload":{"query":"subscription Wrong { order }"}}"#),
            text(9, false, #"{"type":"next","id":"5","payload":{}}"#),
            text(10, true, #"{"type":"subscribe","id":"x","payload":{"query":"broken query"}}"#),
            text(11, false, #"{"type":"error","id":"x","payload":[{"message":"Invalid query"}]}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        for sequence in [2, 3, 4, 6, 8] { XCTAssertNil(index.link(for: sequence)) }
        XCTAssertEqual(index.link(for: 5)?.lifetime?.messages, [1, 5])
        XCTAssertNil(index.link(for: 7)?.lifetime)
        XCTAssertNil(index.link(for: 9)?.lifetime)
        XCTAssertEqual(index.link(for: 11)?.lifetime?.start, 10)
        XCTAssertNil(index.link(for: 11)?.lifetime?.operation?.name)
        XCTAssertEqual(index.link(for: 11)?.lifetime?.state, .failed)
    }

    func testIDsAreExactStringBytesRatherThanCanonicallyEquivalentNames() throws {
        let history = try history([
            start(1, id: "é", name: "Composed"),
            start(2, id: "e\u{301}", name: "Decomposed"),
            text(3, false, #"{"type":"next","id":"\u00e9","payload":{}}"#),
            text(4, false, #"{"type":"next","id":"e\u0301","payload":{}}"#)
        ])
        let index = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        XCTAssertEqual(index.link(for: 3)?.lifetime?.start, 1)
        XCTAssertEqual(index.link(for: 4)?.lifetime?.start, 2)
    }

    func testCloseMarksAnUnfinishedLifetimeEndedAndASequenceGapUncertain() throws {
        var history = try history([start(1, id: "a", name: "Tracking")])
        let open = try GraphQLWebSocketIndex(history: history, subprotocol: .transport)
        XCTAssertEqual(open.link(for: 1)?.lifetime?.state, .started)
        XCTAssertTrue(history.append(.init(kind: .close, sequence: 3, timestamp: 104)))
        let incomplete = try GraphQLWebSocketIndex(history: history, subprotocol: .transport, previous: open)
        XCTAssertEqual(incomplete.link(for: 1)?.lifetime?.state, .uncertain)
        var closed = try self.history([start(1, id: "a", name: "Tracking")])
        XCTAssertTrue(closed.append(.init(kind: .close, sequence: 2, timestamp: 103)))
        XCTAssertEqual(try GraphQLWebSocketIndex(history: closed, subprotocol: .transport).link(for: 1)?.lifetime?.state, .ended)
    }

    private func history(_ events: [WebSocketEvent]) throws -> WebSocketHistory {
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 100)))
        for event in events { XCTAssertTrue(history.append(event)) }
        return history
    }

    private func start(_ sequence: Int, type: String = "subscribe", id: String, name: String) -> WebSocketEvent {
        text(sequence, true, #"{"type":"\#(type)","id":"\#(id)","payload":{"query":"subscription \#(name) { order }"}}"#)
    }

    private func text(_ sequence: Int, _ sent: Bool, _ value: String, byteCount: Int? = nil, dropped: Bool = false) -> WebSocketEvent {
        let data = Data(value.utf8)
        return .init(kind: .text, sequence: sequence, timestamp: Double(100 + sequence), fromClient: sent,
                     byteCount: byteCount ?? data.count, payload: data, dropped: dropped)
    }
}
