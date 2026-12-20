import Foundation
import XCTest
@testable import Mitten

final class WebSocketInspectorTests: XCTestCase {
    func testSearchUsesTheRetainedPayloadAndDirectionWithoutReorderingMessages() {
        let suffix = String(repeating: "parcel ", count: 40) + "Stickers"
        let sent = text(suffix, sequence: 2)
        let received = text("stickers received", sequence: 7, fromClient: false)
        let binary = WebSocketEvent(kind: .binary, sequence: 8, timestamp: 103, fromClient: false,
                                    byteCount: 4, payload: Data([0x00, 0xDE, 0xAD, 0xFF]))
        let messages = [sent, received, binary]

        XCTAssertFalse(WebSocketMessageDisplay.preview(sent).contains("Stickers"))
        XCTAssertEqual(WebSocketMessageSearch(direction: .all, query: " stickers ").matches(in: messages), [sent, received])
        XCTAssertEqual(WebSocketMessageSearch(direction: .received, query: "stickers").matches(in: messages), [received])
        XCTAssertEqual(WebSocketMessageSearch(direction: .sent, query: "").matches(in: messages), [sent])
        XCTAssertEqual(WebSocketMessageSearch(direction: .all, query: "de aD").matches(in: messages), [binary])
        XCTAssertTrue(WebSocketMessageSearch(direction: .all, query: "AD F").matches(in: messages).isEmpty)
    }

    func testSelectionOnlyResolvesWhileItsMessageRemainsVisible() {
        let sent = text("subscribe", sequence: 1)
        let received = text("subscribed", sequence: 2, fromClient: false)
        let next = text("updated", sequence: 4, fromClient: false)
        XCTAssertEqual(WebSocketMessageSearch.selected(received.id, in: [sent, received, next]), received)
        XCTAssertNil(WebSocketMessageSearch.selected(sent.id, in: [received, next]))
        XCTAssertNil(WebSocketMessageSearch.selected(received.id, in: [next]))
        XCTAssertNil(WebSocketMessageSearch.selected(nil, in: [next]))
    }

    func testEvictionSelectsFirstVisibleMessageAndFilteringPreservesRetainedSelection() throws {
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 100)))
        let cache = WebSocketSearchCache()
        for id in 1...WebSocketHistory.flowMessageLimit {
            history.append(text("parcel \(id)", sequence: id, fromClient: id.isMultiple(of: 2)))
        }
        let sent = cache.matches(in: history, direction: .sent, query: "")
        XCTAssertEqual(WebSocketMessageSearch.retainedSelection(1, in: history, visible: sent), 1)
        XCTAssertNil(WebSocketMessageSearch.selected(1, in: sent))
        history.append(text("update", sequence: 257))
        let received = cache.matches(in: history, direction: .received, query: "parcel")
        let replacement = WebSocketMessageSearch.retainedSelection(1, in: history, visible: received)
        XCTAssertEqual(replacement, 3)
        XCTAssertEqual(WebSocketMessageSearch.selected(replacement, in: received)?.canResend, true)
        XCTAssertEqual(WebSocketMessageSearch.retainedSelection(1, in: history, visible: history.messages), 2)
        XCTAssertNil(WebSocketMessageSearch.retainedSelection(1, in: history, visible: []))
        XCTAssertEqual(WebSocketMessageSearch.retainedSelection(nil, in: history, visible: received), 3)
    }

    func testCachedSearchTracksAppendsGapsEvictionAndFilterChanges() throws {
        var history = try XCTUnwrap(WebSocketHistory(opened: .init(kind: .open, sequence: 0, timestamp: 100)))
        let cache = WebSocketSearchCache()
        func found() -> [Int] {
            cache.matches(in: history, direction: .sent, query: "parcel").map(\.sequence)
        }
        XCTAssertEqual(found(), [])
        history.append(text("Parcel", sequence: 2))
        history.append(text("Parcel", sequence: 5, fromClient: false))
        XCTAssertEqual(found(), [2])
        XCTAssertEqual(found(), [2])
        let initial = history.revision
        history.append(text("parcel dispatched", sequence: 8))
        XCTAssertNotEqual(initial, history.revision)
        XCTAssertEqual(found(), [2, 8])
        let beforeEviction = history.revision
        history.discardOldest(bytesOver: 0, messagesOver: 1)
        XCTAssertNotEqual(beforeEviction, history.revision)
        XCTAssertEqual(found(), [8])
        XCTAssertEqual(cache.matches(in: history, direction: .received, query: "parcel").map(\.id), [5])
        XCTAssertTrue(cache.matches(in: history, direction: .received, query: "dispatched").isEmpty)
        XCTAssertEqual(cache.matches(in: history, direction: .all, query: ""), history.messages)
        XCTAssertEqual(found(), [8])
        history.discardOldest(bytesOver: 0, messagesOver: 2)
        XCTAssertTrue(found().isEmpty)
        history.append(text("parcel", sequence: 10))
        let live = history.revision
        XCTAssertEqual(found(), [10])
        history.end()
        XCTAssertNotEqual(live, history.revision)
        XCTAssertEqual(found(), [10])
        cache.clear()
        XCTAssertEqual(found(), [10])
    }

    func testPreviewDoesNotSplitUTF8AtByte128() {
        for symbol in ["é", "猫", "📦"] {
            for length in (129 - symbol.utf8.count)...127 {
                let prefix = String(repeating: "a", count: length)
                let event = text(prefix + symbol + "rest", sequence: 1)
                XCTAssertEqual(WebSocketMessageDisplay.preview(event), prefix + "…")
            }
            let exact = String(repeating: "a", count: 128 - symbol.utf8.count) + symbol
            XCTAssertEqual(WebSocketMessageDisplay.preview(text(exact, sequence: 2)), exact)
            XCTAssertEqual(WebSocketMessageDisplay.preview(text(exact + "x", sequence: 3)), exact + "…")
        }
        XCTAssertEqual(WebSocketMessageDisplay.preview(text("", sequence: 1)), "-")
        XCTAssertEqual(WebSocketMessageDisplay.elapsed(.infinity, since: 0), "-")
    }

    func testTruncatedScalarIsNeitherDisplayedNorSearchableAsAReplacementCharacter() {
        let limit = WebSocketEvent.payloadLimit
        let search = WebSocketMessageSearch(direction: .all, query: "\u{fffd}")
        for symbol in ["é", "猫", "📦"] {
            for cut in 1..<symbol.utf8.count {
                let prefix = String(repeating: "a", count: limit - cut)
                let data = Data((prefix + symbol).utf8)
                let event = WebSocketEvent(kind: .text, sequence: 1, timestamp: 100, fromClient: true,
                                           byteCount: data.count, payload: data.prefix(limit))
                let displayed = WebSocketMessageDisplay(event: event, binaryColumns: 0).payload
                XCTAssertEqual(displayed, FormattedPayload(string: prefix).forDisplay())
                XCTAssertTrue(search.matches(in: [event]).isEmpty)
                XCTAssertEqual(event.payloadBytes, limit)
            }
        }
        let real = text("original \u{fffd}", sequence: 2)
        XCTAssertEqual(search.matches(in: [real]), [real])
    }

    func testWholeJSONFormatsAndTextEscapesInvisibleControls() {
        let json = WebSocketMessageDisplay(event: text(#"{"event":"parcel","count":2}"#, sequence: 1), binaryColumns: 0)
        XCTAssertEqual(json.format, "JSON")
        XCTAssertTrue(json.payload.string.contains("\n  \"event\": \"parcel\""))
        XCTAssertFalse(json.payload.tokens.isEmpty)

        let controls = text("label\u{202E}\n\u{0000}printer", sequence: 2)
        let displayed = WebSocketMessageDisplay(event: controls, binaryColumns: 0)
        XCTAssertEqual(displayed.format, "Text")
        XCTAssertEqual(displayed.payload.string, "label\\u202E\n\\u0000printer")
        XCTAssertEqual(WebSocketMessageDisplay.preview(controls), "label\\u202E\\u000A\\u0000printer")
    }

    func testTruncatedJSONStaysTextAndBinaryShowsOffsetsBytesAndASCII() {
        let prefix = "{}" + String(repeating: " ", count: WebSocketEvent.payloadLimit - 2)
        let truncated = text(prefix, sequence: 1, byteCount: WebSocketEvent.payloadLimit + 1)
        XCTAssertEqual(WebSocketMessageDisplay(event: truncated, binaryColumns: 0).format, "Text")
        XCTAssertEqual(WebSocketMessageDisplay.flags(truncated), ["Truncated"])

        let binary = WebSocketEvent(kind: .binary, sequence: 2, timestamp: 103, fromClient: false,
                                    byteCount: 5, payload: Data([0, 0x41, 0x7F, 0xFF, 0x42]), dropped: true)
        let dump = WebSocketMessageDisplay(event: binary, binaryColumns: 4)
        XCTAssertEqual(dump.format, "Hex")
        XCTAssertEqual(dump.payload.string, "0000  00 41 7F FF  .A..\n0004  42           B")
        XCTAssertEqual(WebSocketMessageDisplay.flags(binary), ["Dropped"])
    }

    private func text(_ value: String, sequence: Int, fromClient: Bool = true, byteCount: Int? = nil) -> WebSocketEvent {
        let data = Data(value.utf8)
        return WebSocketEvent(kind: .text, sequence: sequence, timestamp: 100 + Double(sequence), fromClient: fromClient,
                              byteCount: byteCount ?? data.count, payload: data)
    }
}
