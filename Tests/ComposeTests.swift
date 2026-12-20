import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ComposeTests: XCTestCase {
    private func waitForResponse(_ store: FlowStore, _ id: String) async throws -> TrafficFlow {
        await eventually("the response to \(id)", timeout: .seconds(5)) { store.flows[id]?.isPending != true }
        return try XCTUnwrap(store.flows[id])
    }

    func testBlankDraftAndInvalidSendsDoNotCreatePresentation() throws {
        let store = FlowStore()
        var draft = ReplayDraft()
        XCTAssertNil(draft.originalID)
        XCTAssertEqual(draft.method, "GET")
        XCTAssertEqual(draft.url, "")
        XCTAssertEqual(draft.headers, "")
        XCTAssertEqual(draft.body, "")
        XCTAssertThrowsError(try store.sendRequest(draft))
        draft.url = "http://127.0.0.1:1/"
        draft.method = "POST"
        draft.body = "body without content type"
        XCTAssertThrowsError(try store.sendRequest(draft))
        draft.headers = "Content-Type: text/plain"
        draft.body = String(repeating: "x", count: BodyPreview.limit + 1)
        XCTAssertThrowsError(try store.sendRequest(draft))
        XCTAssertNil(store.presentationID)
        XCTAssertNil(store.sessionID)
        XCTAssertNil(store.target)
        XCTAssertTrue(store.order.isEmpty)
        XCTAssertTrue(store.appEntries.isEmpty)
    }

    func testComposeAgainstParcelThenEditAndResend() async throws {
        let base = try PythonOrigin.start("replay_origin.py", in: self)
        func received() async throws -> [[String: String]] {
            var check = ReplayDraft()
            check.url = base + "/requests"
            let request = try check.prepared()
            let text: String? = await withCheckedContinuation { continuation in
                ReplayTransport { snapshot, _, _, _ in continuation.resume(returning: snapshot.body?.text) }.send(request)
            }
            return try JSONDecoder().decode([[String: String]].self, from: Data(try XCTUnwrap(text).utf8))
        }

        let store = FlowStore()
        var draft: ReplayDraft? = ReplayDraft()
        draft?.url = base + "/v1/orders"
        draft?.method = "POST"
        draft?.headers = "Content-Type: application/json\nX-Mitten-Test: compose-cancel"
        draft?.body = #"{"quantity":99}"#
        _ = try draft?.prepared() // Editing/validation is pure, even for a valid draft.
        draft = nil // The sheet's cancel path discards the draft.
        let cancelledRequests = try await received()
        XCTAssertTrue(cancelledRequests.isEmpty)
        XCTAssertTrue(store.order.isEmpty)

        var first = ReplayDraft()
        first.url = base + "/v1/orders?marker=compose-first"
        first.method = "POST"
        first.headers = "Content-Type: application/json\nX-Mitten-Test: compose-first"
        first.body = #"{"quantity":12}"#
        store.setScope(.app(.init(name: "Other App", pid: 42)))
        store.setFilter("status:4xx")
        try store.sendRequest(first)
        let root = try XCTUnwrap(store.selectedID)
        XCTAssertNil(store.sessionID)
        XCTAssertNil(store.target)
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.selected?.id, root)
        store.end() // Capture stop must not interrupt a composed original.
        XCTAssertEqual(store.selected?.interrupted, false)
        let original = try await waitForResponse(store, root)
        XCTAssertNil(original.replayOf)
        XCTAssertNil(original.origin)
        XCTAssertTrue(original.isLocallySent)
        XCTAssertEqual(original.method, "POST")
        XCTAssertEqual(original.request.body?.text, first.body)
        XCTAssertEqual(original.status, 201)
        XCTAssertNil(original.error)
        XCTAssertEqual(original.response.body?.text, #"{"ok":true,"received":{"quantity":12}}"#)
        XCTAssertNil(original.replayUnavailable)
        XCTAssertNoThrow(try CurlCommand(ReplayInput(original, hasSpool: false), from: nil))
        XCTAssertEqual(store.appEntries, [.init(scope: .mitten, count: 1)])
        XCTAssertEqual(store.domainEntries.first?.count, 1)
        XCTAssertEqual(store.visibleRows.first?.appName, "Mitten")
        store.setScope(.mitten)
        store.setFilter("app:Mitten status:201")
        XCTAssertEqual(store.selected?.id, root)

        var second = try ReplayDraft(original)
        second.body = #"{"quantity":24}"#
        second.headers = "Content-Type: application/json\nX-Mitten-Test: compose-second"
        try store.sendRequest(second)
        let replayID = try XCTUnwrap(store.selectedID)
        XCTAssertNotEqual(replayID, root)
        let replay = try await waitForResponse(store, replayID)
        XCTAssertEqual(replay.replayOf, root)
        XCTAssertEqual(replay.appScope, .mitten)
        XCTAssertEqual(replay.status, 201)
        XCTAssertEqual(replay.response.body?.text, #"{"ok":true,"received":{"quantity":24}}"#)
        XCTAssertEqual(try ReplayDraft(replay).originalID, root)
        XCTAssertEqual(store.flows[root], original)
        XCTAssertEqual(store.appEntries, [.init(scope: .mitten, count: 2)])
        store.setFilter("replay")
        store.selectOriginal(root)
        XCTAssertEqual(store.selected?.id, root)
        XCTAssertEqual(store.filter, "")
        let requests = try await received()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map { $0["method"] }, ["POST", "POST"])
        XCTAssertEqual(requests.map { $0["marker"] }, ["compose-first", "compose-second"])

        // Starting another capture invalidates an outstanding local completion.
        var slow = ReplayDraft()
        slow.url = base + "/slow"
        try store.sendRequest(slow)
        store.begin("next-capture")
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(store.order.isEmpty)
        XCTAssertTrue(store.appEntries.isEmpty)
        XCTAssertEqual(store.presentationID, "next-capture")
    }

    func testFailedComposeDuringCaptureHasIndependentAttribution() async throws {
        let store = FlowStore()
        let target = TargetLabel(name: "Parcel", pid: 1)
        store.begin("active")
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/compose-failure"
        store.setScope(.app(target))
        try store.sendRequest(draft)
        let id = try XCTUnwrap(store.selectedID)
        store.end()
        let failed = try await waitForResponse(store, id)
        XCTAssertNotNil(failed.error)
        XCTAssertFalse(failed.interrupted)
        XCTAssertNil(failed.replayOf)
        XCTAssertNil(failed.origin)
        XCTAssertEqual(failed.appScope, .mitten)
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.appEntries, [.init(scope: .mitten, count: 1)])
        store.setFilter("app:Parcel")
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.setFilter("Parcel")
        XCTAssertTrue(store.visibleRows.isEmpty)
        store.setFilter("app:Mitten failed")
        XCTAssertEqual(store.selected?.id, id)
        XCTAssertEqual(store.visibleRows.first?.appName, "Mitten")
    }

    func testComposeRetentionAndStaleOriginal() async throws {
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/retention"
        for store in [FlowStore(rowLimit: 0), FlowStore(urlLimit: draft.url.utf8.count - 1)] {
            XCTAssertThrowsError(try store.sendRequest(draft))
            XCTAssertTrue(store.order.isEmpty)
            XCTAssertNil(store.presentationID)
        }
        let single = FlowStore(rowLimit: 1)
        try single.sendRequest(draft)
        let firstID = try XCTUnwrap(single.selectedID)
        let original = try await waitForResponse(single, firstID)
        let replay = try ReplayDraft(original)
        XCTAssertThrowsError(try single.sendRequest(replay))
        try single.sendRequest(draft)
        XCTAssertEqual(single.order.count, 1)
        XCTAssertNil(single.flows[firstID])
        XCTAssertEqual(single.appEntries, [.init(scope: .mitten, count: 1)])

        let store = FlowStore(rowLimit: 2)
        try store.sendRequest(draft)
        let root = try XCTUnwrap(store.selected)
        try store.sendRequest(ReplayDraft(root))
        XCTAssertEqual(store.order.count, 2)
        try store.sendRequest(draft)
        XCTAssertEqual(store.order.count, 1) // Evict the old root with its dependent replay.
        XCTAssertEqual(store.appEntries, [.init(scope: .mitten, count: 1)])
        XCTAssertThrowsError(try store.sendRequest(ReplayDraft(root)))
        let stale = try ReplayDraft(try XCTUnwrap(store.selected))
        store.reset()
        XCTAssertThrowsError(try store.sendRequest(stale))
        XCTAssertNil(store.presentationID)
    }

    func testImportedPostmanDraftSendsOnlyAfterExplicitComposeAction() async throws {
        let base = try startReplayOrigin()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        let collection = try await ReplayInput.offMain { try PostmanCollection.read(from: PostmanCollectionTests.fixture) }
        var draft = try collection.entries[0].request.get()
        let path = "/upload/a%2Fb?marker=postman-compose&q=a+b&q=a%2Bb&flag&&empty="
        draft.url = base + path
        draft.body = "{\"quantity\":24,\"note\":\"café\"}\n"
        let prepared = try draft.prepared()
        XCTAssertEqual(prepared.url?.absoluteString, base + path)
        let before = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertTrue(before.isEmpty)
        XCTAssertTrue(store.order.isEmpty)
        XCTAssertNil(store.presentationID)

        let headerRevision = store.headerSnapshotRevision
        try await store.sendEditedRequest(draft)
        XCTAssertEqual(store.headerSnapshotRevision, headerRevision + 1)
        let row = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        XCTAssertEqual(store.headerSnapshotRevision, headerRevision + 2)
        XCTAssertNil(store.sessionID)
        XCTAssertNil(row.replayOf)
        XCTAssertTrue(row.isLocallySent)
        XCTAssertEqual(row.method, "POST")
        XCTAssertEqual(row.status, 200)
        XCTAssertEqual(store.order, [row.id])
        let uploads = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertEqual(uploads.map(\.path), [path])
        XCTAssertEqual(uploads.map(\.bytes), [draft.body.utf8.count])
        XCTAssertEqual(uploads.map(\.sha256), [hash(Data(draft.body.utf8))])
    }

    func testOpenAPIImportSendsProjectedURLAndNeverFollowsReferences() async throws {
        let base = try startReplayOrigin()
        let directory = try makeTemporaryDirectory()
        let chosen = directory.appendingPathComponent("parcel.json")
        let decoy = directory.appendingPathComponent("decoy.json")
        try Data(#"{"get":{"summary":"Never read this file"}}"#.utf8).write(to: decoy)
        let document: [String: Any] = [
            "openapi": "3.1.0", "info": ["title": "OpenAPI wire test"], "servers": [["url": base + "/upload/"]],
            "paths": [
                "/orders/a%2Fb": ["post": ["requestBody": ["required": true, "content": [
                    "application/json": ["schema": ["$ref": base + "/schema-get"],
                                         "example": ["quantity": 24, "note": "café"]]
                ]]]],
                "/openapi-ref": ["$ref": base + "/reference-get"],
                "/openapi-file": ["$ref": "decoy.json"],
                "/openapi-example": ["post": ["requestBody": ["required": true, "content": [
                    "application/json": ["examples": ["parcel": ["externalValue": base + "/example-get"]]]
                ]]]],
                "/manual/{id}": ["get": ["parameters": [["in": "path", "name": "id", "required": true]]]]
            ]
        ]
        try JSONSerialization.data(withJSONObject: document).write(to: chosen)
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        let catalog = try await ReplayInput.offMain { try OpenAPIDescription.read(from: chosen) }
        let manual = try XCTUnwrap(catalog.entries.first { $0.name == "GET /manual/{id}" })
        XCTAssertEqual(manual.manualURL?.target, "GET /manual/{id}")
        XCTAssertEqual(try manual.request.get().url, "")
        XCTAssertThrowsError(try manual.request.get().prepared())
        let blocked = catalog.entries.filter { $0.name.contains("/openapi-") }
        XCTAssertEqual(blocked.count, 3)
        for entry in blocked { XCTAssertThrowsError(try entry.request.get()) }
        let draft = try XCTUnwrap(catalog.entries.first { $0.name == "POST /orders/a%2Fb" }).request.get()
        let target = "/upload//orders/a%2Fb"
        XCTAssertEqual(try draft.prepared().url?.absoluteString, base + target)
        let before = try await originJSON([UploadEvidence].self, base + "/uploads")
        let referenceGets = try await originJSON([String: Int].self, base + "/counts")
        XCTAssertTrue(before.isEmpty)
        XCTAssertTrue(referenceGets.isEmpty)
        XCTAssertTrue(store.order.isEmpty)
        XCTAssertNil(store.presentationID)

        try await store.sendEditedRequest(draft)
        let result = try await finishedReplay(store, XCTUnwrap(store.selectedID))
        XCTAssertEqual(result.status, 200)
        XCTAssertTrue(result.isLocallySent)
        XCTAssertNil(result.replayOf)
        XCTAssertEqual(store.order, [result.id])
        let uploads = try await originJSON([UploadEvidence].self, base + "/uploads")
        let expected = Data(#"{"note":"café","quantity":24}"#.utf8)
        XCTAssertEqual(uploads.map(\.path), [target])
        XCTAssertEqual(uploads.map(\.method), ["POST"])
        XCTAssertEqual(uploads.map(\.contentType), ["application/json"])
        XCTAssertEqual(uploads.map(\.bytes), [expected.count])
        XCTAssertEqual(uploads.map(\.sha256), [hash(expected)])
        let afterGets = try await originJSON([String: Int].self, base + "/counts")
        XCTAssertTrue(afterGets.isEmpty)
    }
}
