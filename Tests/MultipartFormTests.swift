import Foundation
import XCTest
@testable import Mitten

@MainActor
final class MultipartFormTests: XCTestCase {
    private let type = "multipart/form-data; boundary=Parcel"
    private let disposition = "Content-Disposition: form-data; name=label\r\n"

    private func input(_ count: Int, type: String? = nil, encoding: String? = nil) throws -> MultipartForm.Input {
        let message = MessageSnapshot(headers: [Header("Content-Type", type ?? self.type)],
                                      stored: StoredBody(bytes: count, complete: true, encoding: encoding))
        let availability = MultipartForm.RequestType(message).availability(
            flowID: PreviewFixture.multipartID, message: message, canWait: false, hasSpool: true)
        guard case .ready(let input) = availability else {
            throw NSError(domain: availability.status ?? "Unavailable", code: 1)
        }
        return input
    }

    private func parse(_ wire: Data, type: String? = nil, encoding: String? = nil) throws -> [MultipartPart] {
        try MultipartForm.load(input(wire.count, type: type, encoding: encoding), source: WireBytes(wire))
    }

    private func form(headers: [String]? = nil, payload: Data = Data()) -> Data {
        let headers = headers ?? [disposition]
        return headers.reduce(into: Data()) { body, header in
            body.append(Data("--Parcel\r\n\(header)\r\n".utf8))
            body.append(payload)
            body.append(Data("\r\n".utf8))
        } + Data("--Parcel--".utf8)
    }

    private func problem(_ expected: MultipartForm.Problem, _ expression: @autoclosure () throws -> [MultipartPart],
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual($0 as? MultipartForm.Problem, expected, file: file, line: line)
        }
    }

    func testParcelBufferedAndStreamedPayloadCounts() throws {
        for (extra, wireBytes) in [(0, 338), (81_922, 82_260), (204_800, 205_138)] {
            let upload = PreviewFixture.multipartUpload + Data(repeating: 0xff, count: extra)
            let wire = PreviewFixture.multipartBody(upload: upload)
            XCTAssertEqual(wire.count, wireBytes)
            XCTAssertEqual(try parse(wire, type: PreviewFixture.multipartType), [
                MultipartPart(field: "label", filename: nil, contentType: nil, bytes: 6, nested: false, transferEncoded: false),
                MultipartPart(field: "upload", filename: "parcel.bin", contentType: "application/octet-stream",
                              bytes: 16 + extra, nested: false, transferEncoded: false),
            ])
        }
    }

    func testQuotedCaseSensitiveBoundaryAndDelimiterFraming() throws {
        let boundary = "Aa: b?z"
        let type = "Multipart/Form-Data; other=\"x;y, b\"; BOUNDARY = \"Aa: b?z\""
        let payload = "data--\(boundary)\r\n--\(boundary)X\r\n--\(boundary)--X\r\n--\(boundary) \t-X\r\n--aa: b?z\r\n\r\n"
        let wire = "Preamble\n--\(boundary)\r\nPreamble ends\r\n--\(boundary) \t\r\n"
            + disposition + "\r\n" + payload + "\r\n--\(boundary)--\t \r\nEpilogue\r\n--\(boundary)\r\n"
        let result = try parse(Data(wire.utf8), type: type)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].bytes, payload.utf8.count)
        XCTAssertEqual(try parse(form()).first?.bytes, 0)
        XCTAssertEqual(try parse(Data("--Parcel\r\n\(disposition)\r\n--Parcel--".utf8)).first?.bytes, 0)
        problem(.malformed("Missing closing boundary"), try parse(Data(form().dropLast(2))))
        problem(.malformed("Missing opening boundary"), try parse(Data("--Parcel--\r\n".utf8)))
    }

    func testRepeatedEmptyAndInertMetadata() throws {
        var wire = Data(("--Parcel\r\nContent-Disposition: form-data; name=\"é\u{202E}\t\"; filename=\""
                         + #"dir\\quote\";"#).utf8)
        wire.append(contentsOf: [0xff, 0xe2, 0xc3, 0xa9])
        wire.append(Data(("\"\r\nContent-Type: multipart/mixed;\r\n boundary=inside\r\n"
                          + "Content-Transfer-Encoding: BASE64\r\n\r\nYWJj\r\n"
                          + "--Parcel\r\nContent-Disposition: form-data; name=\"é\u{202E}\t\"; filename=\"\"\r\n\r\n\r\n"
                          + "--Parcel\r\nContent-Disposition: form-data; name=\"\"\r\n\r\n\r\n--Parcel--").utf8))
        XCTAssertEqual(try parse(wire), [
            MultipartPart(field: #"é\u202E\u0009"#, filename: #"dir\quote";\xFF\xE2é"#,
                          contentType: "multipart/mixed; boundary=inside", bytes: 4, nested: true, transferEncoded: true),
            MultipartPart(field: #"é\u202E\u0009"#, filename: "", contentType: nil, bytes: 0, nested: false, transferEncoded: false),
            MultipartPart(field: "", filename: nil, contentType: nil, bytes: 0, nested: false, transferEncoded: false),
        ])
        problem(.malformed("Invalid form-data disposition or missing field name"),
                try parse(form(headers: [disposition, "Content-Disposition: form-data; filename=orphan\r\n"])))
        problem(.malformed("Duplicate part metadata header"), try parse(form(headers: [disposition + disposition])))
    }

    func testBoundarySourceAndAvailability() throws {
        let body = StoredBody(bytes: 123, complete: true, contentType: type)
        var request = MessageSnapshot(headers: [Header("Content-Type", type)], stored: body,
                                      streamPreview: .init(kind: .binary, mime: "multipart/form-data",
                                                           contentType: "multipart/form-data; boundary=Clipped"))
        func availability(canWait: Bool = false, hasSpool: Bool = true) -> MultipartForm.Availability {
            let declared = MultipartForm.RequestType(request)
            XCTAssertTrue(declared.matches)
            return declared.availability(flowID: "parcel", message: request, canWait: canWait, hasSpool: hasSpool)
        }
        let ready = availability()
        guard case .ready(let input) = ready else { return XCTFail("Captured boundary unavailable") }
        XCTAssertEqual(input.boundary.bytes, Array("Parcel".utf8))
        XCTAssertEqual(availability(hasSpool: false).status, "Complete request body is unavailable for this capture")
        request.headers = nil
        XCTAssertEqual(availability(), ready)
        request.stored?.contentType = nil
        XCTAssertEqual(availability().status, "Malformed multipart body · Missing boundary parameter")
        for invalid in ["boundary=\"\"", "boundary=\"trail \"", "boundary=bad%", "boundary=\"unterminated",
                        "boundary=Parcel; BOUNDARY=Parcel", "boundary=Parcel, text/plain",
                        "boundary=" + String(repeating: "a", count: 71)] {
            request.headers = [Header("Content-Type", "multipart/form-data; " + invalid)]
            XCTAssertTrue(availability().status?.hasPrefix("Malformed multipart body") == true, invalid)
        }
        request.headers = [Header("Content-Type", "text/plain, " + type)]
        XCTAssertEqual(availability().status, "Malformed multipart body · Invalid or ambiguous request Content-Type")
        request.headers = [Header("Content-Type", type), Header("content-type", type)]
        XCTAssertEqual(availability().status, "Malformed multipart body · Multiple request Content-Type headers")
        request.headers = [Header("Content-Type", type)]
        request.stored?.contentType = "multipart/form-data; boundary=parcel"
        XCTAssertEqual(availability().status, "Malformed multipart body · Conflicting request Content-Type boundaries")
        request.headersTruncated = true
        XCTAssertEqual(availability().status, "Malformed multipart body · Captured request headers are truncated")
        request.stored = nil
        XCTAssertEqual(availability(canWait: true), .waiting)
        XCTAssertEqual(availability().status, "Complete request body was not kept")
        XCTAssertEqual(MultipartForm.RequestType(request).availability(flowID: "parcel", message: request,
                                                                      canWait: false, hasSpool: false,
                                                                      storageUnavailable: true).status,
                       "Complete bodies are unavailable for this capture")
        request.body = .init(kind: .empty)
        let empty = "Malformed multipart body · The request body is empty"
        XCTAssertEqual(availability(canWait: true).status, empty)
        XCTAssertEqual(MultipartForm.RequestType(request).availability(flowID: "parcel", message: request,
                                                                      canWait: false, hasSpool: false,
                                                                      storageUnavailable: true).status, empty)
        for reason: StoredBody.Reason in [.bodyLimit, .interrupted, .unavailable] {
            request.stored = StoredBody(bytes: 1, complete: false, reason: reason)
            XCTAssertEqual(availability().status, request.stored?.label())
        }
        request.stored = body
        request.stored?.released = true
        XCTAssertEqual(availability().status, request.stored?.label())
    }

    func testExactBodyAndParserLimits() throws {
        let cap = MultipartForm.bodyLimit
        let filling = cap - form().count
        let body = form(payload: Data(repeating: 65, count: filling))
        XCTAssertEqual(try parse(body).first?.bytes, filling)
        let large = body + Data("\r\nX".utf8)
        let oversized = MessageSnapshot(headers: [Header("Content-Type", type)], stored: .init(bytes: large.count, complete: true))
        XCTAssertEqual(MultipartForm.RequestType(oversized).availability(
            flowID: "parcel", message: oversized, canWait: false, hasSpool: true).status,
                       MultipartForm.Problem.wireLimit.localizedDescription)
        XCTAssertEqual(try parse(PreviewFixture.gzip(body), encoding: "gzip").first?.bytes, filling)
        problem(.decodedLimit, try parse(PreviewFixture.gzip(large), encoding: "gzip"))
        let padding = cap + BodyDecoder.step - 7
        let skippable = Data([0x50, 0x2a, 0x4d, 0x18])
            + withUnsafeBytes(of: UInt32(padding).littleEndian) { Data($0) }
            + Data(repeating: 0, count: padding)
        problem(.intermediateLimit, try parse(PreviewFixture.gzip(skippable), encoding: "zstd, gzip"))

        let partLimit = MultipartForm.partLimit
        XCTAssertEqual(try parse(form(headers: Array(repeating: disposition, count: partLimit))).count, partLimit)
        problem(.parts, try parse(form(headers: Array(repeating: disposition, count: partLimit + 1))))

        let headerCap = MultipartForm.partHeaderLimit
        let header = disposition + "X-Extra: "
        let room = headerCap - header.utf8.count - 2
        let full = header + String(repeating: "a", count: room) + "\r\n"
        let tooLong = header + String(repeating: "a", count: room + 1) + "\r\n"
        XCTAssertEqual(try parse(form(headers: [full])).count, 1)
        problem(.partHeaders, try parse(form(headers: [tooLong])))
        let maxHeaders = Array(repeating: full, count: MultipartForm.totalHeaderLimit / headerCap)
        XCTAssertEqual(try parse(form(headers: maxHeaders)).count, maxHeaders.count)
        problem(.totalHeaders, try parse(form(headers: maxHeaders + [disposition])))
    }

    func testDecoderMustFinalizeBeforeAnyRows() throws {
        let body = form(payload: Data("complete close".utf8))
        let gzip = PreviewFixture.gzip(body)
        XCTAssertEqual(try parse(gzip, encoding: "gzip").first?.bytes, 14)
        problem(.coding("The gzip stream ended early"), try parse(Data(gzip.dropLast(8)), encoding: "gzip"))
        var invalid = gzip
        invalid[invalid.count - 8] ^= 1
        problem(.coding("Could not decode gzip: the data is not valid gzip"), try parse(invalid, encoding: "gzip"))
        problem(.coding("Not decoded: unknown encoding"), try parse(body, encoding: "unknown"))
        let input = try input(gzip.count + 1, encoding: "gzip")
        XCTAssertThrowsError(try MultipartForm.load(input, source: WireBytes(gzip))) {
            XCTAssertEqual($0 as? BodyLoader.Problem, .damaged)
        }
    }

    func testVerifiedReaderChecksBytesBeyondTheClosingDelimiter() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("multipart-\(UUID().uuidString)")
        let spool = try BodySpool(root: folder, id: UUID().uuidString)
        defer {
            spool.discardNow()
            try? FileManager.default.removeItem(at: folder)
        }
        let wire = form() + Data("\r\n".utf8) + Data(repeating: 65, count: BodyFormat.chunkSize)
        let input = try input(wire.count)
        do {
            _ = try await MultipartForm.load(input, in: spool)
            XCTFail("Expected missing bytes")
        } catch { XCTAssertEqual(error as? BodyLoader.Problem, .missing) }
        XCTAssertEqual(try spool.write(input.request.name, contents: wire), BodyFormat.diskSize(wire.count))
        let loaded = try await MultipartForm.load(input, in: spool)
        XCTAssertEqual(loaded.first?.bytes, 0)
        let file = try FileHandle(forUpdating: spool.directory.appendingPathComponent(input.request.name))
        defer { try? file.close() }
        let position = UInt64(BodyFormat.diskSize(wire.count) - 1)
        try file.seek(toOffset: position)
        let original = try XCTUnwrap(file.read(upToCount: 1)?.first)
        try file.seek(toOffset: position)
        try file.write(contentsOf: Data([original ^ 1]))
        do {
            _ = try await MultipartForm.load(input, in: spool)
            XCTFail("Expected verification of the last encrypted chunk")
        } catch { XCTAssertEqual(error as? BodyLoader.Problem, .damaged) }
    }

    func testPaneRunsOnlyForOpenCurrentJobAndSuppressesCancelledReads() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("multipart-\(UUID().uuidString)")
        let spool = try BodySpool(root: folder, id: UUID().uuidString)
        defer {
            spool.discardNow()
            try? FileManager.default.removeItem(at: folder)
        }
        let pane = MultipartPane()
        let wire = form()
        let input = try input(wire.count)
        let first = MultipartPane.Job(presentation: "first", spool: spool.id, input: input)
        let next = MultipartPane.Job(presentation: "next", spool: spool.id, input: input)
        let stale = try parse(wire)
        pane.show(nil, in: spool, load: { _, _ in XCTFail("Loaded while Form Data was closed"); return stale })
        pane.show(first, in: spool, isCurrent: { false },
                  load: { _, _ in XCTFail("Loaded while selection was hidden"); return stale })
        let entering = expectation(description: "First job started")
        let leaving = expectation(description: "First job returned after cancellation")
        var resume: CheckedContinuation<Void, Never>?
        pane.show(first, in: spool, load: { _, _ in
            await withCheckedContinuation {
                resume = $0
                entering.fulfill()
            }
            XCTAssertTrue(Task.isCancelled)
            leaving.fulfill()
            return stale
        })
        await fulfillment(of: [entering], timeout: 2)
        pane.show(nil, in: nil)
        let replacement = [MultipartPart(field: "replacement", filename: nil, contentType: nil,
                                         bytes: 7, nested: false, transferEncoded: false)]
        pane.show(next, in: spool, load: { _, _ in replacement })
        resume?.resume()
        await fulfillment(of: [leaving], timeout: 2)
        for _ in 0..<10 where pane.result(for: next) == .loading { await Task.yield() }
        XCTAssertEqual(pane.result(for: first), .loading)
        XCTAssertEqual(pane.result(for: next), .loaded(replacement))
    }

    func testVerifiedNativeReopenWithAndWithoutBodies() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let store = FlowStore(replaySpoolRoot: root)
        let capture = CaptureSession(store: store)
        defer { store.discardBodiesNow() }
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        store.begin(PreviewFixture.session, bodies: spool)
        await PreviewFixture.seedMultipart(store, retain: true)
        let flow = try XCTUnwrap(store.selected)
        let original = try XCTUnwrap(job(store))
        XCTAssertTrue(original.isCurrent(in: store))
        try store.applyNote("Parcel delivery", to: XCTUnwrap(store.noteTarget(for: flow.id)))
        store.apply([.event(FlowEvent(sessionID: PreviewFixture.session, type: .response, flowID: flow.id, status: 201))],
                    from: PreviewFixture.session)
        XCTAssertTrue(original.isCurrent(in: store))
        store.setFilter("status:404")
        XCTAssertFalse(original.isCurrent(in: store))
        store.setFilter("")
        XCTAssertTrue(original.isCurrent(in: store))

        let markers = (0..<9).map { "multipart-probe-\($0)" }
        store.apply([.event(FlowEvent(sessionID: PreviewFixture.session, type: .response, flowID: flow.id,
                                      response: .init(body: .init(kind: .text, text: markers.joined(separator: " ")))))],
                    from: PreviewFixture.session)
        store.setFilter(markers.map { "body:\($0)" }.joined(separator: " "))
        await waitForContentSearch(store)
        XCTAssertTrue(original.isCurrent(in: store))
        let checking = expectation(description: "Selected row is checking content")
        let release = store.pauseContentSearch(at: flow.id, reached: checking)
        defer { release.finish() }
        store.apply([.event(FlowEvent(sessionID: PreviewFixture.session, type: .response, flowID: flow.id, status: 202))],
                    from: PreviewFixture.session)
        await fulfillment(of: [checking], timeout: 3)
        XCTAssertEqual(store.mountedInspectorFlow?.id, flow.id)
        XCTAssertFalse(original.isCurrent(in: store))
        store.contentSearchCheckpointForTesting = nil
        release.finish()
        store.setFilter("")
        XCTAssertTrue(original.isCurrent(in: store))

        let url = folder.appendingPathComponent("Parcel.mitten")
        try await capture.saveCapture(to: url, includingBodies: true)
        capture.closeWindow()
        try await capture.openCapture(from: url)
        let reopened = try XCTUnwrap(job(store))
        XCTAssertEqual(reopened.input, original.input)
        XCTAssertFalse(original.isCurrent(in: store))
        XCTAssertTrue(reopened.isCurrent(in: store))
        let restoredSpool = try XCTUnwrap(store.selected.flatMap { store.bodySpool(for: $0) })
        let parts = try await MultipartForm.load(reopened.input, in: restoredSpool)
        XCTAssertEqual(parts.map(\.bytes), [6, 16])
        try await capture.saveCapture(to: url, includingBodies: false)
        try await capture.openCapture(from: url)
        XCTAssertEqual(store.selected?.id, flow.id)
        XCTAssertNil(job(store))
        XCTAssertFalse(reopened.isCurrent(in: store))
    }

    private func job(_ store: FlowStore) -> MultipartPane.Job? {
        guard let flow = store.selected, let spool = store.bodySpool(for: flow),
              case .ready(let input) = MultipartForm.RequestType(flow.request).availability(
                flowID: flow.id, message: flow.request, canWait: false, hasSpool: true) else { return nil }
        return MultipartPane.Job(presentation: store.presentationID, spool: spool.id, input: input)
    }
}
