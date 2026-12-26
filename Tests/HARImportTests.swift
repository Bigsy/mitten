import AppKit
import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class HARImportTests: XCTestCase {
    private var browserFixture: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser-session.har")
    }

    private func spoolNames(_ root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { UUID(uuidString: $0) != nil }
    }

    private func entry(request: String = #"{"method":"POST","url":"https://example.test/"}"#,
                       response: String = #"{"status":200}"#) -> String {
        #"{"startedDateTime":"1970-01-01T00:00:00Z","time":0,"request":\#(request),"response":\#(response)}"#
    }

    private func document(_ entries: String) -> String { #"{"log":{"version":"1.2","entries":[\#(entries)]}}"# }

    private func bytes(_ flow: TrafficFlow, _ side: StoredRecord.Side, _ archive: CaptureFile.Imported) throws -> Data {
        let request = try XCTUnwrap(BodyRequest(flow: flow, side: side))
        return try XCTUnwrap(archive.spool).open(request.name).readAll()
    }

    func testBrowserFixtureThroughSessionWithNativeRoundTripsAndRedactedReExport() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: root))
        let store = capture.store
        defer { store.discardBodiesNow() }
        let har = folder.appendingPathComponent("browser-session.HAR")
        try FileManager.default.copyItem(at: browserFixture, to: har)
        try await capture.openCapture(from: har)
        XCTAssertEqual(store.openedFileName, "browser-session.HAR")
        XCTAssertEqual(store.order.count, 4)
        XCTAssertEqual(Set(store.order).count, 4)
        let opened = store.order.compactMap { store.flows[$0] }
        let first = try XCTUnwrap(store.selected)
        XCTAssertEqual(first, opened.first)
        XCTAssertNil(store.noteTarget(for: first.id))
        XCTAssertEqual(first.method, "POST")
        XCTAssertEqual(first.url, "https://example.test/parcel?token=DUMMY_FIXTURE")
        XCTAssertEqual(first.detailStatus, "201 Created")
        XCTAssertEqual(first.started, 1_796_374_800)
        XCTAssertEqual(try XCTUnwrap(first.milliseconds), 42.5, accuracy: 0.001)
        XCTAssertEqual(first.response.headers?.suffix(3), [Header("Content-Encoding", "gzip"),
            Header("Set-Cookie", "one=1; Path=/"), Header("set-cookie", "two=2; Path=/")])
        XCTAssertEqual(first.response.body?.text, "café 📦")
        XCTAssertNil(first.response.harWireBytes)
        XCTAssertEqual(store.visibleRows.first?.size, "—")
        XCTAssertEqual(opened[1].request.harBody, .absent)
        XCTAssertEqual(opened[1].request.headers, [])
        XCTAssertEqual(opened[1].response.harBody, .base64)
        XCTAssertEqual(opened[2].request.harBody, .empty)
        XCTAssertEqual(opened[2].response.harBody, .empty)
        XCTAssertEqual(opened[2].milliseconds, 0)
        XCTAssertEqual(opened[3].request.harBody, .absent)
        XCTAssertEqual(opened[3].response.harBody, .absent)
        XCTAssertTrue(opened[3].missingHARResponse)
        XCTAssertEqual(opened[3].statusText, "No response")
        XCTAssertNil(opened[3].milliseconds)

        let panel = CaptureFilePanels.openCapture()
        XCTAssertTrue(panel.allowedContentTypes.contains { $0.preferredFilenameExtension == "har" })
        let (save, options) = CaptureFilePanels.saveCapture(named: try XCTUnwrap(store.openedFileName),
                                                          estimate: store.captureSizeEstimate(), includesHAR: true)
        XCTAssertEqual(save.nameFieldStringValue, "browser-session.mitten")
        XCTAssertTrue(options.includesBodies)
        for includesBodies in [true, false] {
            let native = folder.appendingPathComponent(save.nameFieldStringValue)
            store.selectedID = first.id
            try await capture.saveCapture(to: native, includingBodies: includesBodies)
            try await capture.openCapture(from: native)
            XCTAssertEqual(store.order, opened.map(\.id))
            XCTAssertEqual(store.selectedID, first.id)
            XCTAssertNil(store.noteTarget(for: first.id))
            for (source, restored) in zip(opened, store.order.compactMap { store.flows[$0] }) {
                XCTAssertEqual(restored.request.harBody, source.request.harBody)
                XCTAssertEqual(restored.response.harBody, source.response.harBody)
                XCTAssertThrowsError(try ReplayInput(restored, hasSpool: includesBodies)) { error in
                    XCTAssertTrue(error.localizedDescription.contains("imported from HAR"))
                }
                XCTAssertThrowsError(try ResponseMock.response(from: restored)) { error in
                    XCTAssertTrue(error.localizedDescription.contains("imported from HAR"))
                }
                XCTAssertThrowsError(try ResponseMock.previewText(from: restored))
            }
            if includesBodies {
                let row = try XCTUnwrap(store.selected)
                let request = try XCTUnwrap(BodyRequest(flow: row, side: .response))
                let spool = try XCTUnwrap(store.bodySpool(for: row))
                let text = try await BodyLoader.loadDetached(request, spool)
                XCTAssertEqual(text.text, "café 📦")
                let binary = try XCTUnwrap(store.flows[opened[1].id])
                let hex = try XCTUnwrap(HexPager.request(flowID: binary.id, side: .response, message: binary.response, showing: true))
                let source = try await HexPager.openDetached(hex, spool)
                let page = try await ReplayInput.offMain { try HexPager.readPage(0, of: source) }
                XCTAssertEqual(page, Data([0, 255, 127, 128, 1]))
                let saved = folder.appendingPathComponent("saved.txt")
                _ = try await ReplayInput.offMain { try BodySaver.save(request, from: spool, as: .decoded, to: saved) }
                XCTAssertEqual(try Data(contentsOf: saved), Data("café 📦".utf8))
            } else {
                XCTAssertNil(store.selected?.response.stored)
                XCTAssertEqual(store.selected?.response.body?.text, "café 📦")
            }
            let export = folder.appendingPathComponent("export.har")
            try await capture.exportHAR(HARExport(flows: HARScope.filtered.snapshot(in: store)), to: export,
                                        inWindow: capture.windowGeneration, inPresentation: store.presentationID)
            let exported = try String(contentsOf: export, encoding: .utf8)
            XCTAssertFalse(exported.contains("DUMMY_FIXTURE"))
            XCTAssertFalse(exported.contains("quantity"))
            XCTAssertFalse(exported.contains("AP9/gAE="))
            XCTAssertTrue(exported.contains("Body omitted because this request was imported from HAR."))
            let reopenedExport = try HARImport.read(from: export, spoolRoot: root)
            XCTAssertNil(reopenedExport.spool)
            XCTAssertNil(reopenedExport.capture.flows.first?.response.harWireBytes)
            XCTAssertEqual(reopenedExport.capture.flows.first?.request.harWireBytes, 15)
            XCTAssertTrue(reopenedExport.capture.flows.allSatisfy { $0.request.harBody == .absent && $0.response.harBody == .absent })
        }
    }

    func testActualExporterBodiesAndIndependentFallbacks() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let text = String(repeating: "café\n", count: 20_000)
        let latin1 = try XCTUnwrap(text.data(using: .isoLatin1))
        let wire = PreviewFixture.gzip(latin1)
        let bin = Data([0, 128, 0, 255])
        let jsonBytes = Data(#"{"token":"DUMMY_SECRET","count":1}"#.utf8)
        let type = "text/plain; charset=iso-8859-1"
        let compressed = MessageSnapshot(headers: [Header("Content-Type", type), Header("Content-Encoding", "gzip")],
                                         stored: .init(bytes: wire.count, complete: true, encoding: "gzip", contentType: type))
        let binary = MessageSnapshot(headers: [Header("Content-Type", "application/octet-stream")],
                                     stored: .init(bytes: bin.count, complete: true))
        let json = MessageSnapshot(headers: [Header("Content-Type", "application/json")],
                                   stored: .init(bytes: jsonBytes.count, complete: true))
        let preview = MessageSnapshot(headers: [Header("Content-Type", "text/plain")],
                                      body: .init(kind: .text, text: "prefix", truncated: true, mime: "text/plain"),
                                      stored: .init(bytes: 12, complete: false, reason: .interrupted))
        let epoch = "Start time unavailable. The Unix epoch is a placeholder. Duration unavailable."
        let flows = [
            TrafficFlow(id: "wire", method: "POST", url: "https://example.test/wire", started: 0, ended: 0, status: 200,
                        request: binary, response: compressed),
            TrafficFlow(id: "pending", method: "GET", url: "https://example.test/pending", started: 11),
            TrafficFlow(id: "time", started: -2, ended: -1, status: 206, response: preview),
            TrafficFlow(id: "failed", method: "GET", url: "https://example.test/failed", started: 0, ended: 0, error: epoch),
            TrafficFlow(id: "unknown"),
            TrafficFlow(id: "binaryResponse", request: preview, response: binary),
            TrafficFlow(id: "json", request: json),
        ]
        let url = folder.appendingPathComponent("exported.har")
        for redacted in [false, true] {
            try HARExport(flows: flows, redacted: redacted).write(to: url) { request in
                switch request.name {
                case "wire.request", "binaryResponse.response": WireBytes(bin)
                case "wire.response": WireBytes(wire)
                case "json.request": WireBytes(jsonBytes)
                default: nil
                }
            }
            let archive = try HARImport.read(from: url, spoolRoot: root)
            defer { archive.spool?.discardNow() }
            let rows = archive.capture.flows
            XCTAssertEqual(rows[0].started, 0)
            XCTAssertEqual(rows[0].milliseconds, 0)
            XCTAssertEqual(rows[0].response.headers?.last, Header("Content-Encoding", redacted ? "[REDACTED]" : "gzip"))
            XCTAssertEqual(rows[0].response.harWireBytes, Int64(wire.count))
            XCTAssertEqual(rows[1].started, 11)
            XCTAssertNil(rows[1].ended)
            XCTAssertTrue(rows[1].missingHARResponse)
            XCTAssertNil(rows[2].url)
            XCTAssertNil(rows[2].method)
            XCTAssertNil(rows[2].started)
            XCTAssertNil(rows[2].ended)
            XCTAssertEqual(rows[3].started, 0)
            XCTAssertEqual(rows[3].milliseconds, 0)
            XCTAssertNil(rows[4].started)
            XCTAssertNil(rows[4].ended)
            XCTAssertEqual(rows[4].request.harBody, .absent)
            if redacted {
                XCTAssertTrue(rows.dropLast().allSatisfy { $0.request.harBody == .absent && $0.response.harBody == .absent })
                XCTAssertEqual(try bytes(rows[6], .request, archive), Data(#"{"token":"[REDACTED]","count":1}"#.utf8))
            } else {
                XCTAssertEqual(rows[0].request.harBody, .base64)
                XCTAssertEqual(try bytes(rows[0], .request, archive), bin)
                XCTAssertEqual(try bytes(rows[0], .response, archive), Data(text.utf8))
                let request = try XCTUnwrap(BodyRequest(flow: rows[0], side: .response))
                let source = try XCTUnwrap(archive.spool).open(request.name)
                XCTAssertEqual(try BodyLoader.load(request, source: source).text, text)
                XCTAssertEqual(rows[0].response.body?.truncated, true)
                XCTAssertEqual(rows[2].response.harBody, .text)
                XCTAssertEqual(try bytes(rows[2], .response, archive), Data("prefix".utf8))
                XCTAssertNil(rows[2].response.body?.replayUTF8)
                XCTAssertEqual(rows[2].response.body?.truncated, false)
                XCTAssertEqual(try bytes(rows[5], .response, archive), bin)
                XCTAssertEqual(try bytes(rows[6], .request, archive), jsonBytes)
            }
        }
    }

    func testSubmillisecondStartTimesSurviveImportAndReExport() throws {
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("timing.har")
        let timestamps = ["1970-01-01T00:00:00.100100Z", "1970-01-01T01:00:00.100800+01:00",
                          "1969-12-31T23:00:01.987654-0100", "1970-01-01T00:00:02.9999998Z"]
        let entries = timestamps.map { entry().replacingOccurrences(of: "1970-01-01T00:00:00Z", with: $0) }
        try Data(document(entries.joined(separator: ",")).utf8).write(to: url)
        let flows = try HARImport.read(from: url).capture.flows
        for (flow, expected) in zip(flows, [0.100100, 0.100800, 1.987654, 2.9999998]) {
            XCTAssertEqual(try XCTUnwrap(flow.started), expected, accuracy: 1e-9)
        }
        try HARExport(flows: flows).write(to: url)
        let saved = try HARImport.read(from: url).capture.flows
        XCTAssertEqual(saved.count, timestamps.count)
        for (flow, expected) in zip(saved, [0.100100, 0.100800, 1.987654, 3.0]) {
            XCTAssertEqual(try XCTUnwrap(flow.started), expected, accuracy: 1e-9)
        }
    }

    func testExpandedLatin1PreviewsFitTheUTF8BudgetAndKeepAllOriginalBytes() throws {
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("latin1.har")
        let exact = Data(repeating: 0xe9, count: BodyPreview.limit / 2)
        let expanded = Data([0x41]) + exact
        let request = #"{"method":"POST","url":"https://example.test/","postData":{"_encoding":"base64","mimeType":"text/plain; charset=iso-8859-1","text":"\#(exact.base64EncodedString())"}}"#
        let response = #"{"status":200,"content":{"encoding":"base64","mimeType":"text/plain; charset=iso-8859-1","text":"\#(expanded.base64EncodedString())"}}"#
        try Data(document(entry(request: request, response: response)).utf8).write(to: url)
        let archive = try HARImport.read(from: url, spoolRoot: folder.appendingPathComponent("private/bodies"))
        defer { archive.spool?.discardNow() }
        let flow = try XCTUnwrap(archive.capture.flows.first)
        XCTAssertEqual(flow.request.body?.size, BodyPreview.limit)
        XCTAssertEqual(flow.request.body?.truncated, false)
        XCTAssertEqual(flow.response.body?.size, BodyPreview.limit - 1)
        XCTAssertEqual(flow.response.body?.truncated, true)
        XCTAssertEqual(flow.response.body?.text, "A" + String(repeating: "é", count: exact.count - 1))
        XCTAssertEqual(flow.response.body?.byteCount, expanded.count)
        XCTAssertEqual(try bytes(flow, .request, archive), exact)
        XCTAssertEqual(try bytes(flow, .response, archive), expanded)
    }

    func testBodyMemberOrdersWithSplitBase64AndUnicode() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let bytes = Data(repeating: 0xff, count: 4 * HARJSON.chunkSize + 1)
        let encoded = bytes.base64EncodedString().replacingOccurrences(of: "/", with: #"\/"#)
        let url = folder.appendingPathComponent("orders.har")
        let entries = [true, false].map { encodingFirst in
            let fields = { (encoding: String) in
                let flag = #""\#(encoding)":"base64""#
                let data = #""text":"\#(encoded)""#
                return encodingFirst ? flag + "," + data : data + "," + flag
            }
            return entry(request: #"{"method":"POST","url":"https://example.test/","postData":{\#(fields("_encoding"))}}"#,
                         response: #"{"status":200,"content":{\#(fields("encoding"))}}"#)
        }
        // Place a high surrogate escape at the end of a document read and a raw scalar across the next read.
        let lead = #"{"_extension":""#
        let padding = String(repeating: "x", count: HARJSON.chunkSize - lead.utf8.count - 3)
        let text = #"caf\u00e9 \uD83D\uDCE6"#
        let response = #"{"status":200,"content":{"text":"\#(padding)\#(text)"}}"#
        let json = lead + padding + #"\uD83D\uDCE6"# + String(repeating: "x", count: HARJSON.chunkSize - 11) + "📦"
        let body = document((entries + [entry(response: response)]).joined(separator: ","))
        try Data((json + "\"," + body.dropFirst()).utf8).write(to: url)
        let archive = try HARImport.read(from: url, spoolRoot: root)
        defer { archive.spool?.discardNow() }
        for row in archive.capture.flows.prefix(2) {
            XCTAssertEqual(try self.bytes(row, .request, archive), bytes)
            XCTAssertEqual(try self.bytes(row, .response, archive), bytes)
        }
        let last = try XCTUnwrap(archive.capture.flows.last)
        let textBytes = Data((padding + "café 📦").utf8)
        XCTAssertEqual(try self.bytes(last, .response, archive), textBytes)
        XCTAssertEqual(archive.storedBytes, 4 * BodyFormat.diskSize(bytes.count) + BodyFormat.diskSize(textBytes.count))
        let spool = try XCTUnwrap(archive.spool)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: spool.path).count, 6)
        XCTAssertEqual(spoolNames(root), [spool.id])
    }

    func testSkippingUnknownJSONFieldsPreservesSyntaxAndEnclosingDepth() throws {
        func validate(_ source: String) throws {
            var json = HARJSON(preview: source)
            try json.object(["known"]) { _, _ in XCTFail("Unexpected key") }
            try json.verifyEnd()
        }
        try validate(#"{"x":[{},[[],true,null,false],{"a":1,"b":"string"}],"other":42}"#)
        for value in ["[1,]", "[,]", "[1 2]", "{1:2}", #"{"a":1,}"#, #"{"a" 1}"#, "[{]}", "[1]false"] {
            XCTAssertThrowsError(try validate(#"{"x":\#(value)}"#), value)
        }
        func nested(_ count: Int) -> String {
            #"{"x":"# + String(repeating: "[", count: count) + String(repeating: "]", count: count) + "}"
        }
        try validate(nested(JSONLimits.depth - 1))
        XCTAssertThrowsError(try validate(nested(JSONLimits.depth)))
    }

    func testInvalidInputAndBudgetRejectAndRemoveStagedFiles() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let url = folder.appendingPathComponent("invalid.har")
        let staged = entry(response: #"{"status":200,"content":{"text":"some staged data"}}"#)
        let examples = [
            "{}", #"{"log":{"entries":[]}}"#, #"{"log":{"version":"1.1","entries":[]}}"#,
            #"{"log":{"version":"1.2","entries":{},"creator":[]}}"#,
            document("null"), document(#"{"time":0}"#), document(entry(request: #"{"method":1,"url":"https://example.test"}"#)),
            document(entry(response: #"{"status":"200"}"#)), document(entry(response: #"{"status":99}"#)),
            document(entry(response: #"{"status":200,"bodySize":"0"}"#)),
            document(entry(response: #"{"status":200,"content":{"text":7}}"#)),
            document(entry(response: #"{"status":200,"content":{"text":"x","encoding":true}}"#)),
            document(entry(response: #"{"status":200,"headers":[{"name":"X"}]}"#)),
            document(entry(response: #"{"status":200,"content":{"text":"\uD83D"}}"#)),
            document(staged).replacingOccurrences(of: "00:00:00Z", with: "00:00:00"),
            document(staged).replacingOccurrences(of: "00:00:00Z", with: "25:00:00Z"),
            document(staged).replacingOccurrences(of: #""time":0"#, with: #""time":1e999"#),
            document(staged) + "{}", String(document(staged).dropLast()),
            document(staged + "," + entry(response: #"{"status":200,"content":{"text":"AA=","encoding":"base64"}}"#)),
            document(staged + "," + entry(response: #"{"status":200,"content":{"text":"AR==","encoding":"base64"}}"#)),
            document(staged + "," + entry(request: #"{"method":"POST","url":"/","postData":{"text":"AA==AAAA","_encoding":"base64"}}"#)),
            #"{"_deep":\#(String(repeating: "[", count: 64))0\#(String(repeating: "]", count: 64))}"#,
            document(Array(repeating: entry(), count: CaptureFile.rowLimit + 1).joined(separator: ",")),
            document(entry(request: #"{"method":"\#(String(repeating: "a", count: CaptureFile.fieldLimit + 1))","url":"/"}"#)),
            document(entry(response: #"{"status":200,"headers":[\#(Array(repeating: #"{"name":"x","value":"y"}"#, count: 129).joined(separator: ","))]}"#)),
        ]
        for (index, invalid) in examples.enumerated() {
            try Data(invalid.utf8).write(to: url)
            XCTAssertThrowsError(try HARImport.read(from: url, spoolRoot: root), "accepted invalid fixture \(index)")
            XCTAssertTrue(spoolNames(root).isEmpty, "retained stage for invalid fixture \(index)")
        }
        var invalidUTF8 = Data(#"{"extension":""#.utf8)
        invalidUTF8.append(contentsOf: [0xf0, 0x80, 0x80, 0xaf])
        invalidUTF8.append(Data(#"","log":{"version":"1.2","entries":[]}}"#.utf8))
        try invalidUTF8.write(to: url)
        XCTAssertThrowsError(try HARImport.read(from: url, spoolRoot: root))

        try Data(document(staged + "," + staged).utf8).write(to: url)
        let charge = BodyFormat.diskSize("some staged data".utf8.count)
        XCTAssertThrowsError(try HARImport.read(from: url, spoolRoot: root, storedLimit: 2 * charge - 1)) { error in
            guard case CaptureFileError.bodyBudget = error else { return XCTFail("Expected a budget error: \(error)") }
        }
        XCTAssertTrue(spoolNames(root).isEmpty)

        let unsupported = entry(response: #"{"status":200,"content":{"text":"not base64","encoding":"brotli"}}"#)
        try Data(document(unsupported).utf8).write(to: url)
        let imported = try HARImport.read(from: url, spoolRoot: root)
        XCTAssertEqual(imported.capture.flows.first?.response.harBody, .unsupported)
        XCTAssertNil(imported.spool)

        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(HARImport.maximumBytes + 1))
        try handle.close()
        XCTAssertThrowsError(try HARImport.read(from: url, spoolRoot: root)) { error in
            guard case HARImport.Problem.tooLarge = error else { return XCTFail("Expected the file size error: \(error)") }
        }
        XCTAssertThrowsError(try HARImport.read(from: folder, spoolRoot: root))
        let fifo = folder.appendingPathComponent("fifo.har")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try HARImport.read(from: fifo, spoolRoot: root))
    }

    private func write(_ byte: UInt8, count: Int, to file: FileHandle) throws {
        let block = Data(repeating: byte, count: 1 << 20)
        for offset in stride(from: 0, to: count, by: block.count) {
            try file.write(contentsOf: block.prefix(min(block.count, count - offset)))
        }
    }

    func testAggregateHeaderMetadataLimitIsAtomic() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let url = folder.appendingPathComponent("headers.har")
        let address = "https://example.test/"
        let value = String(repeating: "v", count: CaptureFile.headerBytesLimit - 1)
        let fields = #"[{"name":"X","value":"\#(value)"}]"#
        let request = #"{"method":"POST","url":"\#(address)","headers":\#(fields)}"#
        let response = #"{"status":200,"headers":\#(fields)}"#
        let withBody = #"{"status":200,"headers":\#(fields),"content":{"text":"staged"}}"#
        let staged = Data(entry(request: request, response: withBody).utf8)
        let subsequent = Data(("," + entry(request: request, response: response)).utf8)
        let shell = document("**").components(separatedBy: "**")
        let rowBytes = 2 * (CaptureFile.headerBytesLimit + MemoryLayout<Header>.stride) + 36 + "POST".utf8.count
        let nearLimit = CaptureFile.metadataLimit / rowBytes
        func writeArchive(_ count: Int) throws {
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.write(contentsOf: Data(shell[0].utf8))
            try file.write(contentsOf: staged)
            for _ in 1..<count { try file.write(contentsOf: subsequent) }
            try file.write(contentsOf: Data(shell[1].utf8))
        }

        try writeArchive(nearLimit)
        do {
            let accepted = try HARImport.read(from: url, spoolRoot: root)
            defer { accepted.spool?.discardNow() }
            XCTAssertEqual(accepted.capture.flows.count, nearLimit)
            XCTAssertEqual(accepted.storedBytes, BodyFormat.diskSize(6))
        }
        XCTAssertTrue(spoolNames(root).isEmpty)
        try writeArchive(nearLimit + 1)
        XCTAssertThrowsError(try HARImport.read(from: url, spoolRoot: root)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Retained HAR metadata exceeds"), error.localizedDescription)
        }
        XCTAssertTrue(spoolNames(root).isEmpty)
    }

    func testDecodedBodyLimitAndGrowingFile() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let url = folder.appendingPathComponent("limit.har")
        let entry = self.entry(response: #"{"status":200,"content":{"encoding":"base64","text":"**"}}"#)
        let pieces = document(entry).components(separatedBy: "**")
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.write(contentsOf: Data(pieces[0].utf8))
        let plaintextLimit = BodyFormat.plaintextLimit(BodySpoolPolicy.current.bodyLimit)
        try write(65, count: (plaintextLimit / 3 + 1) * 4, to: file)
        try file.write(contentsOf: Data(pieces[1].utf8))
        try file.close()
        XCTAssertThrowsError(try HARImport.read(from: url, spoolRoot: root)) { error in
            guard case HARImport.Problem.bodyLimit = error else { return XCTFail("Expected per-body limit: \(error)") }
        }
        XCTAssertTrue(spoolNames(root).isEmpty)

        // Grow a valid archive after its descriptor has passed the preflight size check.
        let prefix = #"{"ignored":""#
        let suffix = "\"," + document("").dropFirst()
        try Data().write(to: url)
        let growing = try FileHandle(forWritingTo: url)
        defer { try? growing.close() }
        try growing.write(contentsOf: Data(prefix.utf8))
        try write(65, count: HARImport.maximumBytes - prefix.utf8.count - suffix.utf8.count, to: growing)
        try growing.write(contentsOf: Data(suffix.utf8))
        XCTAssertThrowsError(try HARImport.read(from: url, spoolRoot: root, observeRead: { pass, offset in
            if pass == .document, offset == 0 {
                do { try growing.write(contentsOf: Data([32])) }
                catch { XCTFail("Could not grow the file: \(error)") }
            }
        })) { error in
            guard case HARImport.Problem.tooLarge = error else { return XCTFail("Expected growth limit: \(error)") }
        }
        XCTAssertTrue(spoolNames(root).isEmpty)
    }

    func testLargeMixedArchiveStreamsWithBoundedPeakMemory() throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let url = folder.appendingPathComponent("large.har")
        let text = entry(response: #"{"status":200,"content":{"mimeType":"text/plain","text":"**"}}"#)
        let binary = entry(response: #"{"status":200,"content":{"text":"**","encoding":"base64"}}"#)
        let pieces = document([text, binary, text].joined(separator: ",")).components(separatedBy: "**")
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        let bodyLength = 48 << 20
        for (index, piece) in pieces.enumerated() {
            try file.write(contentsOf: Data(piece.utf8))
            if index < 3 { try write(65, count: index == 1 ? bodyLength / 3 * 4 : bodyLength, to: file) }
        }
        let inputLength = try file.offset()
        try file.close()
        var baseline = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &baseline), 0)
        let archive = try HARImport.read(from: url, spoolRoot: root)
        defer { archive.spool?.discardNow() }
        var peak = rusage()
        XCTAssertEqual(getrusage(RUSAGE_SELF, &peak), 0)
        print("HAR peak RSS: \(peak.ru_maxrss) bytes; baseline peak: \(baseline.ru_maxrss); input: \(inputLength)")
        XCTAssertLessThan(peak.ru_maxrss - baseline.ru_maxrss, 48 << 20)
        XCTAssertEqual(archive.storedBytes, 3 * BodyFormat.diskSize(bodyLength))
        XCTAssertEqual(archive.capture.flows.map { $0.response.stored?.bytes }, [bodyLength, bodyLength, bodyLength])
    }

    func testCancelledHARReadAndStaleWindowDiscardStaging() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let url = folder.appendingPathComponent("cancel.har")
        let payload = String(repeating: "a", count: 5 * HARJSON.chunkSize)
        try Data(document(entry(response: #"{"status":200,"content":{"text":"\#(payload)"}}"#)).utf8).write(to: url)
        for pass in [HARJSON.Pass.document, .body] {
            let reading = expectation(description: "reading \(pass)")
            let gate = DispatchSemaphore(value: 0)
            let capture = CaptureSession(store: FlowStore(replaySpoolRoot: root), readCapture: { url, root, limit in
                var reads = 0
                return try HARImport.read(from: url, spoolRoot: root, storedLimit: limit) { current, _ in
                    if current == pass { reads += 1 }
                    if current == pass, reads == 4 {
                        reading.fulfill()
                        _ = gate.wait(timeout: .now() + 5)
                    }
                }
            })
            PreviewFixture.seed(capture.store)
            let scope = capture.store.presentationID
            let selected = capture.store.selectedID
            let rows = capture.store.order
            let task = Task { try await capture.openCapture(from: url) }
            await fulfillment(of: [reading], timeout: 5)
            XCTAssertEqual(spoolNames(root).count, pass == .body ? 1 : 0)
            task.cancel()
            gate.signal()
            do { try await task.value; XCTFail("Cancelled HAR was adopted") } catch is CancellationError {}
            XCTAssertEqual(capture.store.presentationID, scope)
            XCTAssertEqual(capture.store.selectedID, selected)
            XCTAssertEqual(capture.store.order, rows)
            XCTAssertFalse(capture.fileBusy)
            XCTAssertTrue(spoolNames(root).isEmpty)
        }

        let staged = expectation(description: "HAR staged")
        let gate = DispatchSemaphore(value: 0)
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: root), readCapture: { url, root, limit in
            let file = try HARImport.read(from: url, spoolRoot: root, storedLimit: limit)
            staged.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            return file
        })
        let task = Task { try await capture.openCapture(from: url, inWindow: capture.windowGeneration) }
        await fulfillment(of: [staged], timeout: 5)
        capture.closeWindow()
        PreviewFixture.seed(capture.store)
        let newPresentation = capture.store.presentationID
        gate.signal()
        do { try await task.value; XCTFail("Stale HAR was adopted") } catch is CancellationError {} catch CaptureFileError.changed {}
        XCTAssertEqual(capture.store.presentationID, newPresentation)
        XCTAssertEqual(capture.store.retainedCount, 40)
        XCTAssertTrue(spoolNames(root).isEmpty)
    }

    func testInvalidAfterConfirmedStopAndPinnedReaderReplacement() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let url = folder.appendingPathComponent("parcel.har")
        let input = document(entry(response: #"{"status":200,"content":{"text":"data"}}"#))
        let capture = CaptureSession(store: FlowStore(storedLimit: BodyFormat.diskSize(4), replaySpoolRoot: root))
        let store = capture.store
        defer { store.discardBodiesNow() }
        PreviewFixture.seed(store)
        let position = store.selectedID
        let rows = store.order
        _ = capture.startForTesting(socket: try EventSocket(), bodies: nil)
        try Data((input + "!").utf8).write(to: url)
        do { try await capture.openCapture(from: url); XCTFail("Unconfirmed Open proceeded") } catch CaptureFileError.changed {}
        XCTAssertEqual(capture.phase, .starting)
        do { try await capture.openCapture(from: url, stoppingCapture: true); XCTFail("Invalid HAR was adopted") }
        catch HARImport.Problem.invalid {}
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(store.order, rows)
        XCTAssertEqual(store.selectedID, position)
        XCTAssertTrue(spoolNames(root).isEmpty)

        try Data(input.utf8).write(to: url)
        try await capture.openCapture(from: url)
        let selected = try XCTUnwrap(store.selected)
        let spool = try XCTUnwrap(store.bodySpool(for: selected))
        let request = try XCTUnwrap(BodyRequest(flow: selected, side: .response))
        var reader: BodyReader? = try spool.open(request.name)
        do { try await capture.openCapture(from: url); XCTFail("Replacement ignored a pinned reader") }
        catch CaptureFileError.bodyBudget {}
        XCTAssertEqual(store.selectedID, selected.id)
        XCTAssertEqual(store.presentationID, spool.id)
        XCTAssertEqual(try reader?.readAll(), Data("data".utf8))
        XCTAssertEqual(spoolNames(root), [spool.id])
        reader = nil
        try await capture.openCapture(from: url)
        XCTAssertNotEqual(store.presentationID, spool.id)
    }
}
