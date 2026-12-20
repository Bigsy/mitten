import Foundation
import Observation
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class ResponseStreamTests: XCTestCase {
    private let session = "streams"

    private func request(_ id: String) -> FlowEvent {
        FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET",
                  url: "https://parcel.test/\(id)")
    }

    private func event(_ id: String, _ bytes: Data, offset: Int = 0, format: StreamFormat = .sse,
                       session: String? = nil) -> FlowEvent {
        FlowEvent(sessionID: session ?? self.session, type: .preview, flowID: id,
                  streamWindow: .init(format: format, offset: offset, data: bytes))
    }

    func testTimingAndStreamEndSurviveTheSameWireFrameWithoutPersistingLiveWindows() throws {
        let store = FlowStore()
        store.begin(session)
        var head = request("parcel")
        head.started = 100
        let bytes = Data("data: Bristol\n\n".utf8)
        let timing = RequestTiming(requestEnd: 100.02, responseStart: 100.2, responseEnd: 100.9)
        let final = FlowEvent(sessionID: session, type: .response, flowID: head.flowID,
                              ended: 100.9, status: 200, timing: timing,
                              streamEnd: .init(format: .sse, byteCount: bytes.count + 5))
        var reader = FrameReader()
        let events = [head, event("parcel", bytes), final]
        let payload = try events.reduce(into: Data()) { data, item in
            data.append(try JSONEncoder().encode(item))
            data.append(10)
        }
        store.apply(reader.feed(payload), from: session)
        XCTAssertEqual(store.flows["parcel"]?.timing, timing)
        XCTAssertEqual(store.streamHistory(for: "parcel")?.terminalByteCount, bytes.count + 5)
        XCTAssertEqual(store.streamHistory(for: "parcel")?.data, bytes)
        let recording = store.snapshot()
        XCTAssertEqual(recording.flows.first?.timing, timing)
        let saved = String(decoding: try JSONEncoder().encode(recording), as: UTF8.self)
        XCTAssertFalse(saved.contains("streamEnd"))
        XCTAssertFalse(saved.contains("streamWindow"))
    }

    func testWindowOnlyWireFrameAndValidation() throws {
        let window = event("events", Data("data: hello\n\n".utf8))
        let encoded = try JSONEncoder().encode(window)
        var reader = FrameReader()
        guard case .event(let decoded)? = reader.feed(encoded + Data([10])).first else {
            return XCTFail("Window-only preview was not accepted")
        }
        XCTAssertEqual(decoded.streamWindow, window.streamWindow)
        XCTAssertNil(decoded.request)
        XCTAssertNil(decoded.response)

        for invalid in [
            event("events", Data()),
            event("events", Data(repeating: 0, count: StreamWindow.limit + 1)),
            event("events", Data([1]), offset: -1),
            event("events", Data([1]), offset: Int.max)
        ] { XCTAssertFalse(invalid.isValid) }
        XCTAssertFalse(FlowEvent(sessionID: session, type: .response, flowID: "events", status: 200,
                                streamWindow: window.streamWindow).isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .preview, streamWindow: window.streamWindow).isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .preview, flowID: "events").isValid)
    }

    func testSSEByteBoundariesAndFields() throws {
        let prefix = Data("\u{FEFF}: heart\r\nevent: parcel\rid: 12\nretry: 1000\r\ndata: café\r\ndata: next\n\n".utf8)
        let suffix = Data("id: bad\0id\ndata: inherited\r\rdata:\n\nid:\n\ndata: clear\n\ndata: unfinished".utf8)
        let all = prefix + suffix
        let split = try XCTUnwrap(all.firstIndex(of: 0xC3)) + 1
        var history = StreamHistory(.init(format: .sse, offset: 0, data: Data(all.prefix(split))))
        XCTAssertEqual(StreamTranscript.parse(format: .sse, data: history.data).records.map(\.kind), [.comment])
        XCTAssertTrue(history.append(.init(format: .sse, offset: split - 1, data: Data(all.dropFirst(split - 1)))))
        let parsed = StreamTranscript.parse(format: .sse, data: history.data, offset: history.offset)
        XCTAssertEqual(parsed.records.map(\.kind), [.comment, .event, .event, .event, .fields, .event])
        XCTAssertEqual(parsed.records[0].comments, ["heart"])
        XCTAssertEqual(parsed.records[1].event, "parcel")
        XCTAssertEqual(parsed.records[1].eventID, "12")
        XCTAssertEqual(parsed.records[1].retry, "1000")
        XCTAssertEqual(parsed.records[1].text, "café\nnext")
        XCTAssertEqual(parsed.records[2].event, "message")
        XCTAssertEqual(parsed.records[2].eventID, "12")
        XCTAssertEqual(parsed.records[2].text, "inherited")
        XCTAssertEqual(parsed.records[3].text, "")
        XCTAssertEqual(parsed.records[4].eventID, "")
        XCTAssertEqual(parsed.records[5].eventID, "")
        XCTAssertEqual(parsed.partialTail, "data: unfinished")
    }

    func testMissingPrefixNeverDispatchesPartialSSEOrJSON() {
        let sse = StreamTranscript.parse(format: .sse,
            data: Data("\ndata: incomplete\n\nid: next\ndata: complete\n\n".utf8), offset: 20)
        XCTAssertTrue(sse.missingPrefix)
        XCTAssertEqual(sse.records.map(\.text), ["complete"])
        XCTAssertEqual(sse.records.first?.eventID, "next")

        let json = StreamTranscript.parse(format: .ndjson,
            data: Data("true\n{\"shipment\":1}\r\n{bad}\rfalse\n42".utf8), offset: 20)
        XCTAssertEqual(json.records.map(\.kind), [.json, .invalidJSON, .json])
        XCTAssertEqual(json.records.map(\.text), ["{\"shipment\":1}", "{bad}", "false"])
        XCTAssertEqual(json.partialTail, "42")
        let malformed = StreamTranscript.parse(format: .ndjson, data: Data([0x22, 0xC3, 0x22, 10]))
        XCTAssertEqual(malformed.records.first?.kind, .invalidJSON)
        XCTAssertTrue(malformed.records.first?.invalidUTF8 == true)
    }

    func testRollingWindowStaleConflictingAndGapUpdates() {
        var history = StreamHistory(.init(format: .ndjson, offset: 0, data: Data("123\n".utf8)))
        XCTAssertFalse(history.append(.init(format: .ndjson, offset: 2, data: Data("x\n4\n".utf8))))
        XCTAssertFalse(history.append(.init(format: .sse, offset: 4, data: Data([10]))))
        XCTAssertFalse(history.append(.init(format: .ndjson, offset: 0, data: Data("123".utf8))))
        XCTAssertTrue(history.append(.init(format: .ndjson, offset: 3, data: Data("\n45\n".utf8))))
        XCTAssertEqual(history.data, Data("123\n45\n".utf8))
        XCTAssertTrue(history.append(.init(format: .ndjson, offset: 9, data: Data("lost\n6\n".utf8))))
        XCTAssertTrue(history.skippedUpdates)
        XCTAssertEqual(history.offset, 9)
        XCTAssertEqual(StreamTranscript.parse(format: .ndjson, data: history.data, offset: history.offset)
            .records.map(\.text), ["6"])

        let oldEnd = history.end
        XCTAssertTrue(history.append(.init(format: .ndjson, offset: oldEnd,
                               data: Data(repeating: 10, count: StreamWindow.limit))))
        XCTAssertEqual(history.data.count, StreamWindow.limit)
        XCTAssertEqual(history.offset, oldEnd)
        let end = history.end
        history.release()
        XCTAssertTrue(history.data.isEmpty)
        XCTAssertTrue(history.released)
        XCTAssertFalse(history.append(.init(format: .ndjson, offset: end - 1, data: Data([10]))))
        XCTAssertTrue(history.append(.init(format: .ndjson, offset: end, data: Data("7\n".utf8))))
        XCTAssertFalse(history.released)
    }

    func testStoreWindowOnlyUpdatesDoNotChangeFlowPreviewOrCapture() throws {
        let store = FlowStore()
        store.begin(session)
        store.apply([.event(request("a"))], from: session)
        store.selectedID = "a"
        let selection = store.selectionRevision
        let flow = try XCTUnwrap(store.selected)
        let bytes = Data("data: private value\n\n".utf8)
        store.apply([.event(event("a", bytes)), .event(event("unknown", bytes)),
                     .event(event("a", bytes, offset: 100, session: "other"))], from: session)
        XCTAssertEqual(store.selected, flow)
        XCTAssertEqual(store.selectionRevision, selection)
        XCTAssertTrue(store.selected?.isPending == true)
        XCTAssertNil(store.selected?.response.body)
        XCTAssertNil(store.selected?.response.streamPreview)
        XCTAssertEqual(store.streamHistory(for: "a")?.data, bytes)
        XCTAssertNil(store.streamHistory(for: "unknown"))
        XCTAssertEqual(store.mountedStream?.history.data, bytes)
        XCTAssertEqual(store.streamWindowBytes, bytes.count)
        XCTAssertEqual(store.previewBytes, 0)
        XCTAssertEqual(store.streamPreviewBytes, 0)
        let capture = try JSONEncoder().encode(store.snapshot())
        let encoded = String(decoding: capture, as: UTF8.self)
        XCTAssertFalse(encoded.contains("private value"))
        XCTAssertFalse(encoded.contains(bytes.base64EncodedString()))
        XCTAssertFalse(encoded.contains("streamWindow"))
        XCTAssertFalse(encoded.contains("streamEnd"))
        XCTAssertEqual(store.snapshot().flows.first?.response, flow.response)
        store.setFilter("body:private")
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.setFilter("")
        store.selectedID = "a"
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "a", status: 200)),
                     .event(event("a", Data("data: late\n\n".utf8), offset: bytes.count))], from: session)
        XCTAssertEqual(store.streamHistory(for: "a")?.data, bytes)
        XCTAssertEqual(store.selected?.status, 200)
        store.end()
        XCTAssertEqual(store.streamHistory(for: "a")?.data, bytes)
        store.reset()
        XCTAssertEqual(store.streamWindowBytes, 0)
        XCTAssertNil(store.streamHistory(for: "a"))
        XCTAssertNil(store.mountedStream)
    }

    func testAggregateBudgetProtectsSelectionAndEvictionCannotRecreateFlow() {
        let store = FlowStore(rowLimit: 2, streamWindowLimit: 7)
        store.begin(session)
        store.apply([.event(request("a")), .event(request("b"))], from: session)
        store.selectedID = "a"
        let bytes = Data("1234".utf8)
        store.apply([.event(event("a", bytes)), .event(event("b", bytes))], from: session)
        XCTAssertEqual(store.streamWindowBytes, 4)
        XCTAssertEqual(store.mountedStream?.history.data, bytes)
        XCTAssertTrue(store.streamHistory(for: "b")?.released == true)
        store.apply([.event(request("c")), .event(event("c", Data("q".utf8)))], from: session)
        XCTAssertNil(store.streamHistory(for: "b"))
        store.apply([.event(event("b", bytes, offset: 50))], from: session)
        XCTAssertNil(store.flows["b"])
        XCTAssertNil(store.streamHistory(for: "b"))
        store.selectedID = "c"
        XCTAssertEqual(store.mountedStream?.flowID, "c")
        XCTAssertEqual(store.mountedStream?.history.data, Data("q".utf8))
        store.end()
        store.begin("new", continuingCapture: true)
        store.apply([.event(event("a", Data("late".utf8), offset: 4, session: "new"))], from: "new")
        XCTAssertEqual(store.streamHistory(for: "a")?.data, bytes)
    }

    func testTerminalEvidenceAndVerifiedStoredTail() async throws {
        let fixture = try SpoolFixture(self)
        let spool = try fixture.spool()
        let store = FlowStore()
        store.begin(session, bodies: spool)
        store.apply([.event(request("a")), .event(request("b"))], from: session)
        store.selectedID = "a"
        let head = Data("data: initial\n\n".utf8)
        let trailing = Data(repeating: 10, count: StreamWindow.limit) + Data("data: last\n\n".utf8)
        let bytes = head + trailing
        store.apply([.event(event("a", head))], from: session)
        let terminal = StreamEnd(format: .sse, byteCount: bytes.count)
        let response = FlowEvent(sessionID: session, type: .response, flowID: "a", status: 200, streamEnd: terminal)
        XCTAssertTrue(response.isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .preview, flowID: "a", streamEnd: terminal).isValid)
        XCTAssertFalse(FlowEvent(sessionID: session, type: .response, flowID: "a", status: 200,
                                streamEnd: .init(format: .sse, byteCount: -1)).isValid)
        store.apply([.event(response), .event(event("a", trailing, offset: head.count))], from: session)
        let history = try XCTUnwrap(store.streamHistory(for: "a"))
        XCTAssertEqual(history.terminalByteCount, bytes.count)
        XCTAssertEqual(history.end, head.count)
        XCTAssertFalse(history.canReadTail(stored: nil))

        let record = try spool.keep(bytes, "a")
        store.apply([.event(.init(sessionID: session, type: .stored, bodies: [record]))], from: session)
        let body = try XCTUnwrap(store.selected?.response.stored)
        XCTAssertTrue(history.canReadTail(stored: body))
        var different = body
        different.bytes -= 1
        XCTAssertFalse(history.canReadTail(stored: different))
        different = body
        different.encoding = "gzip"
        XCTAssertFalse(history.canReadTail(stored: different))
        let request = try XCTUnwrap(store.selected.flatMap { BodyRequest(flow: $0, side: .response) })
        let readSelection = store.selectionRevision
        XCTAssertTrue(store.streamReadIsCurrent(request, presentation: session, selection: readSelection, spoolID: spool.id))
        XCTAssertFalse(store.streamReadIsCurrent(request, presentation: "other", selection: readSelection, spoolID: spool.id))
        XCTAssertFalse(store.streamReadIsCurrent(request, presentation: session, selection: readSelection, spoolID: "other"))
        let tail = try await offMain { try StreamTranscript.VerifiedTail.read(request, from: spool) }
        XCTAssertEqual(tail.offset, bytes.count - StreamWindow.limit)
        XCTAssertEqual(tail.data, Data(bytes.suffix(StreamWindow.limit)))
        XCTAssertEqual(StreamTranscript.parse(format: .sse, data: tail.data, offset: tail.offset).records.last?.text, "last")

        // Required terminal evidence also identifies a stream whose optional windows were all lost.
        store.apply([.event(.init(sessionID: session, type: .error, flowID: "b", reason: "client closed",
                                  streamEnd: .init(format: .ndjson, byteCount: 25)))], from: session)
        store.selectedID = "b"
        XCTAssertFalse(store.streamReadIsCurrent(request, presentation: session, selection: readSelection, spoolID: spool.id))
        store.selectedID = "a"
        XCTAssertFalse(store.streamReadIsCurrent(request, presentation: session, selection: readSelection, spoolID: spool.id))
        store.selectedID = "b"
        XCTAssertEqual(store.mountedStream?.history.format, .ndjson)
        XCTAssertEqual(store.mountedStream?.history.terminalByteCount, 25)
        XCTAssertTrue(store.mountedStream?.history.data.isEmpty == true)
        XCTAssertEqual(store.mountedStream?.history.end, 0)
    }

    func testStreamLayoutPublishesOnlyEligibilityAndPreservesSelectedRow() {
        let store = FlowStore()
        store.begin(session)
        store.apply([.event(request("a")), .event(request("b"))], from: session)
        store.selectedID = "a"
        XCTAssertFalse(store.mountedResponseStream)
        XCTAssertFalse(store.tableSelection?.hasResponseStream ?? true)
        let initial = Mutex(false)
        withObservationTracking {
            _ = store.mountedResponseStream
            _ = store.tableSelection
        } onChange: {
            initial.withLock { $0 = true }
        }
        let revision = store.selectionRevision
        store.apply([.event(event("b", Data("data: other\n\n".utf8)))], from: session)
        XCTAssertFalse(initial.withLock { $0 })
        let first = Data("data: first\n\n".utf8)
        store.apply([.event(event("a", first))], from: session)
        XCTAssertTrue(initial.withLock { $0 })
        XCTAssertTrue(store.mountedResponseStream)
        XCTAssertTrue(store.tableSelection?.hasResponseStream == true)

        let updates = Mutex(false)
        withObservationTracking {
            _ = store.mountedResponseStream
            _ = store.tableSelection
            _ = store.selectedMembership
        } onChange: {
            updates.withLock { $0 = true }
        }
        var offset = first.count
        for n in 1...8 {
            let bytes = Data("data: \(n)\n\n".utf8)
            store.apply([.event(event("a", bytes, offset: offset))], from: session)
            offset += bytes.count
        }
        XCTAssertFalse(updates.withLock { $0 })
        XCTAssertEqual(store.tableSelection?.id, "a")
        XCTAssertEqual(store.selectionRevision, revision)
        XCTAssertEqual(store.mountedStream?.history.end, offset)
        store.selectedID = nil
        XCTAssertTrue(updates.withLock { $0 })
        XCTAssertFalse(store.mountedResponseStream)
        XCTAssertNil(store.tableSelection)
        store.selectedID = "b"
        XCTAssertTrue(store.mountedResponseStream)
    }

    func testRollingParseKeepsOnlySafeOverlappingRecords() throws {
        let bytes = Data("id: earlier\ndata: one\n\ndata: two\n\ndata: three\n\ndata: partial".utf8)
        let history = StreamHistory(.init(format: .sse, offset: 0, data: bytes))
        let parsed = StreamTranscript.parse(format: .sse, data: bytes)
        XCTAssertEqual(parsed.records.map(\.eventID), ["earlier", "earlier", "earlier"])
        let newData = Data(bytes.dropFirst(10)) + Data(" tail\n\n".utf8)
        var current = StreamHistory(.init(format: .sse, offset: 10, data: newData))
        let provisional = try XCTUnwrap(parsed.retainedOverlap(from: history, to: current))
        XCTAssertEqual(provisional.records.map(\.text), ["two", "three"])
        XCTAssertEqual(provisional.records.map(\.eventID), [nil, nil])
        XCTAssertNil(provisional.partialTail)
        let completed = StreamTranscript.parse(format: .sse, data: newData, offset: 10)
        XCTAssertEqual(provisional.records, Array(completed.records.dropLast()))
        XCTAssertEqual(completed.records.last?.text, "partial tail")
        current.release()
        XCTAssertNil(parsed.retainedOverlap(from: history, to: current))

        let gap = StreamHistory(.init(format: .sse, offset: history.end + 10, data: Data("data: new\n\n".utf8)))
        XCTAssertNil(parsed.retainedOverlap(from: history, to: gap))
        let conflict = StreamHistory(.init(format: .sse, offset: 10, data: Data(repeating: 42, count: newData.count)))
        XCTAssertNil(parsed.retainedOverlap(from: history, to: conflict))
    }

    func testPresentationOnlyStreamModeAndFormatDetection() {
        XCTAssertEqual(StreamFormat.of(.init(headers: [Header("Content-Type", "Text/Event-Stream; charset=UTF-8")])), .sse)
        XCTAssertEqual(StreamFormat.of(.init(body: .init(kind: .text, text: "{}", mime: "application/x-ndjson"))), .ndjson)
        XCTAssertNil(StreamFormat.of(.init(headers: [Header("Content-Type", "text/event-stream; charset=ISO-8859-1")])))
        XCTAssertNil(StreamFormat.of(.init(body: .init(kind: .text, text: "{}", mime: "application/json"))))
        XCTAssertEqual(MessagePane.Tabs(mime: "", shown: nil, stored: nil, spool: false).display(.stream), .headers)
        XCTAssertEqual(MessagePane.Tabs(mime: "", shown: nil, stored: nil, spool: false, stream: true).display(.stream), .stream)
    }
}
