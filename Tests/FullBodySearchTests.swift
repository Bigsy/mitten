import Foundation
import XCTest
@testable import Mitten

@MainActor
final class FullBodySearchTests: XCTestCase {
    private func search(_ flow: TrafficFlow, _ terms: [String], in spool: BodySpool? = nil) async throws -> FullBodySearch.Result {
        try await offMain { try FullBodySearch.search(flow, terms: terms, spool: spool) }
    }

    func testMatchesBeyondPreviewAndCombinesTermsAcrossSides() async throws {
        let spool = try SpoolFixture(self).spool()
        let plain = try CodingCorpus.plain
        let wire = try CodingCorpus.data("br")
        let record = try spool.keep(wire, "parcel", encoding: "br")
        let preview = String(decoding: plain.prefix(BodyPreview.limit), as: UTF8.self)
        XCTAssertFalse(preview.contains("parcel 29999"))
        var flow = TrafficFlow(id: record.flowID)
        flow.request.body = .init(kind: .text, text: "Shipment for account", truncated: false)
        flow.response = .init(headers: [Header("Content-Type", "application/json")],
                              body: .init(kind: .text, text: preview, truncated: true), stored: record.body)

        let terms = ["SHIPMENT", "PARCEL 29999", "account", "tags"]
        let full = try await search(flow, terms, in: spool)
        XCTAssertEqual(full, .init(matched: true, request: "SHIPMENT", response: "PARCEL 29999",
                                   partial: 0, unavailable: 0, skipped: 0))
        let previewOnly = try await search(flow, terms)
        XCTAssertEqual(previewOnly, .init(matched: false, request: "SHIPMENT", response: "tags",
                                          partial: 1, unavailable: 0, skipped: 0))
    }

    func testCapsCoverageAtInspectorLimit() async throws {
        let spool = try SpoolFixture(self).spool()
        var wire = Data(repeating: 0x20, count: BodyLoader.textLimit - 4)
        wire.append(Data("HEREbeyond".utf8))
        let record = try spool.keep(wire, "large")
        let flow = TrafficFlow(id: record.flowID, response: .init(stored: record.body))

        let found = try await search(flow, ["here"], in: spool)
        XCTAssertTrue(found.matched)
        XCTAssertEqual(found.response, "here")
        XCTAssertEqual(found.partial, 1)
        let beyond = try await search(flow, ["beyond"], in: spool)
        XCTAssertEqual(beyond, .init(matched: false, partial: 1, unavailable: 0, skipped: 0))
    }

    func testKeptAndStreamedPrefixesStayPartial() async throws {
        let spool = try SpoolFixture(self).spool()
        let wire = Data("part of the response".utf8)
        let record = try spool.keep(wire, "cut", complete: false, reason: .interrupted)
        let flow = TrafficFlow(id: record.flowID,
                               request: .init(body: .init(kind: .unavailable),
                                              streamPreview: .init(kind: .text, text: "part of the request", truncated: true)),
                               response: .init(stored: record.body))

        let result = try await search(flow, ["response", "request"], in: spool)
        XCTAssertEqual(result, .init(matched: true, request: "request", response: "response",
                                     partial: 2, unavailable: 0, skipped: 0))
    }

    func testLongerPreviewExtendsTheSearchableStoredPrefix() async throws {
        let spool = try SpoolFixture(self).spool()
        let prefix = "Order for cafe"
        let text = prefix + "\u{301}: parcel-4821"
        let record = try spool.keep(Data(prefix.utf8), "preview-extends", complete: false, reason: .sessionLimit)
        var flow = TrafficFlow(id: record.flowID, response: .init(body: .init(kind: .unavailable), stored: record.body,
                                                                 streamPreview: .init(kind: .text, text: text, truncated: true)))
        let partial = try await search(flow, ["parcel-4821"], in: spool)
        XCTAssertEqual(partial, .init(matched: true, response: "parcel-4821", partial: 1, unavailable: 0, skipped: 0))

        flow.response.body = .init(kind: .text, text: text, truncated: false)
        let whole = try await search(flow, ["parcel-4821"], in: spool)
        XCTAssertEqual(whole, .init(matched: true, response: "parcel-4821", partial: 0, unavailable: 0, skipped: 0))
    }

    func testKeepsVerifiedTextWhenLongerPreviewDoesNotExtendIt() async throws {
        let spool = try SpoolFixture(self).spool()
        let record = try spool.keep(Data("verified".utf8), "preview-differs", complete: false, reason: .sessionLimit)
        var flow = TrafficFlow(id: record.flowID, response: .init(body: .init(kind: .text, text: "different preview", truncated: true),
                                                                 stored: record.body))
        let differing = try await search(flow, ["verified"], in: spool)
        XCTAssertEqual(differing, .init(matched: true, response: "verified", partial: 1, unavailable: 0, skipped: 0))

        flow.response.body?.text = "verified longer preview"
        flow.response.stored?.complete = true
        flow.response.stored?.reason = nil
        let whole = try await search(flow, ["longer"], in: spool)
        XCTAssertEqual(whole, .init(matched: false, partial: 0, unavailable: 0, skipped: 0))
    }

    func testMissingDamagedAndReleasedStorageUseRetainedText() async throws {
        let fixture = try SpoolFixture(self)
        let spool = try fixture.spool()
        let requestText = "retained request"
        let release = StoredBody(bytes: requestText.utf8.count, complete: true, released: true)
        let damaged = StoredRecord(flowID: "damaged", side: .response, bytes: 100, complete: true)
        fixture.write(damaged.name, bytes: damaged.diskBytes, in: spool)
        let flow = TrafficFlow(id: damaged.flowID,
                               request: .init(body: .init(kind: .text, text: requestText, truncated: false), stored: release),
                               response: .init(body: .init(kind: .text, text: "retained response", truncated: true), stored: damaged.body))
        let found = try await search(flow, ["request", "response"], in: spool)
        XCTAssertEqual(found, .init(matched: true, request: "request", response: "response",
                                    partial: 1, unavailable: 0, skipped: 0))

        var missing = flow
        missing.response.body = .init(kind: .unavailable)
        let unavailable = try await search(missing, ["response"], in: spool)
        XCTAssertEqual(unavailable, .init(matched: false, partial: 0, unavailable: 1, skipped: 0))
        let withoutSpool = try await search(missing, ["response"])
        XCTAssertEqual(withoutSpool, unavailable)
    }

    func testRejectsWrongVerifiedLengthAndUndecodedWireText() async throws {
        let spool = try SpoolFixture(self).spool()
        let wire = Data("visible in raw wire bytes".utf8)
        let request = try spool.keep(wire, "opaque", side: .request, encoding: "gzip")
        let response = try spool.keep(wire, "opaque")
        var flow = TrafficFlow(id: request.flowID, request: .init(stored: request.body), response: .init(stored: response.body))
        flow.response.stored?.bytes += 1

        let result = try await search(flow, ["wire"], in: spool)
        XCTAssertEqual(result, .init(matched: false, partial: 0, unavailable: 2, skipped: 0))

        flow.request.stored?.encoding = "unknown"
        let skipped = try await search(flow, ["wire"], in: spool)
        XCTAssertEqual(skipped, .init(matched: false, partial: 0, unavailable: 1, skipped: 1))
    }

    func testEmptyBodiesNeedNoCoverageWarning() async throws {
        var flow = TrafficFlow(id: "empty", status: 204, request: .init(body: .init(kind: .empty)))
        let empty = try await search(flow, ["parcel"])
        XCTAssertEqual(empty, .init(matched: false, partial: 0, unavailable: 0, skipped: 0))

        flow.request.body = .init(kind: .binary, mime: "image/png", byteCount: 512)
        flow.response.body = .init(kind: .released)
        let unsearched = try await search(flow, ["parcel"])
        XCTAssertEqual(unsearched, .init(matched: false, partial: 0, unavailable: 1, skipped: 1))
    }

    func testPendingAndMissingRepresentationsAreUnavailable() async throws {
        var pending = TrafficFlow(id: "pending", request: .init(headers: [Header("Transfer-Encoding", "chunked")]))
        let waitingForBoth = try await search(pending, ["parcel"])
        XCTAssertEqual(waitingForBoth, .init(matched: false, partial: 0, unavailable: 2, skipped: 0))

        pending.request.body = .init(kind: .empty)
        let waiting = try await search(pending, ["parcel"])
        XCTAssertEqual(waiting, .init(matched: false, partial: 0, unavailable: 1, skipped: 0))

        var har = TrafficFlow(id: "har", status: 200, request: .init(harBody: .absent, harWireBytes: 0),
                              response: .init(harBody: .absent))
        let missing = try await search(har, ["parcel"])
        XCTAssertEqual(missing, waiting)
        har.status = nil
        let noResponse = try await search(har, ["parcel"])
        XCTAssertEqual(noResponse, .init(matched: false, partial: 0, unavailable: 0, skipped: 0))
    }

    func testCancellationStopsBeforeOpeningSpool() async throws {
        let spool = try SpoolFixture(self).spool()
        let record = try spool.keep(Data("parcel".utf8), "cancelled")
        let flow = TrafficFlow(id: record.flowID, response: .init(stored: record.body))
        do {
            _ = try await offMain {
                withUnsafeCurrentTask { $0?.cancel() }
                return try FullBodySearch.search(flow, terms: ["parcel"], spool: spool)
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(spool.openCount, 0)
        }
    }
}
