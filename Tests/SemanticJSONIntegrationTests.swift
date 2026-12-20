import XCTest
@testable import Mitten

@MainActor
final class SemanticJSONIntegrationTests: XCTestCase {
    func testParcelReplayComparesEachSideAndKeepsTextIntact() async throws {
        let capture = CaptureSession()
        try capture.openParcelSample(rememberFirstUse: false)
        let store = capture.store
        store.selectedID = "parcel-order-replay"
        let pair = try XCTUnwrap(ResponseComparison(replay: XCTUnwrap(store.selected), in: store))
        let quantity = SemanticJSONDiff.Change(path: "$.quantity", original: "0", replay: "12")
        let requests = pair.bodies(for: .requests)
        let result = try await requests.compareJSON()
        XCTAssertEqual(result, .changes([quantity]))
        let excluded = try await requests.compareJSON(excluding: ["$.quantity"])
        XCTAssertEqual(excluded, .changes([]))
        guard case .changed(let lines) = try await requests.compare() else { return XCTFail("Missing text diff") }
        XCTAssertEqual(lines.first?.original?.changed, "0")
        XCTAssertEqual(lines.first?.replay?.changed, "12")

        let responses = try await pair.bodies(for: .responses).compareJSON()
        guard case .changes(let changes) = responses else { return XCTFail("Missing JSON diff") }
        XCTAssertEqual(changes.count, 3)
        XCTAssertTrue(changes.contains(quantity))
        XCTAssertTrue(changes.contains(.init(path: "$.error", original: #""quantity must be positive""#, replay: nil)))
        XCTAssertTrue(changes.contains(.init(path: "$.order", original: nil, replay: #""accepted""#)))
        XCTAssertEqual(store.selectedID, "parcel-order-replay")
    }

    func testIndependentParcelRowsDistinguishNullFromAbsenceAndRefusePartialJSON() async throws {
        for partial in [false, true] {
            let store = FlowStore()
            store.begin(PreviewFixture.session)
            PreviewFixture.seedComparison(store, partial: partial, json: true)
            store.setResponseBaseline(.init(presentationID: PreviewFixture.session, flowID: PreviewFixture.baselinePreviewID))
            store.selectedID = PreviewFixture.comparisonPreviewID
            store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
            let pair = try XCTUnwrap(store.baselineComparison?.responses)
            let request = try await pair.bodies(for: .requests).compareJSON(excluding: ["$.timestamp"])
            let response = try await pair.bodies(for: .responses).compareJSON(excluding: ["$.timestamp"])
            if partial {
                // The fixture deliberately contains syntactically valid previews marked truncated.
                guard case .unavailable(_, "Request body truncated") = request,
                      case .unavailable(_, "Body truncated") = response else {
                    return XCTFail("A valid prefix must never stand in for complete JSON")
                }
                continue
            }
            XCTAssertEqual(request, .changes([.init(path: "$.items[0].quantity", original: "0", replay: "12")]))
            guard case .changes(let changes) = response else { return XCTFail("Missing response comparison") }
            XCTAssertEqual(changes.count, 3)
            XCTAssertTrue(changes.contains(.init(path: "$.order", original: "null", replay: "18")))
            XCTAssertTrue(changes.contains(.init(path: "$.tracking", original: nil, replay: "null")))
            XCTAssertTrue(changes.contains(.init(path: "$.error", original: #""Invalid quantity""#, replay: nil)))
        }
    }

    func testHARResponseProvenanceAndInterruptedStorageOverrideValidJSON() async throws {
        let retained = BodyPreview(kind: .text, text: "null", truncated: false, mime: "application/json")
        let flow = TrafficFlow(id: "ordinary", status: 200, response: .init(body: retained))
        var archived = flow
        archived.response.harBody = .text
        let store = FlowStore()
        let imported = ResponseComparison(.baseline, before: archived, after: flow, in: store)
        XCTAssertTrue(imported.original.isHARRepresentation)
        XCTAssertFalse(imported.replay.isHARRepresentation)
        XCTAssertNotEqual(imported.original, imported.replay)

        var interrupted = flow
        interrupted.response.stored = .init(bytes: 4, complete: false, reason: .interrupted)
        let incomplete = ResponseComparison(.baseline, before: interrupted, after: flow, in: store)
        guard case .unavailable("Response interrupted", _) = try await incomplete.bodies.compareJSON() else {
            return XCTFail("An interrupted response cannot establish a match")
        }
    }

    func testLateCompressedBodyReplacesPreviewUntilReleaseAndEviction() async throws {
        let spool = try SpoolFixture(self).spool()
        let store = FlowStore(rowLimit: 2)
        store.begin(spool.id, bodies: spool)
        defer { store.discardBodiesNow() }
        func response(_ id: String, partial: Bool = false) -> EventFrame {
            .event(.init(sessionID: spool.id, type: .response, flowID: id, method: "GET",
                         url: "https://parcel.test/\(id)", status: 200,
                         response: .init(headers: [Header("Content-Type", "application/json")],
                                         body: .init(kind: .text, text: #"{"quantity":12.0}"#, truncated: partial))))
        }
        store.apply([response("first", partial: true), response("second")], from: spool.id)
        store.setResponseBaseline(.init(presentationID: spool.id, flowID: "first"))
        store.selectedID = "second"
        store.compareWithBaseline(try XCTUnwrap(store.selectedResponseReference))
        let initial = try XCTUnwrap(store.baselineComparison)
        guard case .unavailable = try await initial.responses.bodies.compareJSON() else {
            return XCTFail("Used truncated JSON")
        }
        // A gzip member containing {"quantity":12}.
        let wire = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/6tWKixNzCvJLKlUsjI0qgUAkN6VMg8AAAA="))
        let record = try spool.keep(wire, "first", encoding: "gzip")
        store.apply([.event(.init(sessionID: spool.id, type: .stored, bodies: [record]))], from: spool.id)
        let current = try XCTUnwrap(store.baselineComparison)
        XCTAssertEqual(current.pair, initial.pair)
        XCTAssertFalse(store.isCurrentBaselineComparison(initial.pair, bodies: initial.responses.bodies))
        let result = try await current.responses.bodies.compareJSON()
        XCTAssertEqual(result, .changes([]))
        guard case .changed = try await current.responses.bodies.compare() else { return XCTFail("Expected different text") }

        store.apply([.event(.init(sessionID: spool.id, type: .diagnostic, category: "spoolDiscarded"))], from: spool.id)
        XCTAssertFalse(store.isCurrentBaselineComparison(current.pair, bodies: current.responses.bodies))
        let released = try XCTUnwrap(store.baselineComparison)
        guard case .unavailable = try await released.responses.bodies.compareJSON() else {
            return XCTFail("Reused released body")
        }
        store.apply([response("third")], from: spool.id)
        XCTAssertNil(store.baselineComparison)
        XCTAssertEqual(store.responseBaseline, .evicted)
        XCTAssertEqual(store.selectedID, "second")
    }
}
