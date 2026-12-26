import Darwin
import Foundation
import XCTest
@testable import Mitten

/// A read that waits until the test lets it go, and records whether its task was cancelled by then.
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var cancelled = false

    func wait() async {
        if !opened { await withCheckedContinuation { waiters.append($0) } }
        cancelled = Task.isCancelled
    }

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

@MainActor
final class BodyLoaderTests: XCTestCase {
    private var fixture: SpoolFixture!
    private let session = "loader-session"

    override func setUpWithError() throws {
        fixture = try SpoolFixture(self)
    }

    func testStoredJSONLinesUseTheSameMediaTypesAsLiveStreams() throws {
        let text = "{\"id\":1}\n"
        let bytes = Data(text.utf8)
        for mime in ["application/x-ndjson", "application/ndjson", "application/jsonl"] {
            let message = MessageSnapshot(headers: [Header("Content-Type", mime + "; charset=utf-8")],
                                          body: .init(kind: .binary, mime: mime),
                                          stored: .init(bytes: bytes.count, complete: true))
            XCTAssertEqual(StreamFormat.of(message), .ndjson)
            let request = try XCTUnwrap(BodyRequest(flowID: "stream", side: .response, message: message))
            XCTAssertEqual(try BodyLoader.load(request, source: WireBytes(bytes)).searchText, text, mime)
        }
    }

    private func message(_ record: StoredRecord, preview: BodyPreview, type: String = "application/json") -> MessageSnapshot {
        var headers = [Header("Content-Type", type)]
        if let encoding = record.encoding { headers.append(Header("Content-Encoding", encoding)) }
        return MessageSnapshot(headers: headers, body: preview, stored: record.body)
    }

    private func loaded(_ pane: BodyPane, file: StaticString = #filePath, line: UInt = #line) -> BodyText? {
        guard case .loaded(let text) = pane.state else {
            XCTFail("Expected a loaded body, found \(pane.state)", file: file, line: line)
            return nil
        }
        return text
    }

    private func gated() -> (BodyPane, [String: Gate]) {
        let gates = ["flow-a": Gate(), "flow-b": Gate(), "flow-c": Gate()]
        let pane = BodyPane { request, spool in
            await gates[request.flowID]!.wait()
            try Task.checkCancellation()
            return try await BodyLoader.loadDetached(request, spool)
        }
        return (pane, gates)
    }

    private func waitWhileLoading(_ pane: BodyPane) async {
        await eventually("the body to load", timeout: .seconds(2)) { pane.state != .loading }
    }

    // MARK: The inspector's reads

    func testAnUnavailablePreviewDecodesFromTheSpool() async throws {
        let spool = try fixture.spool()
        let plain = try CodingCorpus.plain, wire = try CodingCorpus.data("br")
        let record = try spool.keep(wire, "flow-a", encoding: "br")
        let snapshot = message(record, preview: BodyPreview(kind: .unavailable, mime: "application/json", byteCount: wire.count))
        let request = try XCTUnwrap(BodyPane.request(flowID: "flow-a", side: .response, message: snapshot, showingBody: true))
        let pane = BodyPane()
        pane.show(request, in: spool)
        XCTAssertEqual(pane.state, .loading)
        await pane.settle()
        let text = try XCTUnwrap(loaded(pane))
        XCTAssertEqual(text.text?.utf8.count, plain.count)
        XCTAssertTrue(text.isWhole)
        XCTAssertNil(text.label)
        XCTAssertEqual(text.text.map { Data($0.utf8) }, plain)
        // Whole JSON is formatted, past the old 128 KiB limit.
        let formatted = FormattedPayload.format(text: text.text!, whole: text.isWhole, raw: false)
        XCTAssertTrue(formatted.string.hasPrefix("[\n  {\n    \"id\": 0,"))
    }

    func testSpoolReadRejectsWireLengthDifferentFromItsRecord() async throws {
        let spool = try fixture.spool()
        let record = try spool.keep(Data("a different body".utf8), "flow-a")
        var stored = record.body
        stored.bytes -= 1
        let request = BodyRequest(flowID: record.flowID, side: record.side, stored: stored, contentType: "text/plain")
        do {
            _ = try await BodyLoader.loadDetached(request, spool)
            XCTFail("Expected a damaged body error")
        } catch let problem as BodyLoader.Problem {
            XCTAssertEqual(problem, .damaged)
        }
    }

    func testEDNLoadsLiteralTextAndRetainsUndecodableBytes() async throws {
        let spool = try fixture.spool()
        let type = "Application/EDN; Charset=\"UTF-8\""
        let source = "[ \"café ☕\",  \"two\" ]\n"
        let wire = Data(source.utf8)
        let textRecord = try spool.keep(wire, "edn-text", side: .request)
        let snapshot = message(textRecord, preview: .init(kind: .unavailable), type: type)
        let request = try XCTUnwrap(BodyPane.request(flowID: textRecord.flowID, side: .request, message: snapshot, showingBody: true))
        let text = try await BodyLoader.loadDetached(request, spool)
        XCTAssertTrue(text.isWhole)
        let displayed = FormattedPayload.format(text: try XCTUnwrap(text.text), whole: text.isWhole, raw: false,
                                                mime: request.mediaType.mime)
        XCTAssertEqual(displayed.string, source)
        XCTAssertTrue(displayed.tokens.isEmpty)

        let invalid = Data([0xff, 0x0a])
        let binaryRecord = try spool.keep(invalid, "edn-binary", side: .request)
        let binary = message(binaryRecord, preview: .init(kind: .binary), type: type)
        let binaryRequest = try XCTUnwrap(BodyPane.request(flowID: binaryRecord.flowID, side: .request,
                                                          message: binary, showingBody: true))
        let binaryText = try await BodyLoader.loadDetached(binaryRequest, spool)
        XCTAssertEqual(binaryText.content, .binary)
        let tabs = MessagePane.Tabs(mime: binaryRequest.mediaType.mime, shown: binary.body, stored: binary.stored, spool: true)
        XCTAssertEqual(tabs.display(.hex), .hex)
        let path = fixture.base.appendingPathComponent("invalid.edn")
        _ = try await Task.detached { try BodySaver.save(binaryRequest, from: spool, as: .asCaptured, to: path) }.value
        XCTAssertEqual(try Data(contentsOf: path), invalid)
    }

    func testThePaneReadsOnlyWhatItsBodyViewNeeds() throws {
        let record = StoredRecord(flowID: "flow-a", side: .response, bytes: 200_000, complete: true, encoding: "gzip")
        let truncated = BodyPreview(kind: .text, text: "[1,", truncated: true)
        XCTAssertNotNil(BodyPane.request(flowID: "flow-a", side: .response, message: message(record, preview: truncated), showingBody: true))
        // Not while Headers shows, not when the preview is already the whole body, not without a body on disk.
        XCTAssertNil(BodyPane.request(flowID: "flow-a", side: .response, message: message(record, preview: truncated), showingBody: false))
        XCTAssertNil(BodyPane.request(flowID: "flow-a", side: .response,
                                      message: message(record, preview: BodyPreview(kind: .text, text: "[1]")), showingBody: true))
        var released = message(record, preview: truncated)
        released.stored?.released = true
        XCTAssertNil(BodyPane.request(flowID: "flow-a", side: .response, message: released, showingBody: true))
        XCTAssertNil(BodyPane.request(flowID: "flow-a", side: .response, message: MessageSnapshot(body: truncated), showingBody: true))
        // A binary preview, an unavailable one and a kept prefix all read the complete body.
        for preview in [BodyPreview(kind: .binary, byteCount: 9), BodyPreview(kind: .unavailable)] {
            XCTAssertNotNil(BodyPane.request(flowID: "flow-a", side: .response, message: message(record, preview: preview), showingBody: true))
        }
    }

    func testALateStoredRecordStartsTheLoad() async throws {
        let spool = try fixture.spool()
        let store = FlowStore()
        store.begin(session, bodies: spool)
        let plain = try CodingCorpus.plain, wire = try CodingCorpus.data("gzip")
        let id = "late-1"
        store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "https://api.test/list", started: 1)),
                      .event(FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: 200,
                                       response: MessageSnapshot(headers: [Header("Content-Type", "application/json"),
                                                                           Header("Content-Encoding", "gzip")],
                                                                 body: BodyPreview(kind: .text, text: String(decoding: plain.prefix(65_536), as: UTF8.self),
                                                                                   truncated: true, mime: "application/json"))))],
                    from: session)
        store.selectedID = id
        let pane = BodyPane()
        // The view recomputes its request on every change of the selected flow.
        func update() { pane.show(BodyPane.request(flowID: id, side: .response, message: store.selected!.response, showingBody: true), in: spool) }
        update()
        XCTAssertEqual(pane.state, .idle)
        let record = try spool.keep(wire, id, encoding: "gzip")
        store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: [record]))], from: session)
        update()
        XCTAssertEqual(pane.state, .loading)
        await pane.settle()
        XCTAssertEqual(try XCTUnwrap(loaded(pane)).text.map { Data($0.utf8) }, plain)
        // Nothing changed: the same request does not read again.
        let opens = spool.openCount
        update()
        XCTAssertEqual(spool.openCount, opens)
    }

    func testASelectionChangeDuringAReadIsCancelledAndShowsNoStaleText() async throws {
        let spool = try fixture.spool()
        let a = try spool.keep(Data(#"{"flow":"a"}"#.utf8), "flow-a")
        let b = try spool.keep(Data(#"{"flow":"b"}"#.utf8), "flow-b")
        let (pane, gates) = gated()
        pane.show(BodyRequest(flowID: "flow-a", side: .response, stored: a.body, contentType: "application/json"), in: spool)
        XCTAssertEqual(pane.state, .loading)
        pane.show(BodyRequest(flowID: "flow-b", side: .response, stored: b.body, contentType: "application/json"), in: spool)
        await gates["flow-a"]!.open()
        // A's read finished after B was selected: it saw its cancellation and its text never showed.
        await eventually("A's read to see its cancellation") { await gates["flow-a"]!.cancelled }
        XCTAssertEqual(pane.state, .loading)
        await gates["flow-b"]!.open()
        await waitWhileLoading(pane)
        XCTAssertEqual(try XCTUnwrap(loaded(pane)).text, #"{"flow":"b"}"#)
        // Leaving the Body view cancels too.
        let c = try spool.keep(Data(#"{"flow":"c"}"#.utf8), "flow-c")
        pane.show(BodyRequest(flowID: "flow-c", side: .response, stored: c.body), in: spool)
        pane.show(nil, in: spool)
        await gates["flow-c"]!.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(pane.state, .idle)
    }

    func testABodyReleasedDuringAReadIsCancelledAndShowsNoStaleText() async throws {
        let spool = try fixture.spool()
        let store = FlowStore(storedLimit: 100_000)
        store.begin(session, bodies: spool)
        let id = "flow-a"
        store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "https://api.test/a", started: 1)),
                      .event(FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: 200,
                                       response: MessageSnapshot(body: BodyPreview(kind: .binary, byteCount: 150_000))))],
                    from: session)
        store.selectedID = id
        let record = try spool.keep(Data(repeating: 65, count: 150_000), id)
        let (pane, gates) = gated()
        // The read starts from the record, then the store applies it over its limit and releases the body.
        pane.show(BodyRequest(flowID: id, side: .response, stored: record.body), in: spool)
        store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: [record]))], from: session)
        XCTAssertEqual(store.selected?.response.stored?.released, true)
        pane.show(BodyPane.request(flowID: id, side: .response, message: store.selected!.response, showingBody: true), in: spool)
        await gates[id]!.open()
        await eventually("the read to see its cancellation") { await gates[id]!.cancelled }
        XCTAssertEqual(pane.state, .idle)
        spool.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.directory.appendingPathComponent(record.name).path))
    }

    func testTextOverFourMiBShowsItsFirstFourMiBAndTheWholeSize() async throws {
        let spool = try fixture.spool()
        let large = try CodingCorpus.data("large"), gzip = try CodingCorpus.data("large-gzip")
        XCTAssertGreaterThan(large.count, BodyLoader.textLimit)
        for (id, wire, encoding) in [("plain-1", large, nil), ("gzip-1", gzip, "gzip" as String?)] {
            let record = try spool.keep(wire, id, encoding: encoding)
            let pane = BodyPane()
            pane.show(BodyRequest(flowID: id, side: .response, stored: record.body, contentType: "application/json; charset=utf-8"), in: spool)
            await pane.settle()
            let text = try XCTUnwrap(loaded(pane))
            XCTAssertEqual(text.shown, BodyLoader.textLimit, id)
            XCTAssertEqual(text.total, large.count, id)
            XCTAssertFalse(text.isWhole, id)
            XCTAssertEqual(text.label, "Showing the first 4 MiB of \(BodyText.size(large.count))", id)
            let shown = Data(try XCTUnwrap(text.text).utf8)
            XCTAssertTrue(large.starts(with: shown), id)
            XCTAssertGreaterThan(shown.count, BodyLoader.textLimit - 4, id)
            // Not whole, so plain text: JSON is not formatted.
            XCTAssertFalse(FormattedPayload.format(text: text.text!, whole: text.isWhole, raw: false).string.hasPrefix("[\n"))
        }
        // Past the counting limit, the size is "more than".
        let bomb = try CodingCorpus.data("bomb-gzip")
        let counted = try BodyLoader.load(BodyRequest(flowID: "bomb", side: .response, stored: StoredBody(bytes: bomb.count, complete: true, encoding: "gzip"),
                                                      contentType: "application/octet-stream"),
                                          source: WireBytes(bomb), measureLimit: 8 << 20)
        XCTAssertEqual(counted.label, "Showing the first 4 MiB of more than 8 MiB")
        XCTAssertEqual(counted.content, .binary)
    }

    func testJSONFieldSearchWaitsForWholeTextAndRejectsParseablePrefixes() {
        let json = #"{"quantity":1}"#
        let complete = BodyText(content: .text(json), shown: json.utf8.count, total: json.utf8.count)
        var preview = MessageSnapshot(body: .init(kind: .text, text: json, truncated: true))
        XCTAssertNotNil(JSONFormatter.format(json))
        XCTAssertEqual(JSONFieldAvailability.resolve(message: .init(), arriving: false, reading: false, state: .idle), .unavailable)
        XCTAssertEqual(JSONFieldAvailability.resolve(message: .init(harBody: .empty), arriving: false, reading: false, state: .idle), .empty)
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: true, reading: false, state: .idle), .arriving)
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: false, reading: false, state: .idle), .incomplete)
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: false, reading: true, state: .idle), .reading)
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: false, reading: true, state: .loading), .reading)
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: false, reading: true, state: .loaded(complete)), .whole)

        var prefix = complete
        prefix.complete = false
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: false, reading: true, state: .loaded(prefix)), .incomplete)
        var oversized = complete
        oversized.shown = BodyLoader.textLimit
        oversized.total = BodyLoader.textLimit + 1
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: false, reading: true, state: .loaded(oversized)), .limit)

        preview.harBody = .text
        preview.body?.truncated = false
        XCTAssertEqual(JSONFieldAvailability.resolve(message: preview, arriving: false, reading: false, state: .idle), .whole)
        var changed = preview
        changed.headers = [.init("X-Status", "unrelated")]
        XCTAssertTrue(JSONFieldAvailability.sameRepresentation(preview, changed))
        changed.stored = .init(bytes: json.utf8.count, complete: true, released: true)
        XCTAssertFalse(JSONFieldAvailability.sameRepresentation(preview, changed))
        XCTAssertEqual(JSONFieldAvailability.resolve(message: changed, arriving: false, reading: false, state: .idle), .unavailable)
        preview.body?.text = "{\"é\":1}"
        changed = preview
        changed.body?.text = "{\"e\u{301}\":1}"
        XCTAssertFalse(JSONFieldAvailability.sameRepresentation(preview, changed))
        let stream = MessageSnapshot(streamPreview: preview.body)
        XCTAssertEqual(JSONFieldAvailability.resolve(message: stream, arriving: false, reading: false, state: .idle), .incomplete)
    }

    func testDeclaredCharsetsAndBinaryBodies() throws {
        let latin = Data("caf\u{e9} cr\u{e8}me".data(using: .isoLatin1)!)
        let request = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: latin.count, complete: true),
                                  contentType: "text/plain; charset=\"ISO-8859-1\"")
        XCTAssertEqual(try BodyLoader.load(request, source: WireBytes(latin)).text, "caf\u{e9} cr\u{e8}me")
        let unknown = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 3, complete: true), contentType: "text/plain; charset=x-mitten")
        let refused = try BodyLoader.load(unknown, source: WireBytes(Data("abc".utf8)))
        XCTAssertEqual(refused.content, .binary)
        XCTAssertEqual(refused.charsetProblem, "Not shown as text: unsupported charset x-mitten")
        // Without a media type, control bytes mean binary; invalid UTF-8 is binary whatever the type says.
        let bare = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 4, complete: true))
        XCTAssertEqual(try BodyLoader.load(bare, source: WireBytes(Data([0x89, 0x50, 0x4E, 0x47]))).content, .binary)
        XCTAssertEqual(try BodyLoader.load(bare, source: WireBytes(Data([0x41, 0x00, 0x42]))).content, .binary)
        XCTAssertEqual(try BodyLoader.load(request, source: WireBytes(Data([0xFF, 0xFE, 0x41]))).text, "\u{ff}\u{fe}A")
        let json = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 3, complete: true), contentType: "application/json")
        XCTAssertEqual(try BodyLoader.load(json, source: WireBytes(Data([0x22, 0xC3, 0x22]))).content, .binary)
        // A multi-byte character cut at the 4 MiB boundary is dropped, not shown broken.
        let snowmen = Data(String(repeating: "\u{2603}", count: 2_000_000).utf8)
        let cut = try BodyLoader.load(BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: snowmen.count, complete: true),
                                                  contentType: "text/plain"), source: WireBytes(snowmen))
        XCTAssertEqual(cut.text?.unicodeScalars.count, BodyLoader.textLimit / 3)
    }

    func testAKeptPrefixIsNeverTreatedAsWhole() throws {
        let cut = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 4, complete: false, reason: .interrupted),
                              contentType: "text/plain")
        let caf = try BodyLoader.load(cut, source: WireBytes(Data([0x63, 0x61, 0x66, 0xC3])))
        XCTAssertEqual(caf.text, "caf")
        XCTAssertFalse(caf.isWhole)
        let json = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 3, complete: false, reason: .bodyLimit),
                               contentType: "application/json")
        let small = try BodyLoader.load(json, source: WireBytes(Data("[1]".utf8)))
        XCTAssertEqual(small.text, "[1]")
        XCTAssertFalse(small.isWhole)
        // A coded prefix that happens to end on a stream boundary is still a prefix.
        let member = PreviewFixture.gzip(Data("[1]".utf8))
        let coded = BodyRequest(flowID: "flow", side: .response,
                                stored: StoredBody(bytes: member.count, complete: false, reason: .interrupted, encoding: "gzip"),
                                contentType: "application/json")
        XCTAssertFalse(try BodyLoader.load(coded, source: WireBytes(member)).isWhole)
    }

    func testQuotedParametersAndWholeCodeUnits() throws {
        let quoted = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 2, complete: true),
                                 contentType: #"text/plain; charset=utf-8; name="part; charset=iso-8859-1""#)
        XCTAssertEqual(quoted.mediaType.charset, "utf-8")
        XCTAssertEqual(try BodyLoader.load(quoted, source: WireBytes(Data("é".utf8))).text, "é")
        XCTAssertEqual(BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: 1, complete: true),
                                   contentType: #"text/plain; charset="UTF-16LE""#).mediaType.charset, "utf-16le")
        let odd = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 3, complete: true),
                              contentType: "text/plain; charset=utf-16le")
        XCTAssertEqual(try BodyLoader.load(odd, source: WireBytes(Data([0x41, 0x00, 0x42]))).content, .binary)
        let even = BodyRequest(flowID: "flow", side: .response, stored: StoredBody(bytes: 4, complete: true),
                               contentType: "text/plain; charset=utf-16le")
        XCTAssertEqual(try BodyLoader.load(even, source: WireBytes(Data([0x41, 0x00, 0x42, 0x00]))).text, "AB")
    }

    func testAMissingOrDamagedFileIsReportedWithoutText() async throws {
        let spool = try fixture.spool()
        let record = try spool.keep(Data(repeating: 66, count: 100_000), "flow-a")
        let path = spool.directory.appendingPathComponent(record.name)
        var bytes = try Data(contentsOf: path)
        bytes[bytes.count - 5] ^= 0xFF
        try bytes.write(to: path)
        let pane = BodyPane()
        pane.show(BodyRequest(flowID: "flow-a", side: .response, stored: record.body), in: spool)
        await pane.settle()
        XCTAssertEqual(pane.state, .failed("The complete body on disk is damaged and was not shown"))
        try FileManager.default.removeItem(at: path)
        pane.show(BodyRequest(flowID: "flow-a", side: .response, stored: record.body, contentType: "text/plain"), in: spool)
        await pane.settle()
        XCTAssertEqual(pane.state, .failed("The complete body is no longer on disk"))
    }

    // MARK: Previews of streamed bodies

    private func preview(_ id: String, request: BodyPreview? = nil, response: BodyPreview? = nil) -> EventFrame {
        var event = FlowEvent(sessionID: session, type: .preview, flowID: id)
        event.request = request.map { MessageSnapshot(headers: [Header("X-Ignored", "1")], body: $0) }
        event.response = response.map { MessageSnapshot(headers: [Header("X-Ignored", "1")], body: $0) }
        return .event(event)
    }

    func testAPreviewKeepsAPendingResponsePendingAndStaysApartFromTheBody() throws {
        let store = FlowStore()
        store.begin(session)
        let id = "stream-1"
        store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "https://api.test/feed", started: 1)),
                     preview(id, response: BodyPreview(kind: .text, text: #"[{"id":1},"#, mime: "application/json", replayUTF8: true,
                                                       contentType: "application/json; charset=utf-8"))],
                    from: session)
        var flow = try XCTUnwrap(store.flows[id])
        XCTAssertTrue(flow.isPending)
        XCTAssertNil(flow.status)
        XCTAssertNil(flow.response.headers)
        XCTAssertNil(flow.response.body)
        XCTAssertEqual(flow.response.streamPreview?.text, #"[{"id":1},"#)
        XCTAssertEqual(flow.response.streamPreview?.truncated, true)
        XCTAssertNil(flow.response.streamPreview?.replayUTF8)
        XCTAssertEqual(store.visibleRows.first?.status, "…")
        XCTAssertEqual(store.streamPreviewBytes, 10)
        XCTAssertEqual(store.previewBytes, 0)
        // A later preview grows it; one that cannot be decoded does not replace it.
        store.apply([preview(id, response: BodyPreview(kind: .text, text: #"[{"id":1},{"id":2},"#)),
                      preview(id, response: BodyPreview(kind: .unavailable))], from: session)
        XCTAssertEqual(store.flows[id]?.response.streamPreview?.text, #"[{"id":1},{"id":2},"#)
        // The final event of a streamed body says unavailable: the body says so, as before; the preview stays.
        store.apply([.event(FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: 200,
                                      response: MessageSnapshot(headers: [Header("Content-Type", "application/json")],
                                                                body: BodyPreview(kind: .unavailable, mime: "application/json", byteCount: 900_000))))],
                    from: session)
        flow = try XCTUnwrap(store.flows[id])
        XCTAssertEqual(flow.status, 200)
        XCTAssertEqual(flow.response.body, BodyPreview(kind: .unavailable, mime: "application/json", byteCount: 900_000))
        XCTAssertEqual(flow.response.streamPreview?.text, #"[{"id":1},{"id":2},"#)
        XCTAssertNotNil(flow.replayUnavailable)
        // A preview after the response, or for a flow Mitten does not know, changes nothing.
        store.apply([preview(id, response: BodyPreview(kind: .text, text: "late")),
                     preview("unknown", response: BodyPreview(kind: .text, text: "x"))], from: session)
        XCTAssertEqual(store.flows[id]?.response.streamPreview?.text, #"[{"id":1},{"id":2},"#)
        XCTAssertNil(store.flows["unknown"])
        XCTAssertEqual(store.order, [id])
        // Version 1 captures leave these previews out.
        XCTAssertNil(store.snapshot().flows.first?.response.streamPreview)
    }

    func testStreamPreviewsLeaveHARExportAsItWas() throws {
        func export(previews: Bool, redacted: Bool) throws -> NSArray {
            let store = FlowStore()
            store.begin(session)
            var frames: [EventFrame] = [.event(FlowEvent(sessionID: session, type: .request, flowID: "a", method: "POST", url: "https://api.test/up",
                                                         started: 1, request: MessageSnapshot(headers: [Header("Content-Type", "text/plain")])))]
            if previews {
                frames.append(preview("a", request: BodyPreview(kind: .text, text: "upload start", mime: "text/plain")))
                frames.append(preview("a", response: BodyPreview(kind: .text, text: "secret prefix", mime: "text/plain")))
            }
            frames.append(.event(FlowEvent(sessionID: session, type: .request, flowID: "a",
                                           request: MessageSnapshot(body: BodyPreview(kind: .unavailable, mime: "text/plain", byteCount: 90_000)))))
            frames.append(.event(FlowEvent(sessionID: session, type: .response, flowID: "a", ended: 2, status: 200,
                                           response: MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                                                     body: BodyPreview(kind: .unavailable, mime: "text/plain", byteCount: 100_000)))))
            store.apply(frames, from: session)
            let url = fixture.base.appendingPathComponent("\(UUID().uuidString).har")
            try HARExport(flows: store.order.compactMap { store.flows[$0] }, redacted: redacted).write(to: url)
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            return try XCTUnwrap((root["log"] as? [String: Any])?["entries"] as? NSArray)
        }
        for redacted in [true, false] {
            XCTAssertEqual(try export(previews: true, redacted: redacted), try export(previews: false, redacted: redacted))
        }
    }

    func testStreamPreviewsHaveTheirOwnBudget() {
        let store = FlowStore(streamPreviewLimit: 100_000)
        store.begin(session)
        for index in 0..<3 {
            store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: "s\(index)", method: "GET", url: "https://api.test/\(index)",
                                          started: Double(index)))], from: session)
        }
        store.selectedID = "s0"
        for index in 0..<3 {
            store.apply([preview("s\(index)", response: BodyPreview(kind: .text, text: String(repeating: "x", count: 40_000)))], from: session)
        }
        // The oldest unselected goes; the selection keeps its preview.
        XCTAssertNotNil(store.flows["s0"]?.response.streamPreview)
        XCTAssertNil(store.flows["s1"]?.response.streamPreview)
        XCTAssertNotNil(store.flows["s2"]?.response.streamPreview)
        XCTAssertEqual(store.streamPreviewBytes, 80_000)
        XCTAssertEqual(store.previewBytes, 0)
    }

    func testAnUploadKeepsItsPreviewAfterAnEarlyResponse() {
        let store = FlowStore()
        store.begin(session)
        var response = FlowEvent(sessionID: session, type: .response, flowID: "a", status: 200,
                                 response: MessageSnapshot(body: BodyPreview(kind: .text, text: "x"), streamPreview: BodyPreview(kind: .text, text: "forged")))
        response.method = "GET"
        store.apply([.event(response)], from: session)
        // Only a preview event sets one.
        XCTAssertNil(store.flows["a"]?.response.streamPreview)
        store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: "b", method: "POST", url: "https://api.test/u", started: 1)),
                     preview("b", request: BodyPreview(kind: .text, text: "upload")),
                     .event(FlowEvent(sessionID: session, type: .response, flowID: "b", ended: 2, status: 413,
                                      response: MessageSnapshot(body: BodyPreview(kind: .empty)))),
                     preview("b", request: BodyPreview(kind: .text, text: "upload, still going"))],
                    from: session)
        XCTAssertEqual(store.flows["b"]?.request.streamPreview?.text, "upload, still going")
        XCTAssertNil(store.flows["b"]?.response.streamPreview)
        // Its request event ends it.
        store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: "b",
                                      request: MessageSnapshot(body: BodyPreview(kind: .unavailable)))),
                     preview("b", request: BodyPreview(kind: .text, text: "late"))], from: session)
        XCTAssertEqual(store.flows["b"]?.request.streamPreview?.text, "upload, still going")
        XCTAssertEqual(store.flows["b"]?.request.body?.kind, .unavailable)
    }

    func testPreviewFramesAreValidatedLikeOtherEvents() {
        var reader = FrameReader()
        let lines: [String] = [
            #"{"v":1,"type":"preview","sessionID":"s","flowID":"f","response":{"body":{"kind":"text","text":"abc","truncated":true}}}"#,
            #"{"v":1,"type":"preview","sessionID":"s","flowID":"f"}"#,
            #"{"v":1,"type":"preview","sessionID":"s","response":{"body":{"kind":"text","text":"abc"}}}"#,
            #"{"v":1,"type":"preview","sessionID":"s","flowID":"f","request":{"body":{"kind":"empty"}}}"#,
            #"{"v":1,"type":"preview","sessionID":"s","flowID":"f","request":{"body":{"kind":"released"}}}"#,
        ]
        let frames = reader.feed(Data(lines.map { $0 + "\n" }.joined().utf8))
        XCTAssertEqual(frames.count, 5)
        guard case .event(let event) = frames[0] else { return XCTFail("A preview with a body is valid") }
        XCTAssertEqual(event.type, FlowEvent.Kind.preview)
        XCTAssertEqual(event.response?.body?.text, "abc")
        for frame in frames.dropFirst() {
            guard case .invalid = frame else { return XCTFail("A preview needs a flow and a body that is text, binary or unavailable") }
        }
    }

    func testAFailedTransferStillShowsItsKeptPrefixInItsDeclaredCharset() async throws {
        let spool = try fixture.spool()
        let store = FlowStore()
        store.begin(session, bodies: spool)
        let id = "flow-a"
        let kept = Data("caf\u{e9} ".data(using: .isoLatin1)!) + Data(repeating: 65, count: 100_000)
        store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "https://api.test/a", started: 1)),
                     preview(id, response: BodyPreview(kind: .text, text: "caf\u{e9} AAAA", mime: "text/plain",
                                                       contentType: "text/plain; charset=ISO-8859-1")),
                     .event(FlowEvent(sessionID: session, type: .error, flowID: id, ended: 2, reason: "Client disconnected"))],
                    from: session)
        store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: [try spool.keep(kept, id, complete: false, reason: .interrupted)]))],
                    from: session)
        let message = try XCTUnwrap(store.flows[id]).response
        let request = try XCTUnwrap(BodyPane.request(flowID: id, side: .response, message: message, showingBody: true))
        XCTAssertEqual(request.mediaType.charset, "iso-8859-1")
        let pane = BodyPane()
        pane.show(request, in: spool)
        await pane.settle()
        let text = try XCTUnwrap(loaded(pane))
        XCTAssertTrue(text.text?.hasPrefix("caf\u{e9} AAAA") == true)
        XCTAssertFalse(text.isWhole)
    }

    // MARK: Charsets, Save Body access and preview limits

    func testAnInterruptedBodyKeepsItsCharsetWithoutAPreview() async throws {
        let spool = try fixture.spool()
        for evicted in [false, true] {
            let store = FlowStore(streamPreviewLimit: evicted ? 4 : 4 * 1024 * 1024)
            store.begin(session, bodies: spool)
            let id = "latin-\(evicted)"
            let kept = Data("caf\u{e9} cr\u{e8}me ".data(using: .isoLatin1)!) + Data(repeating: 65, count: 70_000)
            var frames: [EventFrame] = [.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "https://api.test/l", started: 1))]
            if evicted { frames.append(preview(id, response: BodyPreview(kind: .text, text: "caf\u{e9}", contentType: "text/plain; charset=ISO-8859-1"))) }
            frames.append(.event(FlowEvent(sessionID: session, type: .error, flowID: id, ended: 2, reason: "Client disconnected")))
            store.apply(frames, from: session)
            var record = StoredRecord(flowID: id, side: .response, bytes: kept.count, complete: false, reason: .interrupted)
            record.contentType = "text/plain; charset=ISO-8859-1"
            XCTAssertTrue(record.isValid)
            XCTAssertEqual(try spool.write(record.name, contents: kept), record.diskBytes)
            store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: [record]))], from: session)
            let message = try XCTUnwrap(store.flows[id]).response
            XCTAssertNil(message.streamPreview)
            let request = try XCTUnwrap(BodyPane.request(flowID: id, side: .response, message: message, showingBody: true))
            XCTAssertEqual(request.mediaType.charset, "iso-8859-1")
            let pane = BodyPane()
            pane.show(request, in: spool)
            await pane.settle()
            XCTAssertTrue(try XCTUnwrap(loaded(pane)).text?.hasPrefix("caf\u{e9} cr\u{e8}me ") == true, "\(evicted)")
        }
        // A record's Content-Type is bounded printable ASCII.
        var bad = StoredRecord(flowID: "a", side: .response, bytes: 1, complete: true)
        bad.contentType = "text/plain\u{1}"
        XCTAssertFalse(bad.isValid)
        bad.contentType = String(repeating: "x", count: 257)
        XCTAssertFalse(bad.isValid)
    }

    func testAnInterruptedBodyKeepsTheCharsetOfANormalizedContentType() throws {
        // The engine sends a tab before the charset as a space; the record gives the charset.
        var record = StoredRecord(flowID: "f", side: .response, bytes: 5, complete: false, reason: .interrupted)
        record.contentType = "text/plain; charset=ISO-8859-1"
        XCTAssertTrue(record.isValid)
        let request = try XCTUnwrap(BodyRequest(flowID: "f", side: .response, message: MessageSnapshot(stored: record.body)))
        let text = try BodyLoader.load(request, source: WireBytes(Data([0x63, 0x61, 0x66, 0xE9, 0x20])))
        XCTAssertEqual(text.text, "caf\u{e9} ")
    }

    // MARK: Where reads happen

    func testTheTableFilteringAndSelectionNeverReadTheSpool() async throws {
        let spool = try fixture.spool()
        let store = FlowStore()
        store.begin(session, bodies: spool)
        var records: [StoredRecord] = []
        for index in 0..<200 {
            let id = "flow-\(index)"
            store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "https://api.test/\(index)", started: Double(index))),
                         .event(FlowEvent(sessionID: session, type: .response, flowID: id, ended: Double(index) + 0.1, status: 200,
                                          response: MessageSnapshot(body: BodyPreview(kind: .text, text: "[", truncated: true))))],
                        from: session)
            records.append(try spool.keep(Data("[\(index)]".utf8), id))
        }
        for batch in stride(from: 0, to: records.count, by: 64) {
            store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: Array(records[batch..<min(records.count, batch + 64)])))],
                        from: session)
        }
        for index in stride(from: 0, to: 200, by: 7) { store.selectedID = "flow-\(index)" }
        store.setFilter("api.test/1")
        store.setScope(.all)
        store.setFilter("")
        _ = store.visibleRows.map { $0.accessibilityName }
        _ = store.snapshot()
        XCTAssertEqual(spool.openCount, 0)
        // Only the selected pane's Body view reads, once, off the main thread.
        let pane = BodyPane()
        pane.show(BodyPane.request(flowID: "flow-7", side: .response, message: store.flows["flow-7"]!.response, showingBody: true), in: spool)
        await pane.settle()
        XCTAssertEqual(try XCTUnwrap(loaded(pane)).text, "[7]")
        XCTAssertEqual(spool.openCount, 1)
    }

    func testLoadsRunOffTheMainThread() async throws {
        let spool = try fixture.spool()
        let record = try spool.keep(Data("[1]".utf8), "flow-a")
        let request = BodyRequest(flowID: "flow-a", side: .response, stored: record.body)
        // Keep the thread check and the real synchronous read in the same off-main operation.
        let direct = try await Task.detached { () throws -> BodyText in
            let load = {
                XCTAssertFalse(Thread.isMainThread)
                return try BodyLoader.load(request, from: spool)
            }
            return try load()
        }.value
        XCTAssertEqual(direct.text, "[1]")
        // BodyLoader.load asserts it is not on the main queue; the pane's loader runs it detached.
        let text = try await BodyLoader.loadDetached(request, spool)
        XCTAssertEqual(text.text, "[1]")
    }
}
