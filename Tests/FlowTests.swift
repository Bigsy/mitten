import Foundation
import XCTest
@testable import Mitten

@MainActor
final class FlowTests: XCTestCase {
    func testContentTermsSearchSingleRetainedFieldsAndKeepExistingQuoteRules() {
        let store = store()
        var order = response("order", body: .init(kind: .text, text: "Delivery DELAYED", truncated: true))
        order.request = .init(headers: [Header("Content-Type", "application/json"), Header("X-Parcel", "CAFÉ code")],
                              body: .init(kind: .text, text: "Packing slip"))
        order.response?.headersTruncated = true
        order.response?.headers = [Header("X-Stage", "accepted part"), Header("X-Tail", "next field")]
        var literal = response("literal", body: .init(kind: .binary, text: "binary-decoy", mime: "application/secret"))
        literal.url = "https://parcel.test/body:literal/header:literal"
        store.apply([.event(order), .event(literal)], from: session)
        let matches = [
            #"method:POST header:CONTENT-TYPE header:"café code" header:"accepted part" body:"delivery delayed" body:"packing slip""#,
            #"header:"application/json" body:"delivery delay"#,
            "header:x-tail status:4xx body:delayed"
        ]
        for query in matches {
            store.setFilter(query)
            XCTAssertEqual(store.visibleRows.map(\.id), ["order"], query)
        }
        for query in [#"header:"X-Stage accepted""#, #"header:"part next""#, #"body:"slip delivery""#,
                      #"body:"preview truncated""#,
                      "body:binary-decoy", "body:application/secret", "café", "delayed"] {
            store.setFilter(query)
            XCTAssertTrue(store.visibleRows.isEmpty, query)
        }
        store.setFilter(#""body:literal" "header:literal""#)
        XCTAssertEqual(store.visibleRows.map(\.id), ["literal"])
        store.setFilter(#"header: body:"""#)
        XCTAssertFalse(store.hasFilter)
        XCTAssertEqual(store.visibleRows.count, 2)
    }

    func testContentMembershipTracksLateResponsesAndEqualLengthReplacements() throws {
        let store = store()
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "order",
                                 method: "POST", url: "http://localhost/orders"))], from: session)
        store.selectedID = "order"
        store.setFilter(#"header:parcel body:"late response""#)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)

        var answer = response("order", body: .init(kind: .text, text: "late response"))
        answer.response?.headers = [Header("X-Parcel", "yes")]
        store.apply([.event(answer)], from: session)
        let row = try XCTUnwrap(store.visibleRows.first)
        XCTAssertEqual(row.id, "order")
        XCTAssertEqual(store.selected?.id, "order")

        answer.response?.headers = [Header("X-Ignore", "yes")]
        store.apply([.event(answer)], from: session)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "order")

        answer.response?.headers = [Header("X-Parcel", "yes")]
        answer.response?.body?.text = "same byte len"
        store.apply([.event(answer)], from: session)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        answer.response?.body?.text = "late response"
        store.apply([.event(answer)], from: session)
        XCTAssertEqual(store.visibleRows, [row])
        XCTAssertEqual(store.selected?.id, "order")

        store.setScope(try XCTUnwrap(TrafficScope.domain("https://elsewhere.test")))
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        store.selectOriginal("order")
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.visibleRows, [row])
        XCTAssertEqual(store.selected?.id, "order")
        store.setFilter("body:missing")
        store.selectOriginal("order")
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.selected?.id, "order")

        var file = store.snapshot()
        var replay = TrafficFlow(id: "replay", replayOf: "order")
        replay.response.body = .init(kind: .text, text: "replayed body")
        file.flows.append(replay)
        file.filter = #"body:"replayed body""#
        file.selectedID = replay.id
        try store.restore(file, name: "replayed.mitten")
        XCTAssertEqual(store.visibleRows.map(\.id), ["replay"])
        XCTAssertEqual(store.selectedOriginal?.id, "order")
        store.selectOriginal("order")
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.selected?.id, "order")
        XCTAssertNil(store.selectedOriginal)
    }

    func testBodySearchFollowsStreamGrowthFinalPreviewAndRegularRelease() {
        let store = store(previewLimit: 12)
        let id = "streamed"
        store.apply([.event(.init(sessionID: session, type: .request, flowID: id))], from: session)
        store.selectedID = id
        store.setFilter("body:target")
        for text in ["start", "start target"] {
            store.apply([.event(.init(sessionID: session, type: .preview, flowID: id,
                                      response: .init(body: .init(kind: .text, text: text))))], from: session)
            let expected = text == "start" ? nil : id
            XCTAssertEqual(store.visibleRows.first?.id, expected)
            XCTAssertEqual(store.selected?.id, expected)
        }
        store.apply([.event(response(id, body: .init(kind: .unavailable)))], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), [id])
        XCTAssertEqual(store.selected?.id, id)

        store.apply([.event(response(id, body: .init(kind: .text, text: "regular")))], from: session)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        store.apply([.event(response(id, body: .init(kind: .text, text: "target!")))], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), [id])
        XCTAssertEqual(store.selected?.id, id)

        store.apply([.event(response("other", body: .init(kind: .text, text: "retained")))], from: session)
        XCTAssertEqual(store.flows["other"]?.response.body?.kind, .released)
        XCTAssertEqual(store.visibleRows.map(\.id), [id])
        store.selectedID = "other"
        store.apply([.event(response("other", body: .init(kind: .text, text: "retained")))], from: session)
        XCTAssertEqual(store.flows[id]?.response.body?.kind, .released)
        XCTAssertEqual(store.flows[id]?.response.streamPreview?.text, "start target")
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        store.selectedID = id
        XCTAssertNil(store.selected)
        store.setFilter("")
        XCTAssertEqual(store.selected?.id, id)
    }

    func testBodySearchReconcilesStreamPressureAndEvictionInTheSameBatch() {
        let store = FlowStore(rowLimit: 3, streamPreviewLimit: 12)
        store.begin(session)
        func streamed(_ id: String, _ text: String) -> [EventFrame] {
            [.event(.init(sessionID: session, type: .request, flowID: id)),
             .event(.init(sessionID: session, type: .preview, flowID: id,
                          response: .init(body: .init(kind: .text, text: text))))]
        }
        store.setFilter("body:target")
        store.apply(streamed("first", "a target"), from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["first"])
        store.selectedID = "first"
        XCTAssertEqual(store.selected?.id, "first")
        store.apply(streamed("second", "b target") + streamed("third", "c target"), from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["first"])
        XCTAssertEqual(store.selected?.id, "first")

        store.selectedID = "third"
        store.apply(streamed("second", "b target"), from: session)
        XCTAssertNil(store.flows["first"]?.response.streamPreview)
        XCTAssertEqual(store.visibleRows.map(\.id), ["second"])
        XCTAssertNil(store.selected)
        store.apply([.event(response("second", body: .init(kind: .text, text: "target!")))], from: session)
        store.apply(streamed("fourth", "other") + streamed("fifth", "target"), from: session)
        XCTAssertEqual(store.order, ["third", "fourth", "fifth"])
        XCTAssertEqual(store.visibleRows.map(\.id), ["fifth"])
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "third")
    }

    func testLargeContentSearchReconcilesUpdatesAndCancelsSupersededEdits() async throws {
        let store = store(rowLimit: 130)
        let body = BodyPreview(kind: .text, text: "delayed")
        store.apply((0..<130).map { index in
            .event(response("\(index)", body: index < 2 ? body : nil))
        }, from: session)
        store.selectedID = "1"
        store.setFilter("body:delay")
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["0", "1"])

        let scanned = expectation(description: "Scanned the row about to be evicted")
        let release = store.pauseContentSearch(at: "0", reached: scanned)
        defer { release.finish() }
        store.setFilter("body:delayed")
        await fulfillment(of: [scanned], timeout: 3)
        XCTAssertEqual(store.visibleRows.map(\.id), ["0", "1"])
        XCTAssertEqual(store.selected?.id, "1")
        store.apply([.event(response("new", body: body)),
                     .event(response("1", body: .init(kind: .text, text: "shipped")))], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["1"])
        XCTAssertEqual(store.selected?.id, "1")
        XCTAssertTrue(HARScope.filtered.snapshot(in: store).isEmpty)
        store.contentSearchCheckpointForTesting = nil
        release.finish()
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["new"])
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "1")

        let rescanned = expectation(description: "Scanned a row before the query was superseded")
        let resumed = expectation(description: "Cancelled scan left its checkpoint")
        let (hold, cancelHold) = AsyncStream<Void>.makeStream()
        defer { cancelHold.finish() }
        store.contentSearchCheckpointForTesting = { id in
            guard id == "new" else { return }
            rescanned.fulfill()
            for await _ in hold {}
            resumed.fulfill()
        }
        store.setFilter("body:delayed")
        await fulfillment(of: [rescanned], timeout: 3)
        store.contentSearchCheckpointForTesting = nil
        store.setFilter("body:shipped")
        await waitForContentSearch(store)
        await fulfillment(of: [resumed], timeout: 3)
        XCTAssertEqual(store.visibleRows.map(\.id), ["1"])
        XCTAssertEqual(store.selected?.id, "1")
        store.setFilter("")
        XCTAssertFalse(store.searchingContent)
        XCTAssertEqual(store.visibleRows.map(\.id), store.order)
        XCTAssertEqual(store.selected?.id, "1")
    }

    func testLongContentFiltersBoundLiveReconciliation() async throws {
        let store = store()
        let markers = (0...8).map { "target-0\($0)" }
        let tail = markers.joined(separator: " ")
        let pad = String(repeating: "x", count: BodyPreview.limit - tail.utf8.count)
        let body = BodyPreview(kind: .text, text: pad + tail, truncated: true)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "long"))], from: session)
        store.selectedID = "long"

        let repeated = Array(repeating: "body:target-00", count: 3_000).joined(separator: " ")
        store.setFilter(repeated)
        store.apply([.event(response("long", body: body))], from: session)
        XCTAssertFalse(store.searchingContent)
        XCTAssertEqual(store.visibleRows.map(\.id), ["long"])
        XCTAssertEqual(store.selected?.id, "long")

        store.setFilter(markers.map { "body:\($0)" }.joined(separator: " "))
        await waitForContentSearch(store)
        let changed = BodyPreview(kind: .text, text: pad + tail.replacingOccurrences(of: "target-08", with: "shipped08"),
                                  truncated: true)
        store.apply([.event(response("long", body: changed))], from: session)
        XCTAssertTrue(store.searchingContent)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        await waitForContentSearch(store)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "long")

        store.apply([.event(response("long", body: body))], from: session)
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["long"])
        XCTAssertEqual(store.selected?.id, "long")
    }

    func testExpensiveLiveChangesPublishStableMatchesBetweenSearchPasses() async throws {
        let store = store()
        let markers = (0..<9).map { "parcel-\($0)" }
        let body = BodyPreview(kind: .text, text: markers.joined(separator: " "))
        store.apply([.event(response("stable", body: body)), .event(response("decoy"))], from: session)
        store.selectedID = "stable"

        let paused = ["stable", "first", "second"].map { expectation(description: "Scanned \($0)") }
        let gates = paused.map { _ in AsyncStream<Void>.makeStream() }
        defer { for gate in gates { gate.continuation.finish() } }
        store.contentSearchCheckpointForTesting = { id in
            guard let index = ["stable", "first", "second"].firstIndex(of: id) else { return }
            paused[index].fulfill()
            for await _ in gates[index].stream {}
        }
        store.setFilter(markers.map { "body:\($0)" }.joined(separator: " "))
        await fulfillment(of: [paused[0]], timeout: 3)
        XCTAssertFalse(store.canExportFilteredRows)
        store.apply([.event(response("first", body: body))], from: session)
        gates[0].continuation.finish()

        await fulfillment(of: [paused[1]], timeout: 3)
        XCTAssertTrue(store.searchingContent)
        XCTAssertEqual(store.visibleRows.map(\.id), ["stable"])
        XCTAssertEqual(store.selected?.id, "stable")
        XCTAssertEqual(HARScope.filtered.snapshot(in: store).map(\.id), ["stable"])
        store.apply([.event(response("second", body: body))], from: session)
        gates[1].continuation.finish()

        await fulfillment(of: [paused[2]], timeout: 3)
        XCTAssertTrue(store.searchingContent)
        XCTAssertEqual(store.visibleRows.map(\.id), ["stable", "first"])
        store.apply([.event(response("third", body: body)),
                     .event(response("first", body: .init(kind: .text, text: "nonmatching")))], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["stable"])
        store.contentSearchCheckpointForTesting = nil
        gates[2].continuation.finish()

        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["stable", "second", "third"])
        XCTAssertEqual(store.selected?.id, "stable")
    }

    func testInspectorLifetimeFollowsVerifiedSelectionAcrossDelayedLiveChecks() async throws {
        let store = store(rowLimit: 2)
        let markers = (0..<9).map { "parcel-\($0)" }
        let body = BodyPreview(kind: .text, text: markers.joined(separator: " "))
        func request(_ id: String, body: BodyPreview, new: Bool = false) -> EventFrame {
            .event(.init(sessionID: session, type: .request, flowID: id, method: new ? "POST" : nil,
                         request: .init(body: body)))
        }
        func pauseNextScan() -> (XCTestExpectation, AsyncStream<Void>.Continuation) {
            let scanned = expectation(description: "Evaluated selected row during the live check")
            return (scanned, store.pauseContentSearch(at: "first", reached: scanned))
        }
        store.apply([request("first", body: body, new: true), request("second", body: body, new: true)], from: session)
        store.selectedID = "first"
        store.setFilter(markers.map { "body:\($0)" }.joined(separator: " "))
        await waitForContentSearch(store)
        let mounted = try XCTUnwrap(store.mountedInspectorFlow)

        let (awaitingResponse, releaseResponse) = pauseNextScan()
        defer { releaseResponse.finish() }
        store.apply([.event(response("first"))], from: session)
        await fulfillment(of: [awaitingResponse], timeout: 3)
        XCTAssertEqual(store.visibleRows.map(\.id), ["second"])
        XCTAssertEqual(HARScope.filtered.snapshot(in: store).map(\.id), ["second"])
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.mountedInspectorFlow, mounted)
        releaseResponse.finish()
        await waitForContentSearch(store)
        XCTAssertEqual(store.selected?.status, 422)
        XCTAssertEqual(store.mountedInspectorFlow, store.selected)

        let (awaitingNonmatch, releaseNonmatch) = pauseNextScan()
        defer { releaseNonmatch.finish() }
        store.apply([request("first", body: .init(kind: .text, text: "nonmatch"))], from: session)
        await fulfillment(of: [awaitingNonmatch], timeout: 3)
        XCTAssertEqual(store.mountedInspectorFlow?.id, "first")
        store.contentSearchCheckpointForTesting = nil
        releaseNonmatch.finish()
        await waitForContentSearch(store)
        XCTAssertNil(store.mountedInspectorFlow)
        XCTAssertEqual(store.selectedID, "first")

        store.apply([request("first", body: body)], from: session)
        await waitForContentSearch(store)
        let (awaitingReplacement, releaseReplacement) = pauseNextScan()
        defer { releaseReplacement.finish() }
        store.apply([.event(response("first"))], from: session)
        await fulfillment(of: [awaitingReplacement], timeout: 3)
        XCTAssertEqual(store.mountedInspectorFlow?.id, "first")
        store.selectedID = "second"
        XCTAssertEqual(store.mountedInspectorFlow?.id, "second")
        store.apply([request("third", body: body, new: true)], from: session)
        XCTAssertNil(store.flows["first"])
        store.selectedID = "first"
        XCTAssertNil(store.mountedInspectorFlow)
        store.selectedID = "second"

        let previousPresentation = store.presentationID
        var replacement = store.snapshot()
        replacement.filter = ""
        let second = try XCTUnwrap(replacement.flows.firstIndex { $0.id == "second" })
        replacement.flows[second].request.body?.text = "replacement text"
        store.contentSearchCheckpointForTesting = nil
        try store.restore(replacement, name: "replacement.mitten")
        XCTAssertNotEqual(store.presentationID, previousPresentation)
        XCTAssertEqual(store.mountedInspectorFlow?.request.body?.text, "replacement text")
        releaseReplacement.finish()
        await waitForContentSearch(store)
        XCTAssertEqual(store.mountedInspectorFlow, store.selected)
        XCTAssertEqual(store.visibleRows.map(\.id), ["second", "third"])
    }

    func testContentSearchAcrossBothNativeSaveModes() async throws {
        let root = try makeTemporaryDirectory(mode: 0o700)
        let spoolRoot = root.appendingPathComponent("bodies")
        let spool = try BodySpool(root: spoolRoot, id: UUID().uuidString)
        let store = FlowStore(replaySpoolRoot: spoolRoot)
        let capture = CaptureSession(store: store)
        defer { store.discardBodiesNow() }
        store.begin(session, bodies: spool)
        let prefix = "delivery delayed" + String(repeating: " ", count: BodyPreview.limit - "delivery delayed".count)
        let bytes = Data((prefix + "outside retained preview").utf8)
        let textPreview = BodyPreview(kind: .text, text: prefix, truncated: true, byteCount: bytes.count)
        for (id, data, preview) in [("text", bytes, textPreview),
                                    ("stored-only", Data("only on disk".utf8), BodyPreview(kind: .unavailable))] {
            let record = try spool.keep(data, id, side: .request)
            store.apply([.event(.init(sessionID: session, type: .request, flowID: id,
                                     method: "POST", url: "https://parcel.test/\(id)",
                                     request: .init(headers: [Header("Content-Type", "text/plain")], body: preview))),
                         .event(.init(sessionID: session, type: .stored, bodies: [record]))], from: session)
        }
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "stream",
                                 method: "POST", url: "https://parcel.test/stream",
                                 request: .init(headers: [Header("Content-Type", "text/plain")]))),
                     .event(.init(sessionID: session, type: .preview, flowID: "stream",
                                 request: .init(body: .init(kind: .text, text: "delivery delayed in stream"))))], from: session)
        let query = #"header:content-type body:"delivery delayed""#
        store.selectedID = "stream"
        store.setFilter(query)
        XCTAssertEqual(store.visibleRows.map(\.id), ["text", "stream"])

        let preview = root.appendingPathComponent("preview.mitten")
        let complete = root.appendingPathComponent("complete.mitten")
        try await capture.saveCapture(to: preview, includingBodies: false)
        try await capture.saveCapture(to: complete, includingBodies: true)
        for (file, expected) in [(preview, ["text"]), (complete, ["text", "stream"])] {
            let reopened = CaptureSession(store: FlowStore(replaySpoolRoot: spoolRoot))
            let store = reopened.store
            defer { store.discardBodiesNow() }
            try await reopened.openCapture(from: file)
            XCTAssertEqual(store.filter, query)
            XCTAssertEqual(store.visibleRows.map(\.id), expected)
            XCTAssertEqual(store.selectedID, "stream")
            XCTAssertEqual(store.selected?.id, file == complete ? "stream" : nil)

            let text = try XCTUnwrap(store.flows["text"])
            let textSpool = store.bodySpool(for: text)
            XCTAssertEqual(textSpool != nil, file == complete)
            let reads = textSpool?.openCount
            store.setFilter(#"body:"outside retained preview""#)
            XCTAssertTrue(store.visibleRows.isEmpty)
            store.setFilter(#"body:"only on disk""#)
            XCTAssertTrue(store.visibleRows.isEmpty)
            XCTAssertNil(store.selected)
            XCTAssertEqual(textSpool?.openCount, reads)
        }
    }

    func testContentSearchMatchesOnlyRetainedValuesInRedactedHAR() throws {
        let root = try makeTemporaryDirectory(mode: 0o700)
        let file = root.appendingPathComponent("redacted.har")
        var source = TrafficFlow(id: "har", method: "POST", url: "https://parcel.test/", started: 1, ended: 2, status: 200)
        source.request.headers = [Header("Authorization", "dummy-secret")]
        source.response = .init(headers: [Header("Content-Type", "application/json")],
                                body: .init(kind: .text, text: #"{"password":"dummy-body-secret","parcel":"delayed"}"#))
        try HARExport(flows: [source], redacted: true).write(to: file)
        let archive = try HARImport.read(from: file, spoolRoot: root.appendingPathComponent("bodies"))
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        try store.restore(archive, name: file.lastPathComponent)
        store.setFilter("header:authorization header:[redacted] body:delayed")
        XCTAssertEqual(store.visibleRows.count, 1)
        store.setFilter("body:[redacted]")
        XCTAssertEqual(store.visibleRows.count, 1)
        for query in ["header:dummy-secret", "body:dummy-body-secret"] {
            store.setFilter(query)
            XCTAssertTrue(store.visibleRows.isEmpty, query)
        }
    }

    private let session = "demo"

    func testSidebarExactDomainsComposeWithQueryAndPreserveSelection() throws {
        let store = store()
        let urls = ["http://LOCALHOST:8787/v1/orders", "https://localhost.:9443/v1/orders",
                    "https://localhost.example/v1/orders", "https://example.test/localhost",
                    "https://localhost@example.test/orders", "http://[::1]:8787/orders"]
        store.apply(urls.enumerated().map { index, url in
            var event = response("scope-\(index)"); event.url = url
            event.method = index == 1 ? "GET" : "POST"
            return .event(event)
        }, from: session)
        store.selectedID = "scope-0"
        store.setFilter("method:POST")
        store.setScope(try XCTUnwrap(TrafficScope.domain(urls[0])))
        XCTAssertEqual(store.visibleRows.map(\.id), ["scope-0"])
        XCTAssertEqual(store.domainEntries.first { $0.scope.key == "localhost" }?.count, 2)
        store.setScope(try XCTUnwrap(TrafficScope.domain(urls[2])))
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "scope-0")
        XCTAssertEqual(store.filter, "method:POST")
        store.setScope(.all)
        XCTAssertEqual(store.selected?.id, "scope-0")
        XCTAssertEqual(TrafficScope.domain("https://bücher.example/")?.key,
                       TrafficScope.domain("https://xn--bcher-kva.example/")?.key)
        XCTAssertEqual(TrafficScope.domain(urls[5])?.key, "[::1]")
        XCTAssertEqual(TrafficScope.domain("http://%6cocalhost:8787/orders"), TrafficScope.domain(urls[0]))
    }

    func testSidebarAppIdentityIgnoresPIDAndSeparatesDuplicateNames() {
        let first = TargetLabel(name: "Parcel", pid: 100, appIdentity: "bundle:parcel.one")
        let relaunched = TargetLabel(name: "Parcel", pid: 200, appIdentity: "bundle:parcel.one")
        let duplicate = TargetLabel(name: "Parcel", pid: 300, appIdentity: "bundle:parcel.two")
        XCTAssertEqual(TrafficScope.app(first), TrafficScope.app(relaunched))
        XCTAssertNotEqual(TrafficScope.app(first), TrafficScope.app(duplicate))
    }

    func testSidebarCountsResponseOnlyUpdatesAndEvictsDistinctDomains() throws {
        let store = store(rowLimit: 500)
        store.apply((0..<500).map { index in
            .event(FlowEvent(sessionID: session, type: .request, flowID: "host-\(index)",
                             url: "https://host-\(index).test/path", started: Double(index),
                             origin: .testApp("Parcel", pid: 100)))
        }, from: session)
        let originalCounts = store.domainEntries
        for batch in 0..<10 {
            store.apply((0..<50).map { index in
                .event(FlowEvent(sessionID: session, type: .response, flowID: "host-\(batch * 50 + index)", status: 200))
            }, from: session)
        }
        XCTAssertEqual(store.domainEntries, originalCounts)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "new", url: "https://new.test/path",
                                  started: 501, origin: .testApp("Parcel", pid: 100)))], from: session)
        XCTAssertEqual(store.domainEntries.count, 500)
        XCTAssertFalse(store.domainEntries.contains { $0.scope.key == "host-0.test" })
        XCTAssertEqual(store.domainEntries.first { $0.scope.key == "new.test" }?.count, 1)
        XCTAssertEqual(store.appEntries.first?.count, 500)
    }

    func testPinsPersistAcrossLaunchAndCaptureWithoutTraffic() throws {
        let defaults = scratchDefaults()
        let app = TrafficScope.app(TargetLabel(name: "Parcel", pid: 1, appIdentity: "bundle:parcel"))
        let host = try XCTUnwrap(TrafficScope.domain("http://localhost:8787"))
        let pins = TrafficPins(defaults: defaults)
        pins.toggle(app); pins.toggle(host); pins.toggle(.all)
        let relaunched = TrafficPins(defaults: defaults)
        XCTAssertEqual(relaunched.entries, [app, host])
        let store = store()
        store.setScope(host)
        store.begin("new-capture")
        XCTAssertEqual(store.scope, host)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertEqual(relaunched.entries.count, 2)
        relaunched.toggle(host)
        XCTAssertEqual(TrafficPins(defaults: defaults).entries, [app])
        XCTAssertEqual(store.scope, host)
    }

    func testAppIconUsesOwningBundleAfterProcessExitAndKeepsV1ScopeShape() throws {
        let helper = TargetLabel(name: "Example", pid: 110, appIdentity: "bundle:com.example.App",
                                 path: "/Applications/Example.app/Contents/Helpers/Service.app/Contents/MacOS/Service")
        let scope = TrafficScope.app(helper)
        XCTAssertEqual(scope.appIcon, .bundle(id: "com.example.App", capturedPath: "/Applications/Example.app"))
        let encoded = try JSONEncoder().encode(scope)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: String])
        XCTAssertEqual(Set(payload.keys), Set(["kind", "key", "title"]))
        let restored = try JSONDecoder().decode(TrafficScope.self, from: encoded)
        XCTAssertEqual(restored.appIcon, .bundle(id: "com.example.App", capturedPath: nil))
        XCTAssertEqual(restored.withIconPath(from: helper).appIcon, scope.appIcon)
        XCTAssertEqual(TrafficRow(TrafficFlow(id: "old", origin: helper, appScope: restored), target: nil).appIcon,
                       scope.appIcon)

        let curl = TargetLabel(name: "curl", pid: 111, appIdentity: "path:/usr/bin/curl", path: "/usr/bin/curl")
        XCTAssertEqual(TrafficScope.app(curl).appIcon, .terminal)
        XCTAssertEqual(TrafficScope.app(TargetLabel(name: "PID 99", pid: 99)).appIcon, .fallback)
    }

    func testLegacyAndCanonicalDomainPinsLoadOnceAndStayPinnedAfterRelaunch() throws {
        let defaults = scratchDefaults()
        let key = "trafficSidebarPins.v1"
        let expanded = try XCTUnwrap(LegacyTrafficScope.domain("http://[2001:db8:0:0:0:0:0:1]/"))
        let unicode = LegacyTrafficScope(kind: .domain, key: "bücher.example", title: "bücher.example")
        let process = LegacyTrafficScope(kind: .app, key: "process:1:Parcel", title: "Parcel")
        let invalidDomain = LegacyTrafficScope(kind: .domain, key: "custom:domain", title: "Custom")
        let legacy = [expanded, unicode, process, invalidDomain,
                      LegacyTrafficScope(kind: .domain, key: "[2001:db8::1]", title: "[2001:db8::1]"),
                      LegacyTrafficScope(kind: .domain, key: "xn--bcher-kva.example", title: "xn--bcher-kva.example")]
        let data = try JSONEncoder().encode(legacy)
        defaults.set(data, forKey: key)

        let pins = TrafficPins(defaults: defaults)
        XCTAssertEqual(pins.entries.map(\.key), ["[2001:db8::1]", "xn--bcher-kva.example", invalidDomain.key])
        XCTAssertEqual(pins.entries.map(\.title), ["[2001:db8::1]", "xn--bcher-kva.example", invalidDomain.title])
        XCTAssertEqual(defaults.data(forKey: key), data)
        pins.toggle(.init(kind: .app, key: process.key, title: process.title))
        XCTAssertFalse(pins.entries.contains { $0.key == process.key })
        let other = TrafficScope.app(TargetLabel(name: "Other", pid: 2, appIdentity: "bundle:other"))
        pins.toggle(other)
        let edited = try JSONDecoder().decode([LegacyTrafficScope].self, from: XCTUnwrap(defaults.data(forKey: key)))
        XCTAssertEqual(edited.map(\.key), legacy.map(\.key).filter { $0 != process.key } + [other.key])
        XCTAssertEqual(TrafficPins(defaults: defaults).entries.map(\.key),
                       ["[2001:db8::1]", "xn--bcher-kva.example", invalidDomain.key, other.key])

        let ipv6 = try XCTUnwrap(TrafficScope.domain("http://[2001:db8::1]/"))
        XCTAssertTrue(pins.contains(ipv6))
        pins.toggle(ipv6)
        XCTAssertFalse(TrafficPins(defaults: defaults).contains(ipv6))
        pins.toggle(ipv6)
        XCTAssertEqual(TrafficPins(defaults: defaults).entries, pins.entries)
        let rewritten = try JSONDecoder().decode([LegacyTrafficScope].self, from: XCTUnwrap(defaults.data(forKey: key)))
        XCTAssertEqual(rewritten.map(\.key), [unicode.key, invalidDomain.key, "xn--bcher-kva.example",
                                               other.key, "[2001:db8::1]"])
    }

    func testSidebarBusyAdditionsEvictionAndHostUpdates() throws {
        let store = FlowStore(rowLimit: 80)
        PreviewFixture.seed(store)
        let localhost = try XCTUnwrap(TrafficScope.domain("http://localhost:8787"))
        store.setScope(localhost)
        store.setFilter("method:POST status:4xx")
        for batch in 0..<100 {
            store.apply((0..<10).flatMap { PreviewFixture.events(for: 40 + batch * 10 + $0) }, from: PreviewFixture.session)
        }
        XCTAssertEqual(store.selected?.id, "order-17")
        XCTAssertEqual(store.scope, localhost)
        XCTAssertEqual(store.filter, "method:POST status:4xx")
        XCTAssertEqual(store.retainedCount, 80)
        XCTAssertGreaterThan(store.evicted, 0)
        XCTAssertEqual(store.appEntries.map(\.count).reduce(0, +), 80)
        XCTAssertEqual(store.domainEntries.map(\.count).reduce(0, +), 80)
        XCTAssertTrue(store.visibleRows.allSatisfy { $0.host.hasPrefix("localhost:") && $0.status == "422" })
        let update = FlowEvent(sessionID: PreviewFixture.session, type: .request, flowID: "order-17", url: "https://new.example/orders")
        store.apply([.event(update)], from: PreviewFixture.session)
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.domainEntries.first { $0.scope.key == "new.example" }?.count, 1)
        store.selectOriginal("order-17")
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.selected?.id, "order-17")
        XCTAssertEqual(store.filter, "method:POST status:4xx")
    }

    private func store(rowLimit: Int = 5_000, previewLimit: Int = 16 * 1024 * 1024) -> FlowStore {
        let store = FlowStore(rowLimit: rowLimit, previewLimit: previewLimit)
        store.begin(session)
        return store
    }

    private func response(_ id: String, body: BodyPreview? = nil) -> FlowEvent {
        FlowEvent(sessionID: session, type: .response, flowID: id, method: "POST",
                  url: "http://localhost:8787/v1/orders?escape=%2F", started: 1000,
                  ended: 1000.018, status: 422, statusReason: "Unprocessable Content",
                  response: MessageSnapshot(headers: [Header("Set-Cookie", "first"), Header("Set-Cookie", "second")],
                                            body: body), origin: .testApp("Parcel Helper", pid: 101))
    }

    func testTimingEvidenceSurvivesFramesWithoutRejectingMalformedOptionalFields() throws {
        let store = store()
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "timed", method: "POST",
                                  url: "https://parcel.test/orders", started: 100))], from: session)
        store.selectedID = "timed"
        XCTAssertNil(store.selected?.timing)

        let frame = #"{"v":1,"type":"response","sessionID":"demo","flowID":"timed","ended":110,"status":200,"timing":{"requestEnd":103,"responseStart":108,"responseEnd":109,"connectStart":{},"tcpEstablished":-1,"tlsEstablished":"bad","connection":"future","upstreamTLS":"bad"}}"#
        var reader = FrameReader()
        let frames = reader.feed(Data((frame + "\n").utf8))
        guard frames.count == 1, case .event(let event) = frames[0] else { return XCTFail("Expected a valid response frame") }
        XCTAssertEqual(event.timing, RequestTiming(requestEnd: 103, responseStart: 108, responseEnd: 109))
        store.apply(frames, from: session)
        XCTAssertEqual(store.selected?.status, 200)
        XCTAssertEqual(store.selected?.timing, event.timing)

        let malformed = #"{"v":1,"type":"response","sessionID":"demo","flowID":"timed","status":201,"timing":[1,2]}"#
        let duplicate = reader.feed(Data((malformed + "\n").utf8))
        guard duplicate.count == 1, case .event = duplicate[0] else { return XCTFail("Expected a valid duplicate frame") }
        store.apply(duplicate, from: session)
        XCTAssertEqual(store.selected?.status, 201)
        XCTAssertEqual(store.selected?.timing, event.timing)
    }

    func testTimingWaterfallReconcilesOverlappingSetupAndWaitWithElapsedTime() {
        let flow = TrafficFlow(id: "timed", started: 100, ended: 110, status: 200,
                               timing: RequestTiming(requestEnd: 103, responseStart: 108, responseEnd: 109,
                                                     connectStart: 101, tcpEstablished: 104, tlsEstablished: 105,
                                                     connection: .new, upstreamTLS: true))
        let timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.connection, .new)
        XCTAssertEqual(timing.elapsed, 10)
        XCTAssertEqual(timing.lanes.map(\.measurement), [
            .measured(1...4, beganBeforeStart: false), .measured(4...5, beganBeforeStart: false),
            .measured(0...3, beganBeforeStart: false), .measured(3...8, beganBeforeStart: false),
            .measured(8...9, beganBeforeStart: false)
        ])
        XCTAssertEqual(timing.gaps, [9...10])
        XCTAssertEqual(timing.unattributed, 1)
    }

    func testTimingWaterfallHandlesEarlyResponseAndReusedConnection() {
        let flow = TrafficFlow(id: "timed", started: 100, ended: 110, status: 413,
                               timing: RequestTiming(requestEnd: 108, responseStart: 104, responseEnd: 107,
                                                     connection: .reused, upstreamTLS: true))
        let timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.connection, .reused)
        XCTAssertEqual(timing.lanes.map(\.measurement), [
            .reused, .reused, .measured(0...8, beganBeforeStart: false), .overlapping,
            .measured(4...7, beganBeforeStart: false)
        ])
        XCTAssertEqual(timing.gaps, [8...10])
        XCTAssertEqual(timing.unattributed, 2)
    }

    func testTimingWaterfallDistinguishesCleartextTLSAndMissingTransportEvidence() {
        var flow = TrafficFlow(id: "timed", started: 100, ended: 110, status: 200,
                               timing: RequestTiming(connection: .reused, upstreamTLS: false))
        var timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.lanes[0].measurement, .reused)
        XCTAssertEqual(timing.lanes[1].measurement, .notUsed)
        XCTAssertEqual(timing.unattributed, 10)

        flow.timing = RequestTiming(connection: .reused)
        timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.lanes[0].measurement, .reused)
        XCTAssertEqual(timing.lanes[1].measurement, .unknown)

        flow.timing = RequestTiming(connectStart: 101, tcpEstablished: 102, connection: .new, upstreamTLS: false)
        timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.lanes[0].measurement, .measured(1...2, beganBeforeStart: false))
        XCTAssertEqual(timing.lanes[1].measurement, .notUsed)
        XCTAssertEqual(timing.unattributed, 9)

        flow.ended = nil
        XCTAssertEqual(RequestTimingWaterfall(flow).lanes[1].measurement, .notUsed)
    }

    func testTimingWaterfallRejectsSetupAfterResponseOrWithInconsistentOrdering() {
        var flow = TrafficFlow(id: "timed", started: 100, ended: 110, status: 200,
                               timing: RequestTiming(requestEnd: 102, responseStart: 103, responseEnd: 109,
                                                     connectStart: 101, tcpEstablished: 105, tlsEstablished: 106,
                                                     connection: .new, upstreamTLS: true))
        var timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.lanes[0].measurement, .unknown)
        XCTAssertEqual(timing.lanes[1].measurement, .unknown)
        XCTAssertEqual(timing.lanes[2].measurement, .measured(0...2, beganBeforeStart: false))
        XCTAssertEqual(timing.lanes[3].measurement, .measured(2...3, beganBeforeStart: false))
        XCTAssertEqual(timing.lanes[4].measurement, .measured(3...9, beganBeforeStart: false))
        XCTAssertEqual(timing.unattributed, 1)

        flow.timing = RequestTiming(responseEnd: 109, connectStart: 103, tcpEstablished: 102,
                                    tlsEstablished: 105, connection: .new, upstreamTLS: true)
        timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.lanes[0].measurement, .unknown)
        XCTAssertEqual(timing.lanes[1].measurement, .unknown)
        XCTAssertEqual(timing.unattributed, 10)

        flow.timing = RequestTiming(responseEnd: 104, connectStart: 102, tcpEstablished: 105, connection: .new)
        XCTAssertEqual(RequestTimingWaterfall(flow).lanes[0].measurement, .unknown)
    }

    func testTimingWaterfallLimitsSetupToExchangeAndLeavesUnknownPhasesUnclassified() {
        var flow = TrafficFlow(id: "timed", started: 100, ended: 110, status: 200,
                               timing: RequestTiming(responseStart: 104, responseEnd: 109,
                                                     connectStart: 95, tcpEstablished: 99, tlsEstablished: 101))
        let timing = RequestTimingWaterfall(flow)
        XCTAssertNil(timing.connection)
        XCTAssertEqual(timing.lanes.map(\.measurement), [
            .beforeStart, .measured(0...1, beganBeforeStart: true), .unknown, .unknown,
            .measured(4...9, beganBeforeStart: false)
        ])
        XCTAssertEqual(timing.gaps, [1...4, 9...10])
        XCTAssertEqual(timing.unattributed, 4)

        flow.timing = RequestTiming(requestEnd: 120, responseStart: 99, responseEnd: 100,
                                    connectStart: 101, tcpEstablished: 99, tlsEstablished: 98)
        XCTAssertTrue(RequestTimingWaterfall(flow).lanes.allSatisfy { $0.measurement == .unknown })
        XCTAssertEqual(RequestTimingWaterfall(flow).unattributed, 10)
    }

    func testTimingWaterfallHandlesElapsedOnlyFailurePendingAndZeroDuration() {
        var flow = TrafficFlow(id: "older", started: 100, ended: 110, status: 200)
        var timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.elapsed, 10)
        XCTAssertEqual(timing.unattributed, 10)
        XCTAssertTrue(timing.lanes.allSatisfy { $0.measurement == .unknown })

        flow.status = nil
        flow.error = "Connection failed"
        timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.unattributed, 10)

        flow.error = nil
        flow.ended = nil
        timing = RequestTimingWaterfall(flow)
        XCTAssertNil(timing.elapsed)
        XCTAssertNil(timing.gaps)
        XCTAssertNil(timing.unattributed)
        XCTAssertTrue(timing.lanes.allSatisfy { $0.measurement == .unknown })

        for invalid in [99, .infinity, -.infinity, .nan] as [Double] {
            flow.ended = invalid
            XCTAssertNil(RequestTimingWaterfall(flow).elapsed)
            XCTAssertNil(flow.milliseconds)
            XCTAssertEqual(flow.duration, "—")
        }
        flow.ended = 100
        flow.status = 200
        flow.timing = RequestTiming(requestEnd: 100, responseStart: 100, responseEnd: 100)
        timing = RequestTimingWaterfall(flow)
        XCTAssertEqual(timing.elapsed, 0)
        XCTAssertEqual(timing.unattributed, 0)
        XCTAssertEqual(timing.lanes[2].measurement, .measured(0...0, beganBeforeStart: false))
    }

    func testChunkedAndMalformedFramesRecover() throws {
        let encoded = try JSONEncoder().encode(response("order"))
        var reader = FrameReader()
        XCTAssertTrue(reader.feed(encoded.prefix(17)).isEmpty)
        let frames = reader.feed(encoded.dropFirst(17) + Data("\n{bad json}\n".utf8) + encoded + Data([10]))
        guard frames.count == 3, case .event(let event) = frames[0], case .invalid = frames[1],
              case .event = frames[2] else { return XCTFail("Expected event, invalid frame, and event") }
        XCTAssertEqual(event.response?.headers, [Header("Set-Cookie", "first"), Header("Set-Cookie", "second")])

        XCTAssertTrue(reader.feed(Data(repeating: 65, count: FrameReader.limit)).isEmpty)
        guard case .invalid? = reader.feed(Data([65])).first else { return XCTFail("Oversized frame accepted") }
        let recovered = reader.feed(Data([10]) + encoded + Data([10]))
        XCTAssertEqual(recovered.count, 1)
        guard case .event = recovered[0] else { return XCTFail("Frame reader did not recover") }
        XCTAssertFalse(reader.hasIncompleteFrame)
    }

    func testResponseTrailersFromTheEngineAreKeptAndShownAfterTheHeaders() throws {
        // The engine's response event for a gRPC call that failed after a 200 status.
        let frame = #"{"v":1,"type":"response","sessionID":"demo","flowID":"rpc","method":"POST","url":"http://localhost:8787/orders.Orders/Create","status":200,"response":{"headers":[["content-type","application/grpc"]],"trailers":[["grpc-status","13"],["grpc-message","internal"]],"body":{"kind":"empty","byteCount":0}}}"#
        var reader = FrameReader()
        guard case .event(let event)? = reader.feed(Data((frame + "\n").utf8)).first else { return XCTFail("Expected an event") }
        let store = store()
        store.apply([.event(event)], from: session)
        let trailers = [Header("grpc-status", "13"), Header("grpc-message", "internal")]
        XCTAssertEqual(store.flows["rpc"]?.response.trailers, trailers)
        // A later snapshot without trailers keeps them.
        store.apply([.event(FlowEvent(sessionID: session, type: .response, flowID: "rpc",
                                      response: .init(body: .init(kind: .empty))))], from: session)
        XCTAssertEqual(store.flows["rpc"]?.response.trailers, trailers)

        let payload = MessagePane.headerPayload([Header("content-type", "application/grpc")], truncated: false,
                                                     trailers: trailers, trailersTruncated: true)
        XCTAssertEqual(payload.string, "content-type: application/grpc\n\nTrailers\ngrpc-status: 13\ngrpc-message: internal\n\nTrailers truncated")
        XCTAssertEqual(payload.tokens.count, 3)
        XCTAssertEqual(MessagePane.headerPayload([Header("a", "b")], truncated: false).string, "a: b")
    }


    func testOneBatchFarOverTheRowLimitEvictsOldestFirstAndKeepsTheSelection() {
        let store = store(rowLimit: 100)
        func batch(_ range: Range<Int>) -> [EventFrame] {
            range.map { .event(.init(sessionID: session, type: .request, flowID: "row-\($0)", method: "GET",
                                     url: "http://localhost/orders/\($0)")) }
        }
        store.apply(batch(0..<100), from: session)
        store.selectedID = "row-3"
        store.apply(batch(100..<1_000), from: session)
        XCTAssertEqual(store.order, ["row-3"] + (901..<1_000).map { "row-\($0)" })
        XCTAssertEqual(store.evicted, 900)
        XCTAssertEqual(Set(store.flows.keys), Set(store.order))
        XCTAssertEqual(store.selectedID, "row-3")
    }

    func testReplayAddedAtDefaultRowLimitProtectsRootThenEvictsAndCancelsTogether() throws {
        let store = store()
        XCTAssertEqual(store.rowLimit, 5_000)
        XCTAssertEqual(store.storedLimit, 1_073_741_824)
        store.apply((0..<5_000).map { .event(.init(sessionID: session, type: .request,
            flowID: "row-\($0)", method: "GET", url: "https://parcel.test/\($0)", started: Double($0))) }, from: session)
        _ = store.upsert(.init(sessionID: session, type: .request, flowID: "retry", started: 5_000),
                         id: "retry", initial: TrafficFlow(id: "retry", isLocallySent: true, replayOf: "row-0"))
        store.replayJobs["retry"] = .init(responseBudget: 0)
        store.selectedID = "retry"
        #if DEBUG
        let probe = BusyPreview.ApplyProbe(clock: { .init(wall: 0, cpu: nil) })
        store.busyDiagnosticProbe = probe
        #endif
        store.apply([], from: session)
        #if DEBUG
        XCTAssertEqual(probe.phases.replayScans, 0)
        #endif
        XCTAssertEqual(store.order, ["row-0"] + (2..<5_000).map { "row-\($0)" } + ["retry"])
        XCTAssertEqual(store.selectedOriginal?.id, "row-0")
        // Repeated updates leave the original replay link intact.
        store.apply((0..<3).map { _ in .event(.init(sessionID: session, type: .response, flowID: "retry", status: 200)) }, from: session)
        store.selectedID = "row-4999"
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "next", started: 5_001))], from: session)
        XCTAssertEqual(store.order, (2..<5_000).map { "row-\($0)" } + ["next"])
        XCTAssertNil(store.flows["retry"])
        XCTAssertNil(store.replayJobs["retry"])
        #if DEBUG
        XCTAssertEqual(probe.phases.replayScans, 1)
        #endif
        XCTAssertEqual(store.evicted, 3)
        // Existing policy can recreate an evicted ID from a full late snapshot, without a replay link.
        store.apply([.event(.init(sessionID: session, type: .response, flowID: "retry", method: "GET",
                                 url: "https://parcel.test/late", started: 5_002, status: 200)),
                     .event(.init(sessionID: session, type: .request, flowID: "last", started: 5_003))], from: session)
        XCTAssertNil(store.flows["retry"]?.replayOf)
        XCTAssertEqual(store.evicted, 4)
        XCTAssertEqual(store.order.count, 5_000)
        XCTAssertNoThrow(try store.snapshot().validate())
    }

    func testReplayEvictionPreservesImportedOrderBeforeAndAfterRootAcrossRestoreAndRestart() throws {
        let store = store(rowLimit: 5)
        let root = TrafficFlow(id: "root", started: 30)
        let before = TrafficFlow(id: "before", started: 40, isLocallySent: true, replayOf: root.id)
        let after = TrafficFlow(id: "after", started: 10, isLocallySent: true, replayOf: root.id)
        let file = CaptureFile(flows: [before, TrafficFlow(id: "filler", started: 20), root, after,
                                      TrafficFlow(id: "selected", started: 50)],
                               selectedID: after.id, filter: "", scope: .all, evicted: 0, released: 0)
        try store.restore(file, name: "Unsorted.mitten")
        // A snapshot round trip must rebuild the replay bookkeeping as well as row order.
        try store.restore(store.snapshot(), name: "Roundtrip.mitten")
        store.begin(session, continuingCapture: true)
        func add(_ number: Int) {
            store.apply([.event(.init(sessionID: session, type: .request, flowID: "new-\(number)",
                                     started: 60 + Double(number)))], from: session)
        }
        add(1)
        XCTAssertEqual(store.order, ["filler", "root", "after", "selected", "new-1"])
        XCTAssertEqual(store.selectedOriginal?.id, "root")
        store.selectedID = "selected"
        add(2)
        add(3)
        XCTAssertEqual(store.order, ["selected", "new-1", "new-2", "new-3"])
        XCTAssertEqual(store.evicted, 4)
        XCTAssertNoThrow(try store.snapshot().validate(rowLimit: 5))
        store.reset()
        store.begin(session)
        _ = store.upsert(.init(sessionID: session, type: .request, flowID: "new-root", started: 1), id: "new-root")
        _ = store.upsert(.init(sessionID: session, type: .request, flowID: "new-retry", started: 2), id: "new-retry",
                         initial: TrafficFlow(id: "new-retry", isLocallySent: true, replayOf: "new-root"))
        store.begin("restart", rowsBeforeSetup: [])
        store.selectedID = nil
        store.apply((0..<5).map { .event(.init(sessionID: "restart", type: .request,
            flowID: "fresh-\($0)", started: 100 + Double($0))) }, from: "restart")
        XCTAssertEqual(store.order, (0..<5).map { "fresh-\($0)" })
        XCTAssertEqual(store.evicted, 2)
        XCTAssertNoThrow(try store.snapshot().validate(rowLimit: 5))
    }

    func testReusedReplayIDSurvivesEvictionOfItsFormerRoot() throws {
        let store = store(rowLimit: 3)
        let retry = TrafficFlow(id: "retry", isLocallySent: true, replayOf: "root")
        let sibling = TrafficFlow(id: "sibling", isLocallySent: true, replayOf: "root")
        let file = CaptureFile(flows: [retry, TrafficFlow(id: "root"), sibling],
                               selectedID: sibling.id, filter: "", scope: .all, evicted: 0, released: 0)
        try store.restore(file, name: "Replays.mitten")
        store.begin(session, continuingCapture: true)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "other"))], from: session)
        XCTAssertEqual(store.order, ["root", "sibling", "other"])
        store.selectedID = nil
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "retry"))], from: session)
        XCTAssertEqual(store.order, ["other", "retry"])
        XCTAssertEqual(store.evicted, 3)
        XCTAssertNoThrow(try store.snapshot().validate(rowLimit: 3))
    }

    func testURLPressureEvictsRootAndReplaysInEitherImportedOrder() throws {
        let url = "https://parcel.test/"
        for rootFirst in [true, false] {
            let store = FlowStore(rowLimit: 5, urlLimit: 3 * url.utf8.count)
            let root = TrafficFlow(id: "root", url: url)
            let replay = TrafficFlow(id: "retry", url: url, replayOf: root.id)
            let selected = TrafficFlow(id: "selected", url: url)
            try store.restore(CaptureFile(flows: rootFirst ? [root, replay, selected] : [replay, root, selected],
                                          selectedID: selected.id, filter: "", scope: .all, evicted: 0, released: 0),
                              name: "URL.mitten")
            store.begin(session, continuingCapture: true)
            store.apply([.event(.init(sessionID: session, type: .request, flowID: "new", url: url))], from: session)
            XCTAssertEqual(store.order, rootFirst ? ["selected", "new"] : ["root", "selected", "new"])
            XCTAssertEqual(store.evicted, rootFirst ? 2 : 1)
            XCTAssertEqual(store.urlBytes, store.order.count * url.utf8.count)
            XCTAssertNoThrow(try store.snapshot().validate(rowLimit: 5, urlLimit: 3 * url.utf8.count))
        }
    }


    func testMergesPartialAndDuplicateSnapshotsAcrossArrivalOrder() {
        let store = store()
        let late = FlowEvent(sessionID: session, type: .request, flowID: "order",
                             request: .init(body: .init(kind: .text, text: #"{"quantity":0}"#)))
        store.apply([.event(response("order")), .event(late), .event(response("order"))], from: session)
        let order = store.flows["order"]
        XCTAssertEqual(store.order, ["order"])
        XCTAssertEqual(order?.request.body?.text, #"{"quantity":0}"#)
        XCTAssertEqual(order?.response.headers?.count, 2)
        XCTAssertEqual(order?.origin?.pid, 101)
        XCTAssertEqual(order?.duration, "18 ms")
        XCTAssertEqual(order?.detailStatus, "422 Unprocessable Content")
        XCTAssertEqual(order?.urlParts.path, "/v1/orders?escape=%2F")

        store.apply([.event(.init(sessionID: session, type: .request, flowID: "earlier", started: 999)),
                     .event(.init(sessionID: session, type: .request, flowID: "later", started: 1001))], from: session)
        XCTAssertEqual(store.order, ["earlier", "order", "later"])
    }

    func testLateStartsKeepTimestampOrderAndInsertAfterTies() {
        let store = store()
        func request(_ id: String, started: Double?) -> EventFrame {
            .event(.init(sessionID: session, type: .request, flowID: id, started: started))
        }
        let newestFirst = TrafficTableSort(column: .arrival, ascending: false)
        store.apply([request("first", started: 1), request("future", started: 100)], from: session)
        XCTAssertEqual(TrafficTableSort.arrival.sorted(store.visibleRows).map(\.id), ["first", "future"])
        XCTAssertEqual(newestFirst.sorted(store.visibleRows).map(\.id), ["future", "first"])

        store.apply([request("pending", started: nil), request("equal-a", started: 3),
                     request("equal-b", started: 3)], from: session)
        XCTAssertEqual(store.order, ["first", "equal-a", "equal-b", "future", "pending"])
        store.selectedID = "first"

        store.apply([request("first", started: 3), request("pending", started: 2)], from: session)
        XCTAssertEqual(store.order, ["pending", "equal-a", "equal-b", "first", "future"])
        XCTAssertEqual(store.visibleRows.map(\.id), store.order)
        XCTAssertEqual(TrafficTableSort.arrival.sorted(store.visibleRows).map(\.id),
                       ["first", "future", "pending", "equal-a", "equal-b"])
        XCTAssertEqual(newestFirst.sorted(store.visibleRows).map(\.id), ["equal-b", "equal-a", "pending", "future", "first"])
        XCTAssertEqual(store.selected?.id, "first")
    }

    func testNaNStartPreservesFirstGreaterInsertion() {
        let store = store()
        let starts: [(String, Double)] = [("first", 1), ("later", 5), ("unknown", .nan), ("last", 10)]
        store.apply(starts.map { id, start in
            .event(.init(sessionID: session, type: .request, flowID: id, started: start))
        }, from: session)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "new", started: 3))], from: session)
        XCTAssertEqual(store.order, ["first", "new", "later", "unknown", "last"])
    }

    func testInsertionInRestoredCapturePreservesUnsortedFileOrder() throws {
        let store = store()
        let file = CaptureFile(flows: [
            TrafficFlow(id: "first", started: 10), TrafficFlow(id: "second", started: 30),
            TrafficFlow(id: "third", started: 20), TrafficFlow(id: "last", started: 40)
        ], selectedID: "second", filter: "", scope: .all, evicted: 0, released: 0)
        try store.restore(file, name: "Mixed.mitten")

        let event = FlowEvent(sessionID: session, type: .request, flowID: "new", started: 25)
        _ = store.upsert(event, id: "new")
        XCTAssertEqual(store.order, ["first", "new", "second", "third", "last"])
        XCTAssertEqual(store.selected?.id, "second")

        // During setup, local replays carry their original rows into the new capture.
        let beforeSetup = Set(store.order)
        for (index, original) in file.flows.enumerated() {
            let id = "replay-\(original.id)"
            let replay = TrafficFlow(id: id, isLocallySent: true, replayOf: original.id)
            let request = FlowEvent(sessionID: session, type: .request, flowID: id, started: 50 + Double(index))
            _ = store.upsert(request, id: id, initial: replay)
        }
        let replayIDs = file.flows.map { "replay-\($0.id)" }
        store.begin(session, rowsBeforeSetup: beforeSetup)
        XCTAssertEqual(store.order, ["first", "second", "third", "last"] + replayIDs)

        store.apply([.event(event)], from: session)
        let expected = ["first", "new", "second", "third", "last"] + replayIDs
        XCTAssertEqual(store.order, expected)

        store.end()
        store.begin(session, continuingCapture: true)
        var corrected = event
        corrected.started = 26
        store.apply([.event(corrected)], from: session)
        XCTAssertEqual(store.flows["new"]?.started, 26)
        XCTAssertEqual(store.order, expected)
    }

    func testFilterHidesAndRestoresSelectionByID() {
        let store = store()
        store.apply([.event(response("order")),
                     .event(.init(sessionID: session, type: .request, flowID: "pending", method: "GET")),
                     .event(.init(sessionID: session, type: .error, flowID: "error", reason: "Connection refused"))], from: session)
        store.selectedID = "order"
        store.setFilter("  PARCEL    Failed localhost POST")
        XCTAssertEqual(store.visibleRows.map(\.id), ["order"])
        store.setFilter("pending")
        XCTAssertEqual(store.visibleRows.map(\.id), ["pending"])
        XCTAssertNil(store.selected)
        store.setFilter("")
        XCTAssertEqual(store.selected?.id, "order")
        store.setFilter("failed")
        XCTAssertEqual(Set(store.visibleRows.map(\.id)), ["order", "error"])
    }

    func testFlowNoteEditsLatestRetainedRowWithoutChangingRetentionOrSearch() throws {
        let store = store(rowLimit: 2, previewLimit: 16)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "order"))], from: session)
        store.selectedID = "order"
        let draft = try XCTUnwrap(store.noteTarget(for: "order"))

        let body = BodyPreview(kind: .text, text: #"{"late":true}"#)
        store.apply([.event(response("order", body: body))], from: session)
        store.setFilter("note-sentinel")
        XCTAssertNil(store.noteTarget(for: "order"))
        let note = "  note-sentinel\r\n cafe\u{301} 📦  "
        try store.applyNote(note, to: draft)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "order")
        store.setFilter("")
        XCTAssertEqual(store.selected?.response.body, body)
        XCTAssertEqual(store.selected?.status, 422)
        XCTAssertEqual(store.selected?.note.map { Data($0.utf8) }, Data(note.utf8))
        XCTAssertEqual(store.mountedInspectorFlow?.note, note)
        let normalized = note.precomposedStringWithCanonicalMapping
        try store.applyNote(normalized, to: draft)
        XCTAssertEqual(store.selected?.note.map { Data($0.utf8) }, Data(normalized.utf8))

        let limit = String(repeating: "📦", count: TrafficFlow.noteByteLimit / 4)
        try store.applyNote(limit, to: draft)
        XCTAssertThrowsError(try store.applyNote(limit + "📦", to: draft)) { error in
            XCTAssertEqual(error as? FlowStore.NoteError, .tooLong)
        }
        XCTAssertEqual(store.selected?.note, limit)
        try store.applyNote(" \n\t ", to: draft)
        XCTAssertNil(store.selected?.note)
        try store.applyNote(note, to: draft)
        store.selectedID = nil
        store.apply([.event(response("same-url", body: .init(kind: .text, text: String(repeating: "x", count: 16))))], from: session)
        XCTAssertEqual(store.flows["order"]?.response.body?.kind, .released)
        XCTAssertEqual(store.flows["order"]?.note, note)
        XCTAssertNil(store.flows["same-url"]?.note)
        store.selectedID = "order"
        XCTAssertThrowsError(try store.applyNote("stale", to: draft))
        store.selectedID = "same-url"
        store.apply([.event(response("new"))], from: session)
        XCTAssertNil(store.flows["order"])
    }

    func testFlowNoteTargetCannotEditReplacementOrDiscardedTunnel() throws {
        let store = store()
        let event = FlowEvent(sessionID: session, type: .tunnel, flowID: "tunnel", state: "open", key: "parcel.test")
        store.apply([.event(event)], from: session)
        store.selectedID = "tunnel"
        let draft = try XCTUnwrap(store.noteTarget(for: "tunnel"))
        try store.applyNote("Tunnel note", to: draft)
        store.end()
        XCTAssertEqual(store.selected?.note, "Tunnel note")
        XCTAssertTrue(store.selected?.interrupted == true)

        store.begin(session)
        store.apply([.event(event)], from: session)
        store.selectedID = "tunnel"
        XCTAssertThrowsError(try store.applyNote("stale replacement", to: draft))
        XCTAssertNil(store.selected?.note)
        let newDraft = try XCTUnwrap(store.noteTarget(for: "tunnel"))
        var discarded = event
        discarded.state = "discard"
        store.apply([.event(discarded)], from: session)
        XCTAssertFalse(store.canApplyNote(to: newDraft))
        XCTAssertThrowsError(try store.applyNote("stale tunnel", to: newDraft))
    }

    func testFieldFiltersUseMetadataRatherThanURLOrStatusText() {
        let store = store()
        var decoy = response("decoy")
        decoy.url = "https://api.parcel.test/localhost/POST/422?status=4xx"
        decoy.method = "GET"
        decoy.status = 200
        decoy.statusReason = "422 is only text"
        decoy.origin = .testApp("Parcel", pid: 100)
        store.apply([.event(response("order")), .event(decoy)], from: session)
        for query in ["host:LOCALHOST", "method:post", "status:422", "STATUS:4XX",
                      "app:\"parcel helper\"", "host:localhost method:POST status:4xx failed orders"] {
            store.setFilter(query)
            XCTAssertEqual(store.visibleRows.map(\.id), ["order"], query)
        }
        for query in ["localhost", "422", "POST", "app:parcel"] {
            store.setFilter(query)
            XCTAssertEqual(store.visibleRows.count, 2, query)
        }
        for query in ["host:orders", "host:8787", "method:POS", "status:42", "status:22",
                      "status:4x", "status:4xxx", "status:abc", "status:099", "status:200 status:422",
                      "app:localhost", "host:localhost status:2xx"] {
            store.setFilter(query)
            XCTAssertTrue(store.visibleRows.isEmpty, query)
        }
    }

    func testHostFilterExcludesUserInfoPortPathAndQuery() {
        let store = store()
        let urls = ["https://localhost@api.parcel.test:422/path/localhost?host=localhost",
                    "http://LOCALHOST:8787/orders", "http://[::1]:8787/orders", "not a URL/localhost"]
        store.apply(urls.enumerated().map { index, url in
            .event(.init(sessionID: session, type: .request, flowID: "\(index)", url: url))
        }, from: session)
        for (query, ids) in [("host:localhost", ["1"]), ("host:api.parcel.test", ["0"]),
                             ("host:[::1]", ["2"]), ("host:422", []), ("host:orders", [])] {
            store.setFilter(query)
            XCTAssertEqual(store.visibleRows.map(\.id), ids, query)
        }
    }

    func testQueryTypingQuotesUnknownFieldsAndWhitespace() {
        let store = store()
        var event = response("order")
        event.url = "http://localhost:8787/orders?tag=custom:blue"
        store.apply([.event(event)], from: session)
        for query in ["", " \t\n ", "host:", "app:\"\" method: status:"] {
            store.setFilter(query)
            XCTAssertFalse(store.hasFilter, query)
            XCTAssertEqual(store.visibleRows.map(\.id), ["order"], query)
        }
        for query in [#"app:"Parcel Helper" status:422"#, #"app:"Parcel Hel"#,
                      #"app:"Parcel Helper" host:"#, "custom:blue", "http://localhost:8787",
                      "app:Parcel\tmethod:POST\nstatus:4xx", #""Unprocessable Content""#] {
            store.setFilter(query)
            XCTAssertTrue(store.hasFilter, query)
            XCTAssertEqual(store.visibleRows.map(\.id), ["order"], query)
        }
        for query in ["custom:red", #"app:"Parcel Missing""#, "status:4", "method:P"] {
            store.setFilter(query)
            XCTAssertTrue(store.visibleRows.isEmpty, query)
        }
    }

    func testHostFilterMatchesInternationalizedHostInWireAndUnicodeForms() {
        let store = store()
        let urls = ["https://xn--bcher-kva.example/orders", "https://bücher.example/orders",
                    "https://other.example/xn--bcher-kva.example/bücher.example"]
        store.apply(urls.enumerated().map { index, url in
            .event(.init(sessionID: session, type: .request, flowID: "\(index)", url: url))
        }, from: session)
        for query in ["host:xn--bcher-kva.example", "host:BÜCHER.example"] {
            store.setFilter(query)
            XCTAssertEqual(store.visibleRows.map(\.id), ["0", "1"], query)
        }
    }

    func testQuotedFieldSyntaxRemainsLiteralFreeText() {
        let store = store()
        var literal = response("literal")
        literal.url = "http://localhost/v1/status:422"
        literal.status = 200
        store.apply([.event(response("order")), .event(literal)], from: session)
        for query in [#""status:422""#, #""status:422" status:200"#, #"host:"localhost" "status:422""#] {
            store.setFilter(query)
            XCTAssertEqual(store.visibleRows.map(\.id), ["literal"], query)
        }
        store.setFilter(#"status:"422""#)
        XCTAssertEqual(store.visibleRows.map(\.id), ["order"])
    }

    func testAppFilterUsesUnicodeCaseInsensitiveMatching() {
        let store = FlowStore()
        store.begin(session)
        var order = response("order")
        order.origin = .testApp("Φως Helper", pid: 101)
        store.apply([.event(order),
                     .event(.init(sessionID: session, type: .request, flowID: "root", origin: .testApp("Φως", pid: 100)))],
                    from: session)
        store.setFilter("app:ΦΩΣ")
        XCTAssertEqual(store.visibleRows.map(\.id), ["order", "root"])
        store.setFilter(#"app:"ΦΩΣ HELPER""#)
        XCTAssertEqual(store.visibleRows.map(\.id), ["order"])
    }

    func testFilteredPendingResponseAndSelectionReconcileOnEveryUpdate() {
        let store = store()
        store.apply([.event(response("selected"))], from: session)
        store.selectedID = "selected"
        store.setFilter("host:localhost method:POST status:4xx")
        let request = FlowEvent(sessionID: session, type: .request, flowID: "incoming", method: "POST",
                                url: "http://localhost:8787/orders", started: 1001)
        store.apply([.event(request)], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["selected"])
        XCTAssertEqual(store.selected?.id, "selected")
        let reply = FlowEvent(sessionID: session, type: .response, flowID: "incoming", ended: 1002,
                              status: 422, statusReason: "Unprocessable Content")
        store.apply([.event(reply)], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["selected", "incoming"])
        XCTAssertEqual(store.selected?.id, "selected")
        store.selectedID = "incoming"
        store.apply([.event(reply)], from: session)
        XCTAssertEqual(store.selected?.status, 422)
        var correction = reply
        correction.status = 200
        store.apply([.event(correction)], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["selected"])
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.selectedID, "incoming")
        store.setFilter("")
        XCTAssertEqual(store.visibleRows.count, 2)
        XCTAssertEqual(store.selected?.id, "incoming")
        XCTAssertEqual(store.selected?.status, 200)

        store.setFilter("app:\"Parcel Helper\" method:DELETE")
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "incoming",
                                 method: "DELETE", origin: .testApp("Parcel Helper", pid: 101)))], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["incoming"])
        XCTAssertEqual(store.selected?.id, "incoming")
    }

    func testStatusFiltersExcludePendingErrorsAndInterruptedRequests() {
        let store = store()
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "pending",
                                 url: "http://localhost/422")),
                     .event(.init(sessionID: session, type: .error, flowID: "error", reason: "422"))], from: session)
        store.setFilter("status:422")
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.end()
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.setFilter("422")
        XCTAssertEqual(store.visibleRows.count, 2)
    }

    func testParcelFixtureCombinesFieldsAndFreeText() {
        let store = FlowStore()
        PreviewFixture.seed(store)
        for query in ["host:localhost method:POST status:4xx", "app:Parcel status:422 orders failed",
                      "status:4xx status:422"] {
            store.setFilter(query)
            XCTAssertEqual(store.visibleRows.map(\.id), ["order-17", "parcel-22"], query)
            XCTAssertEqual(store.selected?.id, "order-17")
        }
        store.setFilter("host:api.parcel.test status:5xx inventory")
        XCTAssertEqual(store.visibleRows.map(\.id), ["parcel-10", "parcel-30"])
        XCTAssertNil(store.selected)
        store.setFilter("")
        XCTAssertEqual(store.visibleRows.count, 40)
        XCTAssertEqual(store.selected?.id, "order-17")
    }

    func testMetadataFilterRechecksScopeAfterLiveHostChangesAndReveal() throws {
        let store = store()
        func request(_ id: String, host: String) -> EventFrame {
            .event(.init(sessionID: session, type: .request, flowID: id, method: "POST", url: "https://\(host)/orders"))
        }
        store.apply([request("first", host: "one.test"), request("second", host: "two.test")], from: session)
        store.setFilter("method:POST orders")
        store.setScope(try XCTUnwrap(TrafficScope.domain("https://one.test")))
        XCTAssertEqual(store.visibleRows.map(\.id), ["first"])

        store.apply([request("first", host: "two.test"), request("second", host: "one.test")], from: session)
        XCTAssertEqual(store.visibleRows.map(\.id), ["second"])

        store.selectOriginal("first")
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.filter, "method:POST orders")
        XCTAssertEqual(store.visibleRows.map(\.id), ["first", "second"])
        XCTAssertEqual(store.selected?.id, "first")
    }

    func testBusyFixtureKeepsFilteredSelectionAndRestoresRetainedRows() {
        let store = FlowStore(rowLimit: 100, previewLimit: 8 * BodyPreview.limit)
        PreviewFixture.seed(store)
        // Reject most rows by status before looking up app names and parsing URLs on every batch.
        store.setFilter("status:4xx app:Parcel host:localhost method:POST orders")
        for batch in 0..<24 {
            let frames = (0..<5).flatMap { PreviewFixture.events(for: 40 + batch * 5 + $0, withLargeBody: true) }
            store.apply(frames, from: PreviewFixture.session)
            XCTAssertEqual(store.selected?.id, "order-17")
        }
        XCTAssertEqual(store.order.count, 100)
        XCTAssertEqual(store.evicted, 60)
        XCTAssertGreaterThan(store.released, 0)
        XCTAssertLessThanOrEqual(store.previewBytes, store.previewLimit)
        let expected = store.order.filter { id in
            guard let flow = store.flows[id] else { return false }
            return flow.status == 422 && flow.method == "POST" && flow.urlParts.host == "localhost:8787"
        }
        XCTAssertEqual(store.visibleRows.map(\.id), expected)
        XCTAssertGreaterThan(expected.count, 1)
        let incremental = store.visibleRows
        store.setFilter("")
        XCTAssertEqual(store.visibleRows.count, 100)
        store.setFilter("app:Parcel host:localhost method:POST status:4xx orders")
        XCTAssertEqual(store.visibleRows, incremental)
        XCTAssertEqual(store.selected?.id, "order-17")
    }

    func testStaleSessionDiagnosticsAndStop() {
        let store = store()
        store.apply([.invalid, .event(.init(sessionID: "stale", type: .request, flowID: "old"))], from: "stale")
        store.apply([.invalid, .event(.init(sessionID: "stale", type: .request, flowID: "old")),
                     .event(.init(sessionID: session, type: .diagnostic, category: "clientTLS", host: "localhost")),
                     .event(.init(sessionID: session, type: .request, flowID: "pending"))], from: session)
        XCTAssertEqual(store.order, ["pending"])
        XCTAssertEqual(store.malformed, 1)
        XCTAssertEqual(store.diagnostics, ["clientTLS": 1])
        XCTAssertEqual(store.latestTLSHost, "localhost")
        store.selectedID = "pending"
        store.end()
        store.apply([.event(response("pending"))], from: session)
        XCTAssertEqual(store.selected?.statusText, "Interrupted")
        XCTAssertEqual(store.presentationID, session)
    }

    func testBoundsKeepSelectedRowAndReleaseOlderBodies() {
        let store = store(rowLimit: 3, previewLimit: 6)
        store.apply([.event(response("selected", body: .init(kind: .text, text: "123")))], from: session)
        store.selectedID = "selected"
        for id in ["a", "b", "c", "d"] {
            store.apply([.event(response(id, body: .init(kind: .text, text: "abc")))], from: session)
        }
        XCTAssertEqual(store.order, ["selected", "c", "d"])
        XCTAssertEqual(store.evicted, 2)
        XCTAssertEqual(store.selected?.response.body?.text, "123")
        XCTAssertEqual(store.flows["c"]?.response.body?.label, "Preview released")
        XCTAssertEqual(store.previewBytes, 6)
        XCTAssertEqual(store.released, 3)
    }

    func testPreviewReleaseTracksReplacementsAfterUnorderedRestoreAndSelectionChanges() throws {
        let store = store(rowLimit: 8, previewLimit: 12)
        var root = TrafficFlow(id: "root", started: 30, status: 200)
        root.request.body = .init(kind: .text, text: "é!") // Three UTF-8 bytes.
        root.response.body = .init(kind: .text, text: "abc")
        var selected = TrafficFlow(id: "selected", started: 20, status: 200, replayOf: root.id)
        selected.response.body = .init(kind: .text, text: "sel")
        var spent = TrafficFlow(id: "spent", started: 40, status: 200)
        spent.response.body = .init(kind: .released)
        var other = TrafficFlow(id: "other", started: 10, status: 200)
        other.response.body = .init(kind: .text, text: "old")
        let file = CaptureFile(target: nil, flows: [spent, root, selected, other], selectedID: selected.id,
                               filter: "", scope: .all, evicted: 0, released: 7)
        try store.restore(file, name: "unordered.mitten")

        func apply(_ id: String, request: BodyPreview? = nil, response: BodyPreview) {
            _ = store.upsert(.init(sessionID: session, type: .response, flowID: id, status: 200,
                                    request: request.map { .init(body: $0) }, response: .init(body: response)), id: id)
            store.enforceLimits()
            store.refilter()
        }
        apply("new", response: .init(kind: .text, text: "new"))
        XCTAssertEqual(store.flows["other"]?.response.body?.kind, .released)
        XCTAssertEqual(store.flows["root"]?.request.body?.text, "é!")
        XCTAssertEqual(store.selected?.response.body?.text, "sel")
        XCTAssertEqual(store.released, 8)
        // A late final body on a spent row must regain its original position in the release order.
        apply("spent", response: .init(kind: .text, text: "again"))
        XCTAssertEqual(store.flows["spent"]?.response.body?.kind, .released)
        XCTAssertEqual(store.released, 9)
        apply("other", request: .init(kind: .text, text: "req"), response: .init(kind: .empty))
        XCTAssertEqual(store.flows["other"]?.request.body?.kind, .released)
        XCTAssertEqual(store.released, 10)
        XCTAssertEqual(store.previewBytes, 12)

        store.selectedID = "other"
        apply("root", response: .init(kind: .text, text: "abcdef"))
        XCTAssertEqual(store.flows["root"]?.request.body?.kind, .released)
        XCTAssertEqual(store.flows["root"]?.response.body?.kind, .released)
        XCTAssertEqual(store.previewBytes, 6)
        XCTAssertEqual(store.released, 12)
        store.setFilter("body:abcdef")
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.setFilter("body:sel")
        XCTAssertEqual(store.visibleRows.map(\.id), ["selected"])
        XCTAssertNoThrow(try store.snapshot().validate(rowLimit: 8, previewLimit: 12))

        // Reset and restore must rebuild eligibility even when the same IDs are reused.
        store.reset()
        try store.restore(file, name: "again.mitten")
        apply("new", response: .init(kind: .text, text: "new"))
        XCTAssertEqual(store.flows["other"]?.response.body?.kind, .released)
        XCTAssertEqual(store.previewBytes, 12)
        XCTAssertEqual(store.released, 8)
    }

    func testPreviewReleaseFallsBackToSelectedThenReplayRoot() {
        let store = store(previewLimit: 6)
        _ = store.upsert(response("root", body: .init(kind: .text, text: "root")), id: "root")
        _ = store.upsert(response("selected", body: .init(kind: .text, text: "selected")), id: "selected",
                         initial: TrafficFlow(id: "selected", replayOf: "root"))
        store.selectedID = "selected"
        store.enforceLimits()
        XCTAssertEqual(store.flows["selected"]?.response.body?.kind, .released)
        XCTAssertEqual(store.flows["root"]?.response.body?.text, "root")
        XCTAssertEqual(store.previewBytes, 4)
        XCTAssertEqual(store.released, 1)
        _ = store.upsert(response("root", body: .init(kind: .text, text: "oversized root")), id: "root")
        store.enforceLimits()
        XCTAssertEqual(store.flows["root"]?.response.body?.kind, .released)
        XCTAssertEqual(store.previewBytes, 0)
        XCTAssertEqual(store.released, 2)
    }

    func testRenderingLabelsAndJSONFallback() {
        XCTAssertEqual(BodyPreview(kind: .empty).label, "Empty body")
        XCTAssertEqual(BodyPreview(kind: .binary, byteCount: 16).label, "Binary body · 16 bytes")
        XCTAssertEqual(BodyPreview(kind: .unavailable).label, "Body preview unavailable")
        let json = BodyPreview(kind: .text, text: #"{"quantity":0}"#)
        let rendered = FormattedPayload.format(json, raw: false)
        XCTAssertTrue(rendered.string.contains("\n"))
        XCTAssertEqual(rendered.tokens.map(\.kind), [.key, .literal])
        XCTAssertEqual(FormattedPayload.format(json, raw: true).string, json.text)
        let malformed = BodyPreview(kind: .text, text: "{oops}\u{1b}")
        XCTAssertEqual(FormattedPayload.format(malformed, raw: false).string, "{oops}\\u001B")
        let truncated = BodyPreview(kind: .text, text: json.text, truncated: true)
        XCTAssertEqual(truncated.label, "Preview truncated")
        XCTAssertEqual(FormattedPayload.format(truncated, raw: false).string, json.text)
    }

    func testBatchedFlowsKeepCapsAndSelection() {
        let store = store(rowLimit: 20, previewLimit: 32 * 1024)
        store.apply([.event(response("selected"))], from: session)
        store.selectedID = "selected"
        let payload = String(repeating: "a", count: 4 * 1024)
        for batch in 0..<6 {
            let frames = (0..<5).flatMap { index -> [EventFrame] in
                let id = "\(batch)-\(index)"
                return [.event(.init(sessionID: session, type: .request, flowID: id,
                                      request: .init(body: .init(kind: .text, text: payload)))),
                        .event(response(id, body: .init(kind: .text, text: payload)))]
            }
            store.apply(frames, from: session)
        }
        XCTAssertEqual(store.order.count, 20)
        XCTAssertEqual(store.evicted, 11)
        XCTAssertEqual(store.selected?.id, "selected")
        XCTAssertGreaterThan(store.released, 0)
        XCTAssertLessThanOrEqual(store.previewBytes, 32 * 1024)
    }
    func testFormattingPreservesLargeIntegersAndDuplicateKeys() {
        let large = "12345678901234567890123456789012345678901234567890"
        let original = """
        {"quantity":\(large),"quantity":-0.00e+10,"escape":"\\u0041","empty":[]}
        """
        let formatted = FormattedPayload.format(BodyPreview(kind: .text, text: original), raw: false)
        XCTAssertTrue(formatted.string.contains("\n"), formatted.string)
        XCTAssertTrue(formatted.string.contains(large))
        XCTAssertTrue(formatted.string.contains("-0.00e+10"))
        XCTAssertTrue(formatted.string.contains(#""\u0041""#))
        XCTAssertEqual(formatted.string.components(separatedBy: #""quantity""#).count, 3)
    }

    func testLongURLRemainsCopyableUnlessMarkedIncomplete() {
        let store = FlowStore(urlLimit: 30_000)
        store.begin(session)
        let original = "http://localhost/v1/orders?key=" + String(repeating: "a", count: 18_000) + "%2F"
        let short = String(original.prefix(16_384))
        let request = FlowEvent(sessionID: session, type: .request, flowID: "first", url: original)
        let response = FlowEvent(sessionID: session, type: .response, flowID: "first",
                                 url: short, urlTruncated: true, status: 200)
        let truncated = FlowEvent(sessionID: session, type: .request, flowID: "second",
                                  url: short, urlTruncated: true)
        store.apply([.event(request), .event(response)], from: session)
        store.selectedID = "first"
        XCTAssertEqual(store.selected?.copyableURL, original)
        store.apply([.event(truncated)], from: session)
        XCTAssertEqual(store.order, ["first"])
        store.selectedID = nil
        store.apply([.event(truncated)], from: session)
        store.selectedID = "second"
        XCTAssertEqual(store.selected?.url, short)
        XCTAssertNil(store.selected?.copyableURL)
        XCTAssertLessThanOrEqual(store.urlBytes, 30_000)
    }

    func testEventSocketBoundsBatchesWhenMainThreadStalls() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let ended = expectation(description: "socket reports overload")
        let writerFinished = DispatchSemaphore(value: 0)
        let message = MessageSnapshot(body: BodyPreview(kind: .text, text: String(repeating: "a", count: 60 * 1024)))
        let event = FlowEvent(sessionID: session, type: .request, flowID: "load", request: message)
        let wire = try JSONEncoder().encode(event) + Data([10])
        var deliveries = 0
        var accepted = 0
        socket.start { batch, reason in
            deliveries += 1
            accepted += batch.count
            XCTAssertLessThanOrEqual(batch.count * wire.count, EventSocket.batchByteLimit)
            if let reason {
                XCTAssertEqual(reason, .overflow)
                ended.fulfill()
            }
        }

        let path = socket.path
        Task.detached(priority: .userInitiated) {
            defer { writerFinished.signal() }
            guard let writer = try? PreviewFixture.openWriter(path) else { return }
            defer { try? writer.close() }
            for _ in 0..<200 {
                do {
                    try writer.write(contentsOf: wire)
                } catch {
                    break
                }
            }
        }

        // Simulate SwiftUI being busy. The peer must be able to finish without a main-queue drain.
        XCTAssertEqual(writerFinished.wait(timeout: .now() + 4), .success)
        await fulfillment(of: [ended], timeout: 4)
        XCTAssertEqual(deliveries, 2)
        XCTAssertGreaterThan(accepted, 0)
        XCTAssertLessThanOrEqual(accepted * wire.count, EventSocket.batchByteLimit * 2)
    }

    func testAHeaderlessIPv6RequestRowsWithItsAddress() throws {
        // The engine records a request without Host to [::1]:8080 with brackets (Tests/test_bridge.py).
        let url = "http://[::1]:8080/headerless?q=1"
        let store = FlowStore()
        store.begin("ipv6")
        store.apply([.event(FlowEvent(sessionID: "ipv6", type: .request, flowID: "f", method: "GET", url: url, started: 1))], from: "ipv6")
        let row = store.visibleRows.first
        XCTAssertEqual(row?.host, "[::1]:8080")
        XCTAssertEqual(row?.path, "/headerless?q=1")
        // The same domain as a request that sends Host: [::1]:8080.
        XCTAssertEqual(store.flows["f"]?.domainScope?.key, "[::1]")
        XCTAssertEqual(TrafficScope.domain("http://[::1]:9090/other"), store.flows["f"]?.domainScope)
        XCTAssertEqual(store.flows["f"]?.copyableURL, url)
    }
}
