import Foundation
import XCTest
@testable import Mitten

@MainActor
final class FullBodyFilterTests: BodyStoreTestCase {
    private func order(_ id: String, text: String, partial: Bool = false, bytes: Int? = nil,
                       status: Int = 200) -> EventFrame {
        let preview = BodyPreview(kind: .text, text: text, truncated: partial, mime: "text/plain",
                                  byteCount: bytes ?? text.utf8.count)
        return .event(.init(sessionID: session, type: .response, flowID: id, method: "GET",
                            url: "https://parcel.test/\(id)", status: status,
                            request: .init(body: .init(kind: .empty)),
                            response: .init(headers: [Header("Content-Type", "text/plain")], body: preview)))
    }

    func testLateStoredMatchSurvivesOnlyCompleteRecordingAndOpensOnMatchingSide() async throws {
        let spool = try fixture.spool()
        let store = FlowStore(replaySpoolRoot: root)
        let capture = CaptureSession(store: store)
        defer { store.discardBodiesNow() }
        store.begin(session, bodies: spool)
        let preview = String(repeating: "a", count: BodyPreview.limit)
        let payload = Data((preview + "\nOrder: parcel-4821").utf8)
        let record = try spool.keep(payload, "order")
        store.apply([order("order", text: preview, partial: true, bytes: payload.count)], from: session)
        store.selectedID = "order"
        let reads = spool.openCount
        store.setFilter("body:parcel-4821")
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertEqual(spool.openCount, reads)

        let query = #"host:parcel.test FULLBODY:"Order: Parcel-4821""#
        store.setFilter(query)
        await waitForContentSearch(store)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage(partial: 1))
        // The wire size was known already. The stored event changes only the available text.
        store.apply([stored([record])], from: session)
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["order"])
        XCTAssertEqual(store.selectedBodyMatch?.response, "order: parcel-4821")
        XCTAssertNil(store.selectedBodyMatch?.request)
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage())

        for include in [true, false] {
            let url = base.appendingPathComponent("order-\(include).mitten")
            try await capture.saveCapture(to: url, includingBodies: include)
            let reopened = CaptureSession(store: FlowStore(replaySpoolRoot: root))
            defer { reopened.store.discardBodiesNow() }
            try await reopened.openCapture(from: url)
            await waitForContentSearch(reopened.store)
            XCTAssertEqual(reopened.store.filter, query)
            XCTAssertEqual(reopened.store.visibleRows.map(\.id), include ? ["order"] : [])
            XCTAssertEqual(reopened.store.bodySearchCoverage.partial, include ? 0 : 1)
            XCTAssertEqual(reopened.store.selectedBodyMatch?.response, include ? "order: parcel-4821" : nil)
        }
    }

    func testContinuingCaptureSearchesEachRowsOwnSpool() async throws {
        let first = try fixture.spool()
        let second = try fixture.spool()
        let store = store(first)
        let old = try first.keep(Data("dispatch parcel-4821".utf8), "old")
        store.apply([order("old", text: "dispatch", partial: true), stored([old])], from: session)
        store.setFilter("fullbody:parcel-4821")
        let incoming = try second.keep(Data("arrival parcel-4821".utf8), "new")
        store.begin(second.id, bodies: second, continuingCapture: true)
        store.apply([.event(.init(sessionID: second.id, type: .response, flowID: "new", status: 200,
                                 response: .init(headers: [Header("Content-Type", "text/plain")]))),
                     .event(.init(sessionID: second.id, type: .stored, bodies: [incoming]))], from: second.id)
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["old", "new"])
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage())
    }

    func testEndSearchPreservesOtherClausesAndRejectsLateResults() async throws {
        let store = store(nil)
        store.apply([order("a", text: "needle", partial: true), order("b", text: "haystack")], from: session)
        let scanned = expectation(description: "Search reached the matching row")
        let release = store.pauseContentSearch(at: "a", reached: scanned)
        defer { release.finish() }
        store.setFilter(#"method:GET FullBody:"nee dle" host:"parcel.test" fullbody:needle"#)
        let task = try XCTUnwrap(store.contentSearchTaskForTesting)
        await fulfillment(of: [scanned], timeout: 3)
        store.endBodySearch()
        release.finish()
        await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertFalse(store.searchingContent)
        XCTAssertEqual(store.filter, #"method:GET host:"parcel.test""#)
        XCTAssertEqual(store.visibleRows.map(\.id), ["a", "b"])
        XCTAssertTrue(store.bodySearchResults.isEmpty)
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage())
        XCTAssertEqual(TrafficQuery.removingFullBodyTerms(from: #""fullbody:literal" fullbody:"unfinished"#),
                       #""fullbody:literal""#)
    }

    func testEvictionAndReplacementWhileSearchingRetainOnlyCurrentCoverage() async {
        let store = store(nil, rowLimit: 2)
        store.apply([order("old", text: "match", partial: true), order("kept", text: "match")], from: session)
        store.selectedID = "kept"
        let scanned = expectation(description: "Searched a match about to be evicted")
        let release = store.pauseContentSearch(at: "old", reached: scanned)
        defer { release.finish() }
        store.setFilter("status:200 fullbody:match")
        await fulfillment(of: [scanned], timeout: 3)
        store.apply([order("kept", text: "other"), order("new", text: "match")], from: session)
        store.contentSearchCheckpointForTesting = nil
        release.finish()
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["new"])
        XCTAssertEqual(store.selectedID, "kept")
        XCTAssertNil(store.selectedBodyMatch)
        XCTAssertNil(store.bodySearchResults["old"])
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage())
        store.apply([order("kept", text: "match", partial: true)], from: session)
        await waitForContentSearch(store)
        XCTAssertEqual(store.selectedBodyMatch?.response, "match")
        XCTAssertEqual(store.bodySearchCoverage.partial, 1)
    }

    func testOutgoingTimeoutAfterLastResponseReconcilesSearchWithoutAnotherDelivery() async {
        let store = store(nil)
        store.apply([order("order", text: "accepted")], from: session)
        store.selectedID = "order"
        store.setFilter("fullbody:accepted")
        await waitForContentSearch(store)
        XCTAssertEqual(store.selectedBodyMatch?.response, "accepted")

        let outgoing = FlowStore.OutgoingReplayBody(bytes: 1, body: Data([1]), reader: nil,
                                                    coding: nil, deadline: .now())
        store.replayJobs["order"] = .init(responseBudget: 0, outgoing: outgoing)
        store.startOutgoingWriters()
        await waitForContentSearch(store)
        XCTAssertFalse(store.contentMembershipPending("order"))
        XCTAssertEqual(store.selectedBodyMatch?.response, "accepted")
        XCTAssertEqual(store.bodySearchCoverage.unavailable, 1)
    }

    func testFiltersLimitDiskReadsAndReleasingStoredTextRemovesMatches() async throws {
        let spool = try fixture.spool()
        let bytes = Data("begin-end".utf8)
        let record = try spool.keep(bytes, "one")
        let store = store(spool, storedLimit: record.diskBytes)
        store.apply([order("one", text: "begin", partial: true), stored([record])], from: session)
        let reads = spool.openCount
        store.setFilter("status:404 fullbody:end")
        await waitForContentSearch(store)
        XCTAssertEqual(spool.openCount, reads)
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage())
        store.setFilter("body:begin fullbody:end")
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["one"])
        let second = try spool.keep(Data("other-123".utf8), "two")
        store.apply([order("two", text: "other", partial: true), stored([second])], from: session)
        await waitForContentSearch(store)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage(partial: 1))
        store.setFilter("fullbody:123")
        await waitForContentSearch(store)
        XCTAssertEqual(store.visibleRows.map(\.id), ["two"])
        store.apply([.event(.init(sessionID: session, type: .diagnostic, category: "spoolDiscarded"))], from: session)
        await waitForContentSearch(store)
        XCTAssertTrue(store.visibleRows.isEmpty)
        XCTAssertEqual(store.bodySearchCoverage, BodySearchCoverage(partial: 2))
    }
}
