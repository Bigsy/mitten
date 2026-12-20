import Foundation
import XCTest
@testable import Mitten

@MainActor
final class RequestBodyComparisonTests: XCTestCase {
    private func source(_ flow: TrafficFlow, in spool: BodySpool? = nil,
                        availability: CompleteBodies = .none) -> BodySource {
        BodySource(requestOf: flow, spool: spool, availability: availability)
    }

    func testParcelSampleComparesBothRetainedRequests() async throws {
        let file = try XCTUnwrap(Bundle.main.url(forResource: "Parcel Sample", withExtension: "mitten"))
        let capture = try CaptureFile.read(from: file).capture
        let original = try XCTUnwrap(capture.flows.first { $0.id == "parcel-order-original" })
        let replay = try XCTUnwrap(capture.flows.first { $0.replayOf == original.id })
        let pair = BodyPair(original: source(original), replay: source(replay))
        XCTAssertEqual(pair.original, .retained(#"{"quantity":0}"#))
        XCTAssertEqual(pair.replay, .retained(#"{"quantity":12}"#))
        guard case .changed(let changes) = try await pair.compare() else {
            return XCTFail("Expected the Parcel quantities to differ")
        }
        XCTAssertEqual(changes.first?.original?.changed, "0")
        XCTAssertEqual(changes.first?.replay?.changed, "12")
    }

    func testStoredRequestRequiresFinalMetadataAndCanOutlastResponseFailure() async throws {
        let spool = try SpoolFixture(self).spool()
        let text = #"{"quantity":12}"#
        let record = try spool.keep(Data(text.utf8), "request", side: .request)
        try spool.keep(Data("response bytes".utf8), record.flowID)
        var flow = TrafficFlow(id: record.flowID,
                               request: .init(headers: [Header("Content-Type", "application/json")], stored: record.body))
        XCTAssertEqual(source(flow, in: spool), .unavailable("Final request body metadata missing"))
        XCTAssertEqual(spool.openCount, 0)

        flow.request.body = .init(kind: .text, text: #"{"quantity":1"#, truncated: true)
        let pending = source(flow, in: spool)
        guard case .stored(let request, _) = pending else { return XCTFail("Expected the complete stored request") }
        XCTAssertEqual(request.side, .request)
        XCTAssertEqual(spool.openCount, 0)
        flow.error = "The server disconnected before answering"
        flow.request.body = .init(kind: .released)
        let pair = BodyPair(original: source(flow, in: spool), replay: .retained(text))
        XCTAssertEqual(pair.original, pending)
        let result = try await pair.compare()
        XCTAssertEqual(result, .identical(empty: false))
        XCTAssertEqual(spool.openCount, 1)
    }

    func testCompressedRequestUsesVerifiedDecodedTextAndExistingLimits() async throws {
        let spool = try SpoolFixture(self).spool()
        // gzip of {"quantity":12}, with a zero timestamp.
        let wire = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/6tWKixNzCvJLKlUsjI0qgUAkN6VMg8AAAA="))
        let record = try spool.keep(wire, "coded-request", side: .request, encoding: "gzip")
        var flow = TrafficFlow(id: record.flowID, status: 422,
                               request: .init(headers: [Header("Content-Type", "application/json"), Header("Content-Encoding", "gzip")],
                                              body: .init(kind: .unavailable), stored: record.body))
        let decoded = try await BodyPair(original: source(flow, in: spool), replay: .retained(#"{"quantity":12}"#)).compare()
        XCTAssertEqual(decoded, .identical(empty: false))

        let bomb = try spool.keep(CodingCorpus.data("bomb-gzip"), "large-request", side: .request, encoding: "gzip")
        flow = TrafficFlow(id: bomb.flowID, request: .init(headers: [Header("Content-Type", "text/plain")],
                                                         body: .init(kind: .unavailable), stored: bomb.body))
        let tooLarge = try await BodyPair(original: source(flow, in: spool), replay: .retained("text")).compare()
        XCTAssertEqual(tooLarge, .unavailable(original: BodyPair.sizeMessage, replay: "Complete text"))
    }

    func testStoredRequestRejectsWrongLengthAndDamagedFile() async throws {
        let fixture = try SpoolFixture(self)
        let spool = try fixture.spool()
        let record = try spool.keep(Data("body".utf8), "wrong-length", side: .request)
        let corrupt = StoredRecord(flowID: "damaged-request", side: .request, bytes: 4, complete: true)
        fixture.write(corrupt.name, bytes: corrupt.diskBytes, in: spool)
        var wrong = record.body
        wrong.bytes += 1
        for (id, stored) in [(record.flowID, wrong), (corrupt.flowID, corrupt.body)] {
            let flow = TrafficFlow(id: id, request: .init(body: .init(kind: .unavailable), stored: stored))
            let pair = BodyPair(original: source(flow, in: spool), replay: .retained("body"))
            let result = try await pair.compare()
            XCTAssertEqual(result, .unavailable(original: BodyLoader.Problem.damaged.localizedDescription, replay: "Complete text"))
        }
    }

    func testUnavailableRequestStatesAreDistinctFromKnownEmpty() async throws {
        var flow = TrafficFlow(id: "request-state", method: "GET", status: 200)
        XCTAssertEqual(source(flow), .unavailable("Request body missing"))
        flow.status = nil
        XCTAssertEqual(source(flow), .unavailable("Request body has not arrived"))
        flow.error = "Disconnected"
        XCTAssertEqual(source(flow), .unavailable("Request body unavailable after the exchange failed"))
        flow.request.body = .init(kind: .empty)
        let empty = try await BodyPair(original: source(flow), replay: .retained("")).compare()
        XCTAssertEqual(empty, .identical(empty: true))

        flow.request.body = .init(kind: .text, text: "prefix", truncated: true)
        XCTAssertEqual(source(flow), .unavailable("Request body truncated"))
        flow.request.body = .init(kind: .released)
        XCTAssertEqual(source(flow), .unavailable("Request body released"))
        flow.request.body = nil
        flow.request.streamPreview = .init(kind: .text, text: "prefix", truncated: true)
        XCTAssertEqual(source(flow), .unavailable("Complete streamed request body unavailable"))
        flow.request.stored = .init(bytes: 5, complete: false, reason: .interrupted)
        XCTAssertEqual(source(flow), .unavailable("Request body transfer ended early"))
    }

    func testLegacyAndLocalPreviewsRequireEvidenceOfCompleteText() throws {
        var flow = TrafficFlow(id: "legacy", request: .init(body: .init(kind: .text, text: "café", byteCount: 5)))
        XCTAssertEqual(source(flow), .retained("café"))
        flow.request.body?.byteCount = 10
        XCTAssertEqual(source(flow), .unavailable("Complete request text was not retained"))
        flow.request.body?.byteCount = nil
        XCTAssertEqual(source(flow), .unavailable("Complete request text was not retained"))

        flow.isLocallySent = true
        flow.request.body?.replayUTF8 = true
        XCTAssertEqual(source(flow), .retained("café"))
        flow.request.headers = [Header("Content-Type", "text/plain; charset=us-ascii")]
        XCTAssertEqual(source(flow), .unavailable("Unsupported retained request text encoding"))
        flow.request.headers = [Header("Content-Encoding", "unknown")]
        XCTAssertEqual(source(flow), .unavailable("Unsupported request Content-Encoding"))
        flow.request.headers = [Header("Content-Type", "application/octet-stream")]
        XCTAssertEqual(source(flow), .unavailable("Binary request body"))
    }

    func testHARRepresentationDoesNotBecomeCompleteCapturedText() throws {
        let spool = try SpoolFixture(self).spool()
        let record = try spool.keep(Data("prefix".utf8), "har-request", side: .request)
        var flow = TrafficFlow(id: record.flowID, status: 200,
                               request: .init(body: .init(kind: .text, text: "prefix", truncated: false),
                                              stored: record.body, harBody: .text, harWireBytes: 100))
        XCTAssertEqual(source(flow, in: spool), .unavailable("The HAR request body does not establish complete captured text"))
        flow.request.harWireBytes = Int64(record.bytes)
        XCTAssertEqual(source(flow, in: spool), .unavailable("The HAR request body does not establish complete captured text"))
        XCTAssertEqual(spool.openCount, 0)

        flow.request = .init(body: .init(kind: .empty), harBody: .empty)
        XCTAssertEqual(source(flow), .unavailable("The HAR request body does not establish complete captured text"))
        flow.request = .init(harBody: .absent)
        XCTAssertEqual(source(flow), .unavailable("No request body representation supplied in the HAR"))
        flow.request.harWireBytes = 0
        XCTAssertEqual(source(flow), .retained(""))
    }

    func testCancellationStopsBeforeOpeningStoredRequest() async throws {
        let spool = try SpoolFixture(self).spool()
        let record = try spool.keep(Data("body".utf8), "cancelled-request", side: .request)
        let flow = TrafficFlow(id: record.flowID, request: .init(body: .init(kind: .unavailable), stored: record.body))
        let pair = BodyPair(original: source(flow, in: spool), replay: .retained("body"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pair.compare()
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(spool.openCount, 0)
        }
    }
}
