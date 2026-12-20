import Observation
import XCTest
@testable import Mitten

@MainActor
final class ResponseComparisonTests: XCTestCase {
    func testBaselineOrdersOrdinaryResponsesAndKeepsReplayComparisonIndependent() async throws {
        let early = TrafficFlow(id: "early", method: "GET", url: "https://first.parcel.test/orders", status: 200,
                                response: .init(headers: [Header("Content-Type", "text/plain"), Header("X-First", "yes")],
                                                body: .init(kind: .text, text: "early", truncated: false)))
        let late = TrafficFlow(id: "late", method: "POST", url: "https://second.parcel.test/orders", status: 503,
                               response: .init(headers: [Header("Content-Type", "text/plain"), Header("X-Second", "yes")],
                                               body: .init(kind: .text, text: "late", truncated: false)))
        let replay = TrafficFlow(id: "replay", status: 201, isLocallySent: true, replayOf: early.id)
        let pending = TrafficFlow(id: "pending")
        let failure = TrafficFlow(id: "failure", error: "Connection lost")
        let tunnel = TrafficFlow(id: "tunnel", status: 200, tunnel: FlowTunnel(key: "first.parcel.test"))
        let har = TrafficFlow(id: "har", response: .init(harBody: .absent))
        let store = FlowStore()
        let file = CaptureFile(flows: [early, late, replay, pending, failure, tunnel, har], selectedID: early.id,
                               filter: "", scope: .all, evicted: 0, released: 0)
        try store.restore(file, name: "pair.mitten")
        let presentation = try XCTUnwrap(store.presentationID)
        func reference(_ flow: TrafficFlow) -> ResponseReference {
            ResponseReference(presentationID: presentation, flowID: flow.id)
        }
        for excluded in [pending, failure, tunnel, har] {
            XCTAssertFalse(store.canSetResponseBaseline(reference(excluded)), excluded.id)
        }

        store.setResponseBaseline(reference(late))
        XCTAssertEqual(store.selected?.id, early.id)
        XCTAssertFalse(store.canCompareWithBaseline(reference(late)))
        store.compareWithBaseline(reference(early))
        let first = try XCTUnwrap(store.baselineComparison?.responses)
        XCTAssertEqual(first.original.request.id, late.id)
        XCTAssertEqual(first.replay.request.id, early.id)
        XCTAssertEqual(first.headerChanges.map(\.kind), ["Added", "Removed"])
        let contentType = try XCTUnwrap(first.compareHeaders(includingMatches: true).first)
        XCTAssertEqual(contentType.kind, "Unchanged")
        XCTAssertEqual(contentType.original, ["text/plain"])
        XCTAssertEqual(contentType.replay, ["text/plain"])
        guard case .changed(let lines) = try await first.bodies.compare() else { return XCTFail("Expected changed text") }
        XCTAssertEqual(lines.first?.original?.changed, "late")
        XCTAssertEqual(lines.first?.replay?.changed, "early")

        store.dismissBaselineComparison()
        XCTAssertEqual(store.responseBaseline.reference, reference(late))
        store.setResponseBaseline(reference(early))
        store.compareWithBaseline(reference(late))
        let reverse = try XCTUnwrap(store.baselineComparison?.responses)
        XCTAssertEqual(reverse.headerChanges.map(\.kind), ["Removed", "Added"])
        guard case .changed(let reversedLines) = try await reverse.bodies.compare() else {
            return XCTFail("Expected changed text")
        }
        XCTAssertEqual(reversedLines.first?.original?.changed, "early")
        XCTAssertEqual(reversedLines.first?.replay?.changed, "late")

        store.dismissBaselineComparison()
        store.setResponseBaseline(reference(late))
        store.selectedID = replay.id
        let selected = try XCTUnwrap(store.selected)
        let linked = try XCTUnwrap(ResponseComparison(replay: selected, in: store))
        XCTAssertEqual(linked.original.request.id, early.id)
        store.compareWithBaseline(reference(replay))
        XCTAssertEqual(store.baselineComparison?.responses.original.request.id, late.id)
        XCTAssertEqual(store.baselineComparison?.responses.replay.status, 201)
        XCTAssertEqual(store.baselineComparison?.responses.replay.body, .unavailable("Body missing"))

        store.setFilter("host:nonexistent.test")
        XCTAssertNil(store.selectedResponseReference)
        store.resetResponseBaseline()
        XCTAssertNil(store.baselineComparison)
        XCTAssertEqual(store.responseBaseline, .none)
        XCTAssertEqual(store.selectedID, replay.id)
    }

    func testBaselinePairSurvivesScopeAndAsynchronousContentMembership() async throws {
        let store = FlowStore()
        let session = "baseline-search"
        let terms = (0..<9).map { "parcel-\($0)" }
        let search = terms.map { "body:\($0)" }.joined(separator: " ") + " header:parcel"
        store.begin(session)
        store.apply([
            response("before", session: session, host: "first.parcel.test", body: "hidden"),
            response("after", session: session, host: "second.parcel.test", body: terms.joined(separator: " "))
        ], from: session)
        let before = ResponseReference(presentationID: session, flowID: "before")
        let after = ResponseReference(presentationID: session, flowID: "after")
        store.setResponseBaseline(before)
        let scope = try XCTUnwrap(TrafficScope.domain("https://second.parcel.test"))
        store.setScope(scope)
        store.selectedID = "after"
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        let opened = try XCTUnwrap(store.baselineComparison?.pair)
        XCTAssertEqual(store.visibleRows.map(\.id), ["after"])
        XCTAssertEqual(store.scope, scope)
        store.dismissBaselineComparison()

        store.setScope(.all)
        store.setFilter(search)
        XCTAssertTrue(store.searchingContent)
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["after"])
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        let secondOpen = try XCTUnwrap(store.baselineComparison?.pair)
        XCTAssertNotEqual(secondOpen.id, opened.id)
        XCTAssertEqual(secondOpen.baseline, before)
        XCTAssertEqual(secondOpen.destination, after)
        XCTAssertEqual(store.filter, search)
        XCTAssertEqual(store.scope, .all)
        store.setScope(try XCTUnwrap(TrafficScope.domain("https://first.parcel.test")))
        store.selectedID = nil
        XCTAssertNil(store.selectedResponseReference)
        XCTAssertEqual(store.baselineComparison?.pair, secondOpen)
    }

    func testBaselineObservesLateStorageAndDiscardWithoutVisibleRowChanges() async throws {
        let store = FlowStore()
        let spool = try SpoolFixture(self).spool()
        defer { store.discardBodiesNow() }
        let session = "baseline-storage"
        let first = "verified body"
        let second = "verified copy"
        store.begin(session, bodies: spool)
        store.apply([response("before", session: session, body: first, truncated: true),
                     response("after", session: session, body: second)], from: session)
        let before = ResponseReference(presentationID: session, flowID: "before")
        store.setResponseBaseline(before)
        store.selectedID = "after"
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        let initial = try XCTUnwrap(store.baselineComparison)
        let unavailable = try await initial.responses.bodies.compare()
        XCTAssertEqual(unavailable, .unavailable(original: "Body truncated", replay: "Complete text"))
        let rows = store.visibleRows
        let selected = store.selected

        let publishedBody = expectation(description: "Nonselected body publishes")
        withObservationTracking { _ = store.baselineComparison } onChange: { publishedBody.fulfill() }
        let record = try write(first, for: "before", in: spool)
        store.apply([.event(.init(sessionID: session, type: .stored, bodies: [record]))], from: session)
        await fulfillment(of: [publishedBody], timeout: 1)
        let updated = try XCTUnwrap(store.baselineComparison)
        XCTAssertEqual(updated.pair, initial.pair)
        XCTAssertEqual(store.visibleRows, rows)
        XCTAssertEqual(store.selected, selected)
        XCTAssertEqual(spool.openCount, 0)
        guard case .changed = try await updated.responses.bodies.compare() else {
            return XCTFail("Expected updated stored text")
        }

        let publishedDiscard = expectation(description: "Discarded body publishes")
        withObservationTracking { _ = store.baselineComparison } onChange: { publishedDiscard.fulfill() }
        store.apply([.event(.init(sessionID: session, type: .diagnostic, category: "spoolDiscarded"))], from: session)
        await fulfillment(of: [publishedDiscard], timeout: 1)
        let discarded = try XCTUnwrap(store.baselineComparison)
        XCTAssertEqual(discarded.pair, initial.pair)
        XCTAssertEqual(discarded.responses.original.status, 200)
        XCTAssertEqual(discarded.responses.original.headers, initial.responses.original.headers)
        XCTAssertEqual(discarded.responses.bodies, initial.responses.bodies)
        XCTAssertNotEqual(discarded.responses.bodies, updated.responses.bodies)
        XCTAssertFalse(store.isCurrentBaselineComparison(updated.pair, bodies: updated.responses.bodies))
        XCTAssertTrue(store.isCurrentBaselineComparison(discarded.pair, bodies: discarded.responses.bodies))
        XCTAssertEqual(store.visibleRows, rows)
        XCTAssertEqual(store.selected, selected)
        store.dismissBaselineComparison()
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        XCTAssertFalse(store.isCurrentBaselineComparison(discarded.pair, bodies: discarded.responses.bodies))
    }

    func testBaselineComparesPerFlowSpoolsAndReopensBodyBearingCapture() async throws {
        let store = FlowStore()
        let originalSpool = try SpoolFixture(self).spool()
        let nextSpool = try SpoolFixture(self).spool()
        defer { store.discardBodiesNow() }
        store.begin("first", bodies: originalSpool)
        let firstRecord = try write("first", for: "before", in: originalSpool)
        store.apply([response("before", session: "first"),
                     .event(.init(sessionID: "first", type: .stored, bodies: [firstRecord]))], from: "first")
        let stale = ResponseReference(presentationID: "first", flowID: "before")
        store.setResponseBaseline(stale)
        store.end()
        XCTAssertEqual(store.responseBaseline.reference, stale)

        store.begin("recovery", bodies: nextSpool, continuingCapture: true)
        XCTAssertEqual(store.responseBaseline, .none)
        XCTAssertFalse(store.canSetResponseBaseline(stale))
        let nextRecord = try write("next", for: "after", in: nextSpool)
        store.apply([response("after", session: "recovery"),
                     .event(.init(sessionID: "recovery", type: .stored, bodies: [nextRecord]))], from: "recovery")
        store.selectedID = "after"

        func open() throws -> BaselineComparison {
            let presentation = try XCTUnwrap(store.presentationID)
            store.setResponseBaseline(.init(presentationID: presentation, flowID: "before"))
            store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
            return try XCTUnwrap(store.baselineComparison)
        }
        let live = try open()
        guard case let .stored(_, first) = live.responses.original.body,
              case let .stored(_, second) = live.responses.replay.body else { return XCTFail("Expected two stored bodies") }
        XCTAssertTrue(first === originalSpool)
        XCTAssertTrue(second === nextSpool)
        let expected = try await live.responses.bodies.compare()
        guard case .changed = expected else { return XCTFail("Expected changed text") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mitten")
        defer { try? FileManager.default.removeItem(at: url) }
        try store.captureSnapshot(includingBodies: true).stage(to: url).commit()

        var malformed = store.snapshot()
        malformed.flows.append(malformed.flows[0])
        XCTAssertThrowsError(try store.restore(malformed, name: "invalid.mitten"))
        XCTAssertEqual(store.baselineComparison, live)

        try store.restore(CaptureFile.read(from: url), name: "reopened.mitten")
        XCTAssertNil(store.baselineComparison)
        XCTAssertEqual(store.responseBaseline, .none)
        XCTAssertFalse(store.canSetResponseBaseline(live.pair.baseline))
        let reopened = try open()
        let result = try await reopened.responses.bodies.compare()
        XCTAssertEqual(result, expected)
        XCTAssertNotEqual(live.responses.bodies, reopened.responses.bodies)
    }

    func testBodyReleaseKeepsPairAndEvictionOnlyClearsTheAffectedIdentities() async throws {
        let spool = try SpoolFixture(self).spool()
        let stored = try write("before", for: "before", in: spool)
        let store = FlowStore(rowLimit: 2, storedLimit: stored.diskBytes)
        defer { store.discardBodiesNow() }
        let session = "baseline-budget"
        store.begin(session, bodies: spool)
        store.apply([response("before", session: session), response("after", session: session, body: "after"),
                     .event(.init(sessionID: session, type: .stored, bodies: [stored]))], from: session)
        let before = ResponseReference(presentationID: session, flowID: "before")
        store.setResponseBaseline(before)
        store.selectedID = "after"
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        let pair = try XCTUnwrap(store.baselineComparison?.pair)
        let next = try write("second", for: "after", in: spool)
        store.apply([.event(.init(sessionID: session, type: .stored, bodies: [next]))], from: session)
        XCTAssertEqual(store.baselineComparison?.pair, pair)
        XCTAssertEqual(store.baselineComparison?.responses.original.body, .unavailable("Body released"))
        let released = try XCTUnwrap(store.baselineComparison)

        store.selectedID = "before"
        store.apply([response("third", session: session)], from: session)
        XCTAssertNil(store.baselineComparison)
        XCTAssertFalse(store.isCurrentBaselineComparison(pair, bodies: released.responses.bodies))
        XCTAssertEqual(store.responseBaseline.reference, before)
        store.selectedID = "third"
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        store.apply([response("fourth", session: session)], from: session)
        XCTAssertNil(store.baselineComparison)
        XCTAssertEqual(store.responseBaseline, .evicted)
        XCTAssertFalse(store.canSetResponseBaseline(before))
        XCTAssertFalse(store.canCompareWithBaseline(try XCTUnwrap(store.selectedResponseReference)))
        XCTAssertEqual(store.selectedID, "third")
        store.begin("next")
        XCTAssertEqual(store.responseBaseline, .none)
    }

    func testEvictingAReplayRootClearsTheReplayBaseline() throws {
        let store = FlowStore(rowLimit: 3)
        let root = TrafficFlow(id: "root", status: 200)
        let replay = TrafficFlow(id: "replay", status: 200, isLocallySent: true, replayOf: root.id)
        let destination = TrafficFlow(id: "destination", status: 200)
        // Recovery preserves retained rows and their replay links, but establishes a new live ID.
        try store.restore(CaptureFile(flows: [root, replay, destination], selectedID: destination.id,
                                      filter: "", scope: .all, evicted: 0, released: 0), name: "replay.mitten")
        let session = "replay-eviction"
        store.begin(session, continuingCapture: true)
        store.setResponseBaseline(.init(presentationID: session, flowID: replay.id))
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        XCTAssertNotNil(store.baselineComparison)
        store.apply([response("incoming", session: session)], from: session)
        XCTAssertNil(store.flows[root.id])
        XCTAssertNil(store.flows[replay.id])
        XCTAssertEqual(store.responseBaseline, .evicted)
        XCTAssertNil(store.baselineComparison)
    }

    private func response(_ id: String, session: String, host: String = "api.parcel.test",
                          body: String? = nil, truncated: Bool = false) -> EventFrame {
        .event(.init(sessionID: session, type: .response, flowID: id, method: "GET", url: "https://\(host)/\(id)",
                     status: 200, response: .init(headers: [Header("Content-Type", "text/plain"), Header("X-App", "Parcel")],
                                                  body: body.map { .init(kind: .text, text: $0, truncated: truncated,
                                                                         byteCount: $0.utf8.count) })))
    }

    private func write(_ text: String, for id: String, in spool: BodySpool) throws -> StoredRecord {
        try spool.keep(Data(text.utf8), id)
    }

    func testHeadersCompareNamesIgnoringCaseAndKeepOrderedValues() throws {
        let original = TrafficFlow(id: "original", status: 200, response: .init(headers: [
            Header("Date", "yesterday"), Header("Set-Cookie", "a=1"), Header("SET-COOKIE", "b=2"),
            Header("Content-Type", "text/plain"), Header("X-Name", "\u{00E9}")
        ]))
        var replay = TrafficFlow(id: "replay", status: 201, response: .init(headers: [
            Header("set-cookie", "b=2"), Header("set-cookie", "a=1"), Header("content-type", "text/plain"),
            Header("X-Empty", ""), Header("X-Name", "e\u{0301}")
        ]), replayOf: original.id)
        let store = FlowStore()

        func compare() throws -> ResponseComparison {
            let file = CaptureFile(flows: [original, replay], selectedID: replay.id, filter: "", scope: .all,
                                   evicted: 0, released: 0)
            try store.restore(file, name: "headers.mitten")
            return try XCTUnwrap(ResponseComparison(replay: replay, in: store))
        }

        let changes = try compare().headerChanges
        XCTAssertEqual(changes.map(\.id), ["date", "set-cookie", "x-empty", "x-name"])
        XCTAssertEqual(changes.map(\.kind), ["Removed", "Changed", "Added", "Changed"])
        XCTAssertEqual(changes[1].original, ["a=1", "b=2"])
        XCTAssertEqual(changes[1].replay, ["b=2", "a=1"])
        XCTAssertEqual(changes[2].original, [])
        XCTAssertEqual(changes[2].replay, [""])
        replay.response.headersTruncated = true
        XCTAssertEqual(try compare().headerChanges.first?.kind, "Incomplete")
        replay.response.headers = nil
        XCTAssertFalse(try compare().replay.hasHeaderList)
        XCTAssertEqual(try compare().headerChanges.first?.kind, "Incomplete")
    }

    func testExactTextChangesKeepJSONLexemesAndLineEndings() async throws {
        let first = #"{"n":9007199254740993,"n":1e0,"a":"\u0041"}"#
        let second = #"{"n":9007199254740992,"n":1e0,"a":"\u0041"}"#
        let changes = try await changed(first, second)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes[0].original?.changed, "3")
        XCTAssertEqual(changes[0].replay?.changed, "2")
        XCTAssertEqual(changes[0].replay?.suffix, #","n":1e0,"a":"\u0041"}"#)
        let lines = try await changed("unchanged\nremove\nanchor\nlast\r\n", "unchanged\nanchor\nlast")
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0].original?.number, 2)
        XCTAssertNil(lines[0].replay)
        XCTAssertEqual(lines[1].original?.note, "CRLF")
        XCTAssertEqual(lines[1].replay?.note, "No line ending")
        let spaces = try await changed("a b", "a  b")
        XCTAssertEqual(spaces[0].replay?.changed, " ")
        XCTAssertEqual(spaces[0].replay?.note, "1 space")
        let spaceAndDot = try await changed("a b", "a·b")
        XCTAssertEqual(spaceAndDot[0].original?.note, "1 space")
        XCTAssertEqual(spaceAndDot[0].replay?.changed, "·")
        XCTAssertNotEqual(spaceAndDot[0].original?.changed, spaceAndDot[0].replay?.changed)
        let unicode = try await changed("caf\u{00E9}\n", "cafe\u{0301}\r\n")
        XCTAssertEqual(unicode[0].original?.note, "U+00E9 · LF")
        XCTAssertEqual(unicode[0].replay?.note, "U+0065 U+0301 · CRLF")
        let empty = try await BodyPair(original: .retained(""), replay: .retained("")).compare()
        XCTAssertEqual(empty, .identical(empty: true))
    }

    func testFailedStatusIsUnavailableOnEitherSide() throws {
        let original = TrafficFlow(id: "original", status: 200)
        let replay = TrafficFlow(id: "replay", error: "Connection lost", isLocallySent: true, replayOf: original.id)
        let store = FlowStore()
        let file = CaptureFile(flows: [original, replay], selectedID: replay.id, filter: "", scope: .all,
                               evicted: 0, released: 0)
        try store.restore(file, name: "failed.mitten")
        let failedReplay = try XCTUnwrap(ResponseComparison(replay: XCTUnwrap(store.selected), in: store))
        XCTAssertEqual(failedReplay.statusChange, "Status unavailable")
        XCTAssertEqual(failedReplay.replay.statusLabel, "Failed")
        var reversed = file
        reversed.flows[0].status = nil
        reversed.flows[0].error = "Connection lost"
        reversed.flows[1].status = 201
        reversed.flows[1].error = nil
        try store.restore(reversed, name: "failed-original.mitten")
        let failedOriginal = try XCTUnwrap(ResponseComparison(replay: XCTUnwrap(store.selected), in: store))
        XCTAssertEqual(failedOriginal.statusChange, "Status unavailable")
        XCTAssertEqual(failedOriginal.original.statusLabel, "Failed")
    }

    func testMatchingIncompletePreviewsAndOtherUnavailableStates() async throws {
        var flow = TrafficFlow(id: "response", status: 200, response: .init(body: .init(kind: .text, text: "prefix", truncated: true)))
        func source() -> BodySource { BodySource(flow, spool: nil, availability: .none) }
        var result = try await BodyPair(original: source(), replay: source()).compare()
        XCTAssertEqual(result, .unavailable(original: "Body truncated", replay: "Body truncated"))
        flow.response.body = .init(kind: .text, text: "prefix")
        result = try await BodyPair(original: source(), replay: source()).compare()
        XCTAssertEqual(result, .unavailable(original: "Complete text was not retained", replay: "Complete text was not retained"))
        flow.response.body = .init(kind: .text, text: "prefix", byteCount: 100)
        XCTAssertEqual(source(), .unavailable("Complete text was not retained"))
        flow.response.body = .init(kind: .released)
        XCTAssertEqual(source(), .unavailable("Body released"))
        flow.response.body = .init(kind: .binary)
        XCTAssertEqual(source(), .unavailable("Binary body"))
        flow.response.body = nil
        XCTAssertEqual(source(), .unavailable("Body missing"))
        flow.status = nil
        XCTAssertEqual(source(), .unavailable("Response pending"))
        flow.error = "Connection lost"
        XCTAssertEqual(source(), .unavailable("Response failed"))
        result = try await BodyPair(original: .retained("complete"), replay: source()).compare()
        XCTAssertEqual(result, .unavailable(original: "Complete text", replay: "Response failed"))
    }

    func testStoredBodiesVerifySizeAndBytesAndPreserveTheUTF8BOM() async throws {
        let spool = try SpoolFixture(self).spool()
        let bytes = Data([0xEF, 0xBB, 0xBF, 0x61])
        let record = try spool.keep(bytes, "bom")
        let request = BodyRequest(flowID: record.flowID, side: .response, stored: record.body, contentType: "text/plain")
        let pair = BodyPair(original: .stored(request, spool), replay: .retained("a"))
        guard case .changed(let changes) = try await pair.compare() else { return XCTFail("Expected the UTF-8 BOM to differ") }
        XCTAssertEqual(changes.first?.original?.changed, "\\u{FEFF}")
        let wrongSize = StoredBody(bytes: bytes.count + 1, complete: true)
        let mismatched = BodyRequest(flowID: record.flowID, side: .response, stored: wrongSize)
        let invalid = try await BodyPair(original: .stored(mismatched, spool), replay: .retained("a")).compare()
        XCTAssertEqual(invalid, .unavailable(original: BodyLoader.Problem.damaged.localizedDescription, replay: "Complete text"))

        let oversized = StoredBody(bytes: BodyPair.byteLimit + 1, complete: true)
        let large = BodyRequest(flowID: "large", side: .response, stored: oversized)
        let result = try await BodyPair(original: .stored(large, spool), replay: .retained("a")).compare()
        XCTAssertEqual(result, .unavailable(original: BodyPair.sizeMessage, replay: "Complete text"))
        XCTAssertEqual(spool.openCount, 2)
    }

    func testPathologicalLinesAndCancellationStayBounded() async throws {
        let line = String(repeating: "a", count: BodyPreview.limit - 1)
        let long = try await BodyPair(original: .retained(line + "b"), replay: .retained(line + "c")).compare()
        XCTAssertEqual(long, .detailLimit)
        let manyLines = String(repeating: "a\n", count: BodyPair.lineLimit)
        let many = BodyPair(original: .retained(manyLines), replay: .retained(manyLines + "b"))
        let manyResult = try await many.compare()
        XCTAssertEqual(manyResult, .detailLimit)

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await many.compare()
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    private func changed(_ a: String, _ b: String) async throws -> [BodyPair.Change] {
        let result = try await BodyPair(original: .retained(a), replay: .retained(b)).compare()
        guard case .changed(let changes) = result else {
            XCTFail("Expected changed text, got \(result)")
            return []
        }
        return changes
    }
}
