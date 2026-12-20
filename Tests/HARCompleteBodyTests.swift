import Foundation
import XCTest
@testable import Mitten

@MainActor
final class HARCompleteBodyTests: HARExportTestCase {
    private final class Chunks: WireSource {
        let data: Data
        let step: Int
        var largestRead = 0
        var end: Int?

        init(_ data: Data, step: Int) {
            self.data = data
            self.step = step
        }

        var length: Int { data.count }

        func read(_ range: Range<Int>) throws -> Data {
            largestRead = max(largestRead, range.count)
            let upper = min(range.upperBound, range.lowerBound + step, end ?? length)
            guard upper > range.lowerBound else { return Data() }
            return data.subdata(in: range.lowerBound..<upper)
        }
    }

    func testCompleteUTF16JSONAndFormRedactionAcrossOneByteReads() throws {
        let json = #"{"n":1234567890123456789012345678901234567890,"n":-0.00e+9,"p\u0061ssword":{"x":[null,true,false,"DUMMY_HIDDEN"]},"password":0,"\uD83E\uDDE4":"🧤","ok":"café"}"#
        let littleEndian = try XCTUnwrap(json.data(using: .utf16LittleEndian))
        let form = "first=%F0%9F%A7%A4&%74oken=DUMMY_FORM&api%5Fkey=%C3%A9&x=&x=a=b"
        let rawForm = Data(form.utf8)
        let flow = TrafficFlow(id: "structured", request: complete(rawForm, type: "application/x-www-form-urlencoded"),
                               response: complete(littleEndian, type: "application/problem+json; charset=utf-16le"))
        let url = try makeTemporaryDirectory().appendingPathComponent("structured.har")
        try HARExport(flows: [flow]).write(to: url) {
            Chunks($0.side == .response ? littleEndian : rawForm, step: 1)
        }
        let bytes = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("DUMMY_"))
        let entry = try XCTUnwrap(entries(bytes).first)
        let request = try XCTUnwrap(entry["request"] as? Object)
        let post = try XCTUnwrap(request["postData"] as? Object)
        XCTAssertEqual(post["text"] as? String, "first=%F0%9F%A7%A4&%74oken=%5BREDACTED%5D&api%5Fkey=%5BREDACTED%5D&x=&x=a=b")
        let (_, content) = try responseContent(entry)
        XCTAssertEqual(content["size"] as? Int, littleEndian.count)
        XCTAssertEqual(content["mimeType"] as? String, "application/problem+json")
        XCTAssertEqual(content["text"] as? String,
                       #"{"n":1234567890123456789012345678901234567890,"n":-0.00e+9,"p\u0061ssword":"[REDACTED]","password":"[REDACTED]","\uD83E\uDDE4":"🧤","ok":"café"}"#)
    }

    func testBracketedFormCredentialsInCompleteReopenedAndMissingBodyExports() throws {
        let type = "application/x-www-form-urlencoded"
        let form = "item=caf%C3%A9+%2B&client_assertion=FORM_FLAT_ONE&client%5Fassertion=FORM_FLAT_TWO"
            + "&oauth[client_assertion]=FORM_NESTED_ONE&oauth%5Bclient%5Fassertion%5D=FORM_NESTED_TWO"
            + "&clients[][oauth][verification_uri_complete]=FORM_NESTED_THREE&client_assertion[2]=FORM_INDEXED"
            + "&item=&oauth%5Blabel%5D=ordinary&item=last"
        let masked = "item=caf%C3%A9+%2B&client_assertion=%5BREDACTED%5D&client%5Fassertion=%5BREDACTED%5D"
            + "&oauth[client_assertion]=%5BREDACTED%5D&oauth%5Bclient%5Fassertion%5D=%5BREDACTED%5D"
            + "&clients[][oauth][verification_uri_complete]=%5BREDACTED%5D&client_assertion[2]=%5BREDACTED%5D"
            + "&item=&oauth%5Blabel%5D=ordinary&item=last"
        let responseForm = "result=ordinary-response&oauth%5Bsaml_response%5D=FORM_RESPONSE_SECRET"
        let requestBytes = Data(form.utf8)
        let responseBytes = Data(responseForm.utf8)
        var request = complete(requestBytes, type: type, preview: .init(kind: .text, text: form, mime: type))
        request.headers?.append(Header("Authorization", "Bearer FORM_APP_AUTH"))
        var reply = complete(responseBytes, type: type, preview: .init(kind: .text, text: responseForm, mime: type))
        reply.headers?.append(Header("X-Receipt", "response-header"))
        let flow = TrafficFlow(id: "form", method: "POST", status: 200, request: request, response: reply)
        let dir = try makeTemporaryDirectory()
        let store = FlowStore()
        var file = store.snapshot()
        var previewOnly = flow
        previewOnly.request.stored = nil
        previewOnly.response.stored = nil
        file.flows = [previewOnly]
        let native = dir.appendingPathComponent("form.mitten")
        try file.write(to: native)
        try store.restore(CaptureFile.read(from: native), name: native.lastPathComponent)
        let reopened = try XCTUnwrap(store.snapshot().flows.first)
        XCTAssertEqual(reopened.request, previewOnly.request)
        XCTAssertEqual(reopened.response, previewOnly.response)

        let url = dir.appendingPathComponent("form.har")
        for variant in ["complete", "reopened", "missing"] {
            if variant == "reopened" {
                try HARExport(flows: [reopened]).write(to: url)
            } else {
                try HARExport(flows: [flow]).write(to: url) { body in
                    variant == "complete" ? Chunks(body.side == .response ? responseBytes : requestBytes, step: 1) : nil
                }
            }
            let bytes = try Data(contentsOf: url)
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("FORM_"), variant)
            let entry = try XCTUnwrap(entries(bytes).first)
            let request = try XCTUnwrap(entry["request"] as? Object)
            XCTAssertEqual((request["postData"] as? Object)?["text"] as? String, masked, variant)
            let (response, content) = try responseContent(entry)
            XCTAssertEqual(response["status"] as? Int, 200, variant)
            XCTAssertTrue((response["headers"] as? [Object])?.contains {
                ($0["name"] as? String)?.lowercased() == "x-receipt" && $0["value"] as? String == "[REDACTED]"
            } == true, variant)
            XCTAssertEqual(content["text"] as? String, "result=ordinary-response&oauth%5Bsaml_response%5D=%5BREDACTED%5D", variant)
            XCTAssertEqual((request["comment"] as? String)?.contains("Complete body unavailable") == true,
                           variant == "missing", variant)
        }
    }

    func testVerifiedCompressedLargeJSONUsesFullBodyAndOriginalSizes() throws {
        let text = String(repeating: "x", count: 2 * BodyDecoder.step)
        let secret = "DUMMY_LARGE_SECRET" + text
        let data = Data(("{\"visible\":\"" + text + "\",\"credential\":\"" + secret + "\",\"end\":7}").utf8)
        let wire = try (data as NSData).compressed(using: .zlib) as Data
        let directory = try makeTemporaryDirectory()
        let root = directory.appendingPathComponent("private/spool", isDirectory: true)
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        defer { spool.discardNow() }
        let flow = TrafficFlow(id: "large", response: complete(wire, type: "application/json", encoding: "deflate",
                                                             preview: .init(kind: .unavailable)))
        try spool.write("large.response", contents: wire)
        let url = directory.appendingPathComponent("large.har")
        try HARExport(flows: [flow]).write(to: url) { try spool.open($0.name) }
        let result = try XCTUnwrap(entries(Data(contentsOf: url)).first)
        let (response, content) = try responseContent(result)
        XCTAssertEqual(response["bodySize"] as? Int, wire.count)
        XCTAssertNil(response["comment"])
        XCTAssertEqual(content["size"] as? Int, data.count)
        XCTAssertEqual(content["compression"] as? Int, data.count - wire.count)
        XCTAssertEqual(content["text"] as? String, "{\"visible\":\"" + text + "\",\"credential\":\"[REDACTED]\",\"end\":7}")
    }

    func testCompleteBinaryDecodesBeforeEncodingAndRedactionDefaultsToOmission() throws {
        let raw = Data((0..<260).map { UInt8(truncatingIfNeeded: $0) })
        let wire = try (raw as NSData).compressed(using: .zlib) as Data
        let plan = complete(wire, type: "application/octet-stream", encoding: "deflate")
        let untyped = complete(raw, type: "")
        let flow = TrafficFlow(id: "binary", request: untyped, response: plan)
        let url = try makeTemporaryDirectory().appendingPathComponent("binary.har")
        let source: (BodyRequest) -> WireSource = { Chunks($0.side == .response ? wire : raw, step: 2) }
        try HARExport(flows: [flow]).write(to: url, openBody: source)
        var entry = try XCTUnwrap(entries(Data(contentsOf: url)).first)
        var request = try XCTUnwrap(entry["request"] as? Object)
        XCTAssertNil(request["postData"])
        var (_, content) = try responseContent(entry)
        XCTAssertNil(content["text"])
        XCTAssertNil(content["encoding"])
        XCTAssertEqual(content["size"] as? Int, raw.count)

        try HARExport(flows: [flow], redacted: false).write(to: url, openBody: source)
        entry = try XCTUnwrap(entries(Data(contentsOf: url)).first)
        request = try XCTUnwrap(entry["request"] as? Object)
        let post = try XCTUnwrap(request["postData"] as? Object)
        XCTAssertEqual(post["_encoding"] as? String, "base64")
        XCTAssertEqual(post["text"] as? String, raw.base64EncodedString())
        (_, content) = try responseContent(entry)
        XCTAssertEqual(content["encoding"] as? String, "base64")
        XCTAssertEqual(content["text"] as? String, raw.base64EncodedString())
        XCTAssertEqual(content["size"] as? Int, raw.count)
    }

    func testEDNHARKeepsTextOnlyWhenUnredactedAndDecodable() throws {
        let type = "application/edn; charset=utf-8"
        let text = "{:value #mitten/item \"café ☕\"  :token \"DUMMY_EDN\"}\n"
        let raw = Data(text.utf8)
        let invalid = Data([0xff, 0x0a])
        let validFlow = TrafficFlow(id: "edn-text", method: "PUT", url: "https://example.test/edn",
                                    request: complete(raw, type: type, preview: .init(kind: .text, text: text, mime: "application/edn")))
        let invalidFlow = TrafficFlow(id: "edn-invalid", method: "PUT", url: "https://example.test/edn-invalid",
                                      request: complete(invalid, type: type, preview: .init(kind: .binary, mime: "application/edn")))
        let flows = [validFlow, invalidFlow]
        let url = try makeTemporaryDirectory().appendingPathComponent("edn.har")
        let openBody: (BodyRequest) -> WireSource = { Chunks($0.flowID == validFlow.id ? raw : invalid, step: 1) }

        try HARExport(flows: flows, redacted: false).write(to: url, openBody: openBody)
        let requests = try entries(Data(contentsOf: url)).map { try XCTUnwrap($0["request"] as? Object) }
        let post = try XCTUnwrap(requests[0]["postData"] as? Object)
        XCTAssertEqual(post["mimeType"] as? String, type)
        XCTAssertEqual(Data(try XCTUnwrap(post["text"] as? String).utf8), raw)
        XCTAssertEqual(requests[0]["bodySize"] as? Int, raw.count)
        XCTAssertEqual(requests[1]["bodySize"] as? Int, invalid.count)
        XCTAssertNil(requests[1]["postData"])
        XCTAssertEqual(requests[1]["comment"] as? String, HARBodyProblem.charset.note)

        for reader in [nil, openBody] as [((BodyRequest) -> WireSource)?] {
            try HARExport(flows: flows).write(to: url, openBody: reader)
            let archive = try Data(contentsOf: url)
            XCTAssertFalse(String(decoding: archive, as: UTF8.self).contains("DUMMY_EDN"))
            for entry in try entries(archive) {
                XCTAssertNil(try XCTUnwrap(entry["request"] as? Object)["postData"])
            }
        }
    }

    func testLateInvalidBodiesRollbackAndMissingReaderUsesPreview() throws {
        let prefix = #"{"note":"DUMMY_MARKER_THAT_MUST_BE_DISCARDED","token":"DUMMY_MASKED""#
        let json = Data((prefix + "}").utf8)
        let encoded = try (json as NSData).compressed(using: .zlib) as Data
        let brokenCoding = Data(encoded.dropLast(2))
        let invalidJSON = Data((prefix + #","x":["\uD800",1]}"#).utf8)
        let invalidForm = Data("note=DUMMY_STAGED&oauth%5Bclient_assertion%5D=DUMMY_FORM&tail=wrong%E2%9".utf8)
        let invalidCharset = json + Data([0xf4, 0x90, 0x80, 0x80])
        let bodies: [(Data, String, String?)] = [
            (brokenCoding, "application/json", "deflate"),
            (invalidJSON, "application/json", nil),
            (invalidForm, "application/x-www-form-urlencoded", nil),
            (invalidCharset, "application/json", nil),
            (json, "application/json", nil), // Source ends early despite its recorded size.
            (json, "application/json", nil) // Missing source uses the existing sanitized preview.
        ]
        let preview = BodyPreview(kind: .text, text: #"{"password":"DUMMY_PREVIEW","preview":true}"#, mime: "application/json")
        let flows = bodies.enumerated().map { index, body in
            TrafficFlow(id: String(index), response: complete(body.0, type: body.1, encoding: body.2, preview: preview))
        }
        let url = try makeTemporaryDirectory().appendingPathComponent("omit.har")
        try HARExport(flows: flows).write(to: url) { request in
            let index = try XCTUnwrap(Int(request.flowID))
            if index == 5 { return nil }
            let source = Chunks(bodies[index].0, step: 2)
            if index == 4 { source.end = source.length - 1 }
            return source
        }
        let data = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("DUMMY_"))
        let exported = try entries(data)
        XCTAssertEqual(exported.count, bodies.count)
        for entry in exported.dropLast() {
            let (response, content) = try responseContent(entry)
            XCTAssertNil(content["text"])
            XCTAssertEqual(content["size"] as? Int, -1)
            XCTAssertTrue((response["comment"] as? String)?.contains("omitted") == true)
        }
        let (response, content) = try responseContent(XCTUnwrap(exported.last))
        XCTAssertTrue((response["comment"] as? String)?.contains("unavailable") == true)
        XCTAssertEqual(content["text"] as? String, #"{"password":"[REDACTED]","preview":true}"#)
    }

    func testCompleteDecoderLimitsExpansionAndStreamsRedactionInBoundedWrites() throws {
        let padding = Data(repeating: 120, count: 3 * BodyDecoder.step)
        let data = Data(#"{"padding":""#.utf8) + padding + Data(#"","secret":"DUMMY_TOKEN"}"#.utf8)
        let coded = try (data as NSData).compressed(using: .zlib) as Data
        let source = Chunks(coded, step: 8192)
        let flow = TrafficFlow(id: "bounded", response: complete(coded, type: "application/json", encoding: "deflate"))
        let request = try XCTUnwrap(BodyRequest(flow: flow, side: .response))
        let limited = HARCompleteBody(request: request, source: source, redacted: true, decodedLimit: 1 << 20)
        var bytesWritten = 0
        XCTAssertThrowsError(try limited.stream { bytesWritten += $0.count }) {
            guard case HARBodyProblem.limit = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(bytesWritten, 1 << 20)
        let allowed = HARCompleteBody(request: request, source: source, redacted: true, decodedLimit: 4 << 20)
        var chunks = 0
        let size = try allowed.stream {
            chunks += 1
            XCTAssertLessThanOrEqual($0.count, HARBodyStringWriter.chunkSize + 16)
        }
        XCTAssertGreaterThan(chunks, 40)
        XCTAssertEqual(size, data.count)
        XCTAssertLessThanOrEqual(source.largestRead, BodyLoader.readStep)
    }

    func testCompleteRedactionRejectsAmbiguousGrammarAndOverBudgetKeys() throws {
        let ambiguous = [
            "[01]", #"{"password":truefalse}"#, #"{"password":-}"#, #"{"x":1e+}"#, #"{"x":1.}"#,
            #"{"x":[],"y":{,}}"#, #"{"x":[9,]}"#, #"{"password":{"x":"\uDC00"}}"#, #"{"x":"\z"}"#,
            #"{"password": "a"}[]"#, #""top-level string""#, "{\"\(String(repeating: "a", count: BodyPreview.limit))\":0}"
        ]
        let forms = ["note=1&", "note=1;token=2", "note=%C0%AF", "note=%ff", "note=%a", "%=name", "=name", "name"]
        for raw in ambiguous {
            var redactor = HARJSONRedactor()
            XCTAssertThrowsError(try {
                for byte in raw.utf8 { _ = try redactor.accept(Data([byte])) }
                try redactor.finish()
            }(), raw.utf8.count < 64 ? raw : "Overlong key")
        }
        for raw in forms {
            var redactor = try HARFormRedactor()
            XCTAssertThrowsError(try {
                for byte in raw.utf8 { _ = try redactor.accept(Data([byte])) }
                try redactor.finish()
            }(), raw)
        }
    }

    func testDeliveredCompleteResponseKeepsUnknownWireSize() throws {
        let raw = Data(#"{"token":"DUMMY_URL_SESSION","n":17}"#.utf8)
        var delivered = complete(raw, type: "application/json")
        delivered.headers?.append(Header("Content-Encoding", "gzip"))
        delivered.stored?.urlSessionDelivered = true
        let url = try makeTemporaryDirectory().appendingPathComponent("delivered.har")
        try HARExport(flows: [TrafficFlow(id: "delivered", response: delivered)]).write(to: url) { _ in WireBytes(raw) }
        let entry = try XCTUnwrap(entries(Data(contentsOf: url)).first)
        let (response, content) = try responseContent(entry)
        XCTAssertEqual(response["bodySize"] as? Int, -1)
        XCTAssertEqual(content["size"] as? Int, raw.count)
        XCTAssertNil(content["compression"])
        XCTAssertEqual(content["text"] as? String, #"{"token":"[REDACTED]","n":17}"#)
    }

    func testInvalidDeclaredCharsetOmitsBodyEvenWithRedactionOff() throws {
        let text = "DUMMY_INVALID_TEXT"
        let raw = try XCTUnwrap(text.data(using: .utf16LittleEndian)) + Data([65])
        let buffer = Chunks(raw, step: 1)
        let preview = BodyPreview(kind: .text, text: text, mime: "text/plain")
        let flow = TrafficFlow(id: "invalid", response: complete(raw, type: "text/plain; charset=utf-16le", preview: preview))
        let url = try makeTemporaryDirectory().appendingPathComponent("invalid-charset.har")
        try HARExport(flows: [flow], redacted: false).write(to: url) { _ in buffer }
        let data = try Data(contentsOf: url)
        let entry = try XCTUnwrap(entries(data).first)
        let (response, content) = try responseContent(entry)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(text))
        XCTAssertNil(content["text"])
        XCTAssertNil(content["encoding"])
        XCTAssertTrue((response["comment"] as? String)?.contains("text encoding") == true)
    }

    func testCompleteRedactionRejectsConflictingCharsetMetadataAndStatefulForms() throws {
        let json = Data(#"{"+AHAAYQBzAHMAdwBvAHIAZA-":"DUMMY_CONFLICT"}"#.utf8)
        let form = Data("%2BAHAAYQBzAHMAdwBvAHIAZA%2D=DUMMY_UTF7_FORM".utf8)
        let utf8 = "application/json; charset=utf-8"
        let utf7 = "application/json; charset=utf-7"
        var headers = complete(json, type: utf8)
        headers.headers?.insert(Header("Content-Type", utf7), at: 0)
        var stored = complete(json, type: utf8)
        stored.stored?.contentType = utf7
        var truncated = complete(json, type: utf8)
        truncated.headersTruncated = true
        var missing = complete(json, type: utf8)
        missing.headers = nil
        let duplicate = complete(json, type: utf8 + "; Charset=utf-7")
        let extended = complete(json, type: utf8 + "; charset*=us-ascii''utf-7")
        let unsafeForm = complete(form, type: "application/x-www-form-urlencoded; charset=utf-7")
        let flows = [headers, stored, truncated, missing, duplicate, extended, unsafeForm].enumerated().map {
            TrafficFlow(id: String($0.offset), response: $0.element)
        }
        let url = try makeTemporaryDirectory().appendingPathComponent("ambiguous.har")
        try HARExport(flows: flows).write(to: url) { request in
            XCTFail("Ambiguous structured body opened: \(request.flowID)")
            return WireBytes(request.flowID == "6" ? form : json)
        }
        let data = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("DUMMY_"))
        for entry in try entries(data) {
            let (response, content) = try responseContent(entry)
            XCTAssertNil(content["text"])
            XCTAssertTrue((response["comment"] as? String)?.contains("reliably redacted") == true)
        }
    }

    func testDuplicateContentTypeUsesTheSameDeclarationWithOrWithoutTheCompleteBody() throws {
        let preview = #"{"password":"DUMMY_DUPLICATE","label":"café"}"#
        let wire = try XCTUnwrap(preview.data(using: .isoLatin1))
        let first = "application/json; charset=us-ascii"
        let type = "application/json; charset=iso-8859-1"
        let url = try makeTemporaryDirectory().appendingPathComponent("duplicate-type.har")
        let stored: (BodyRequest) -> WireSource? = { _ in WireBytes(wire) }
        let missing: (BodyRequest) -> WireSource? = { _ in nil }
        let sources: [(open: ((BodyRequest) -> WireSource?)?, previewHasType: Bool)] = [(nil, true), (missing, false), (stored, true)]
        for truncated in [false, true] {
            // Match the buffered response fields asserted against the pinned engine in engine_test_capture.py.
            let headers = [["content-type", first]] + (truncated
                ? Array(repeating: ["X", "v"], count: MessageLimits.headerCount - 1)
                : [["Content-Type", type], ["content-length", String(wire.count)]])
            let body: Object = ["kind": "text", "text": preview, "mime": "application/json", "contentType": type,
                                "byteCount": wire.count, "truncated": false, "replayUTF8": false]
            let response: Object = ["headers": headers, "headersTruncated": truncated, "body": body]
            let event: Object = ["v": 1, "sessionID": "har", "type": "response", "flowID": "duplicate-type",
                                 "status": 200, "response": response]
            let responseEvent = try JSONDecoder().decode(FlowEvent.self, from: JSONSerialization.data(withJSONObject: event))
            XCTAssertTrue(responseEvent.isValid)
            for (source, previewHasType) in sources {
                var flow = TrafficFlow(id: "duplicate-type")
                flow.apply(responseEvent, origin: nil)
                if source != nil {
                    flow.response.stored = StoredBody(bytes: wire.count, complete: true, contentType: type)
                }
                if !previewHasType { flow.response.body?.contentType = nil }
                try HARExport(flows: [flow], redacted: false).write(to: url, openBody: source)
                let (response, content) = try responseContent(XCTUnwrap(entries(Data(contentsOf: url)).first))
                XCTAssertEqual(content["mimeType"] as? String, type)
                XCTAssertEqual(content["text"] as? String, preview)
                XCTAssertEqual(response["headers"] as? [[String: String]], headers.map { ["name": $0[0], "value": $0[1]] })

                try HARExport(flows: [flow]).write(to: url, openBody: source)
                let data = try Data(contentsOf: url)
                let (redactedResponse, redactedContent) = try responseContent(XCTUnwrap(entries(data).first))
                XCTAssertNil(redactedContent["text"])
                XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("DUMMY_DUPLICATE"))
                XCTAssertTrue((redactedResponse["comment"] as? String)?.contains("reliably redacted") == true)
            }
        }
    }

    func testLatin1FormRedactsEncodedKeysAndPreservesNonUTF8Values() throws {
        let raw = try XCTUnwrap("raw=café&p%61ssword=%E9DUMMY_LATIN1&note=%E9".data(using: .isoLatin1))
        let msg = complete(raw, type: #"application/x-www-form-urlencoded; charset="iso-8859-1""#)
        let url = try makeTemporaryDirectory().appendingPathComponent("form-latin1.har")
        try HARExport(flows: [TrafficFlow(id: "latin1", response: msg)]).write(to: url) { _ in Chunks(raw, step: 1) }
        let entry = try XCTUnwrap(entries(Data(contentsOf: url)).first)
        let (response, content) = try responseContent(entry)
        XCTAssertEqual(content["text"] as? String, "raw=café&p%61ssword=%5BREDACTED%5D&note=%E9")
        XCTAssertEqual(content["size"] as? Int, raw.count)
        let mime = "application/x-www-form-urlencoded; charset=iso-8859-1"
        XCTAssertEqual(content["mimeType"] as? String, mime)
        XCTAssertEqual((response["headers"] as? [[String: String]])?.first?["value"], mime)
    }

    func testUnsafePreviewCharsetIsOmittedInLegacyAndSnapshotFallbacks() throws {
        let text = #"{"+AHAAYQBzAHMAdwBvAHIAZA-":"DUMMY_PREVIEW_CHARSET"}"#
        let body = BodyPreview(kind: .text, text: text, mime: "application/json")
        let raw = Data(text.utf8)
        let type = "application/json; charset=utf-7"
        let missingReader = complete(raw, type: type, preview: body)
        var absent = missingReader
        absent.stored = nil
        var incomplete = missingReader
        incomplete.stored?.complete = false
        var conflicting = complete(raw, type: "application/json; charset=utf-8", preview: body)
        conflicting.headers?.insert(Header("Content-Type", type), at: 0)
        var truncated = conflicting
        truncated.headers = []
        truncated.headersTruncated = true
        let flows = [absent, incomplete, missingReader, conflicting, truncated].enumerated().map {
            TrafficFlow(id: String($0.offset), response: $0.element, isLocallySent: true)
        }
        let url = try makeTemporaryDirectory().appendingPathComponent("preview-charset.har")
        let missing: (BodyRequest) -> WireSource? = { _ in nil }
        let sources: [((BodyRequest) -> WireSource?)?] = [nil, missing]
        for openBody in sources {
            try HARExport(flows: flows).write(to: url, openBody: openBody)
            let data = try Data(contentsOf: url)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("DUMMY_"))
            for entry in try entries(data) {
                let (response, content) = try responseContent(entry)
                XCTAssertNil(content["text"])
                XCTAssertTrue((response["comment"] as? String)?.contains("reliably redacted") == true)
            }
        }

        let delivered = TrafficFlow(id: "encoded", response: missingReader, isLocallySent: true)
        try HARExport(flows: [delivered]).write(to: url) { _ in WireBytes(raw) }
        let data = try Data(contentsOf: url)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("DUMMY_"))
        let (_, content) = try responseContent(XCTUnwrap(entries(data).first))
        if let redacted = content["text"] as? String {
            XCTAssertEqual(redacted, #"{"password":"[REDACTED]"}"#)
        }
    }
}
