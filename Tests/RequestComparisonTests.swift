import XCTest
@testable import Mitten

@MainActor
final class RequestComparisonTests: XCTestCase {
    func testMethodsBaseURLsAndOrderedQueryUseTheCapturedSpelling() {
        let before = TrafficFlow(id: "before", method: "post", url: "https://PARCEL.test/o%2fr?item=a&item=b&note&next=%2F#kept")
        let after = TrafficFlow(id: "after", method: "POST", url: "https://PARCEL.test/o%2Fr?item=b&item=a&note=&next=%2f#kept")
        let comparison = compare(before, after)
        XCTAssertEqual(comparison.method.original, ["post"])
        XCTAssertEqual(comparison.method.replay, ["POST"])
        XCTAssertTrue(comparison.method.differs)
        XCTAssertEqual(comparison.url.original, ["https://PARCEL.test/o%2fr#kept"])
        XCTAssertEqual(comparison.url.replay, ["https://PARCEL.test/o%2Fr#kept"])
        XCTAssertTrue(comparison.url.differs)
        XCTAssertEqual(comparison.query.map(\.name), ["#1", "#2", "#3", "#4"])
        XCTAssertEqual(comparison.query.map(\.original), [["item=a"], ["item=b"], ["note"], ["next=%2F"]])
        XCTAssertEqual(comparison.query.map(\.replay), [["item=b"], ["item=a"], ["note="], ["next=%2f"]])
        XCTAssertEqual(comparison.query.map(\.kind), Array(repeating: "Changed", count: 4))
    }

    func testAbsentQueryDiffersFromAnEmptyQueryAndEmptySegmentsKeepTheirPositions() {
        let before = TrafficFlow(id: "before", url: "https://parcel.test/order")
        var after = TrafficFlow(id: "after", url: "https://parcel.test/order?")
        let empty = compare(before, after)
        XCTAssertFalse(empty.url.differs)
        XCTAssertEqual(empty.query.first?.original, [])
        XCTAssertEqual(empty.query.first?.replay, [""])
        XCTAssertEqual(empty.query.first?.kind, "Added")
        XCTAssertEqual(compare(after, before).query.first?.kind, "Removed")

        after.url = "https://parcel.test/order?&p=+&p=%20&&"
        let drawn = compare(before, after)
        XCTAssertEqual(drawn.query.map(\.replay), [[""], ["p=+"], ["p=%20"], [""], [""]])
        XCTAssertTrue(compare(before, before).query.isEmpty)
    }

    func testASCIIDelimitersStayDelimitersEvenNextToUnicodeCombiningMarks() {
        let before = TrafficFlow(id: "before", url: "https://parcel.test/o?\u{301}a=1&\u{301}b=2#fragment?x=3")
        let after = TrafficFlow(id: "after", url: "https://parcel.test/o#fragment?x=3")
        let comparison = compare(before, after)
        XCTAssertFalse(comparison.url.differs)
        XCTAssertEqual(comparison.query.map(\.original), [["\u{301}a=1"], ["\u{301}b=2"]])
        XCTAssertEqual(comparison.query.map(\.kind), ["Removed", "Removed"])
    }

    func testLargeQueryFallsBackToOneExactRawRowOnBothSides() {
        let base = "https://parcel.test/orders"
        let beforeQuery = String(repeating: "code=%2f&", count: 4_000) + "last"
        let afterQuery = beforeQuery + "="
        let before = TrafficFlow(id: "before", url: base + "?" + beforeQuery)
        let after = TrafficFlow(id: "after", url: base + "?" + afterQuery)
        let fields = compare(before, after).query
        XCTAssertEqual(fields.count, 1)
        XCTAssertEqual(fields.first?.name, "Raw query")
        XCTAssertEqual(fields.first?.original, [beforeQuery])
        XCTAssertEqual(fields.first?.replay, [afterQuery])
        XCTAssertEqual(fields.first?.kind, "Changed")
    }

    func testHeadersIgnoreNameCaseAndRetainEmptyAndDuplicateValues() {
        let before = TrafficFlow(id: "before", request: .init(headers: [
            Header("X-Token", "first"), Header("Same", ""), Header("x-TOKEN", "second"), Header("X-Removed", "yes")
        ]))
        let after = TrafficFlow(id: "after", request: .init(headers: [
            Header("x-token", "second"), Header("X-TOKEN", "first"), Header("same", ""), Header("X-Added", "")
        ]), isLocallySent: true)
        let comparison = compare(before, after)
        let fields = comparison.headers
        XCTAssertEqual(fields.map(\.name), ["same", "x-added", "x-removed", "x-token"])
        XCTAssertEqual(fields.map(\.kind), ["Unchanged", "Added", "Removed", "Changed"])
        XCTAssertEqual(fields.map(\.differs), [false, true, true, true])
        XCTAssertEqual(fields.map(\.original), [[""], [], ["yes"], ["first", "second"]])
        XCTAssertEqual(fields.map(\.replay), [[""], [""], [], ["second", "first"]])
        XCTAssertTrue(comparison.notes.contains { $0.contains("prepared for URLSession") })
    }

    func testPartialOrMissingEvidenceDoesNotClaimAnExactMatchOrRemoval() {
        let before = TrafficFlow(id: "before", method: "GET", methodTruncated: true,
                                 url: "https://parcel.test/?parcel=1", urlTruncated: true,
                                 request: .init(headers: [Header("X-Parcel", "1")], headersTruncated: true))
        let after = TrafficFlow(id: "after", method: "GET", url: "https://parcel.test/",
                                request: .init(headers: [Header("X-Parcel", "1"), Header("X-Other", "2")]))
        let partial = compare(before, after)
        XCTAssertEqual(partial.method.kind, "Incomplete")
        XCTAssertEqual(partial.url.kind, "Incomplete")
        XCTAssertEqual(partial.query.map(\.kind), ["Incomplete"])
        XCTAssertEqual(partial.headers.map(\.kind), ["Incomplete", "Incomplete"])
        XCTAssertTrue(partial.headers.allSatisfy(\.differs))
        XCTAssertFalse(partial.headers[0].originalComplete)
        XCTAssertTrue(partial.headers[0].replayComplete)
        XCTAssertFalse(partial.query[0].originalComplete)
        XCTAssertTrue(partial.query[0].replayComplete)
        XCTAssertEqual(partial.notes.filter { $0.contains("truncated") }.count, 3)

        var unavailable = TrafficFlow(id: "unavailable")
        unavailable.request.headers = []
        let knownURL = TrafficFlow(id: "known-url", method: "PUT", url: "https://parcel.test/?item=1")
        let missing = compare(knownURL, unavailable)
        XCTAssertEqual(missing.method.original, ["PUT"])
        XCTAssertEqual(missing.method.replay, [])
        XCTAssertEqual(missing.method.kind, "Incomplete")
        XCTAssertEqual(missing.url.kind, "Incomplete")
        XCTAssertEqual(missing.query.map(\.kind), ["Incomplete"])
        XCTAssertTrue(missing.headers.isEmpty)
        XCTAssertTrue(missing.notes.contains { $0.contains("headers are unavailable") })
    }

    func testSnapshotEqualityUsesExactMetadataBytesAndTracksTruncation() {
        let composed = "\u{e9}"
        let decomposed = "e\u{301}"
        XCTAssertEqual(composed, decomposed)
        let before = TrafficFlow(id: "before", method: composed, url: "https://parcel.test/?label=" + composed,
                                 request: .init(headers: [Header("X-Parcel", composed)], body: .init(kind: .empty)))
        let after = TrafficFlow(id: "after")
        let initial = compare(before, after)
        var updated = before
        updated.method = decomposed
        XCTAssertNotEqual(initial, compare(updated, after))
        updated = before
        updated.url = "https://parcel.test/?label=" + decomposed
        XCTAssertNotEqual(initial, compare(updated, after))
        XCTAssertTrue(compare(before, updated).query.first?.differs == true)
        updated = before
        updated.request.headers = [Header("X-Parcel", decomposed)]
        XCTAssertNotEqual(initial, compare(updated, after))
        XCTAssertTrue(compare(before, updated).headers.first?.differs == true)
        updated = before
        updated.request.headersTruncated = true
        XCTAssertNotEqual(initial, compare(updated, after))
        updated = before
        updated.status = 503
        XCTAssertEqual(initial, compare(updated, after))
    }

    func testBodyStorageUpdatesTheComparisonWithoutLoadingTheBody() throws {
        let spool = try SpoolFixture(self).spool()
        let store = FlowStore()
        store.begin("requests", bodies: spool)
        defer { store.discardBodiesNow() }
        var before = TrafficFlow(id: "before", method: "POST", url: "https://parcel.test/",
                                 request: .init(headers: [Header("Content-Type", "text/plain")],
                                                body: .init(kind: .text, text: "pref", truncated: true, mime: "text/plain")))
        let after = TrafficFlow(id: "after")
        let initial = RequestComparison(before: before, after: after, in: store)
        let record = try spool.keep(Data("prefix and suffix".utf8), before.id, side: .request)
        before.request.stored = record.body
        let updated = RequestComparison(before: before, after: after, in: store)
        XCTAssertNotEqual(initial, updated)
        guard case let .stored(request, actualSpool) = updated.bodies.original else {
            return XCTFail("Expected the recorded request body")
        }
        XCTAssertEqual(request.side, .request)
        XCTAssertTrue(actualSpool === spool)
        XCTAssertEqual(spool.openCount, 0)
    }

    private func compare(_ before: TrafficFlow, _ after: TrafficFlow) -> RequestComparison {
        RequestComparison(before: before, after: after, in: FlowStore())
    }
}
