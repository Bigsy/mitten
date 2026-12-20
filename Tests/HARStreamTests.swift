import Foundation
import XCTest
@testable import Mitten

@MainActor
final class HARStreamTests: HARExportTestCase {
    func testStreamsPreviewTextWithoutChangingParsedHAR() throws {
        let boundary = HARBodyStringWriter.chunkSize
        let controls = String(decoding: Array(UInt8(0)...31), as: UTF8.self)
        let text = String(repeating: "a", count: boundary - 1) + "🧤e\u{0301}/\\\"" + controls + "\u{2028}\u{2029}"
        let requestBody = BodyPreview(kind: .text, text: text, truncated: true,
                                      mime: "text/plain", byteCount: text.utf8.count + 123)
        let responseBody = BodyPreview(kind: .text, text: "", mime: "text/plain", byteCount: 0)
        let flows = [
            TrafficFlow(id: "tunnel-first", tunnel: FlowTunnel(key: "test")),
            TrafficFlow(id: "text", method: "POST", url: "https://parcel.test/text",
                        request: .init(headers: [], body: requestBody), response: .init(headers: [], body: responseBody)),
            TrafficFlow(id: "tunnel-middle", tunnel: FlowTunnel(key: "test")),
            TrafficFlow(id: "next", url: "https://parcel.test/next", response: .init(headers: [], body: requestBody)),
            TrafficFlow(id: "tunnel-last", tunnel: FlowTunnel(key: "test"))
        ]
        let url = try makeTemporaryDirectory().appendingPathComponent("text.har")
        try HARExport(flows: flows, redacted: false).write(to: url)
        let archive = try entries(Data(contentsOf: url))
        XCTAssertEqual(archive.count, 2)
        let request = try XCTUnwrap(archive.first?["request"] as? Object)
        XCTAssertEqual(request["bodySize"] as? Int, requestBody.byteCount)
        let postData = try XCTUnwrap(request["postData"] as? [String: String])
        XCTAssertEqual(postData["mimeType"], "text/plain")
        XCTAssertTrue(try XCTUnwrap(postData["text"]).utf8.elementsEqual(text.utf8))
        let response = try XCTUnwrap(archive.first?["response"] as? Object)
        let content = try XCTUnwrap(response["content"] as? Object)
        XCTAssertEqual(content["text"] as? String, "")
        XCTAssertEqual(content["size"] as? Int, 0)
        let nextRequest = try XCTUnwrap(archive.last?["request"] as? Object)
        XCTAssertEqual(nextRequest["url"] as? String, "https://parcel.test/next")
        XCTAssertNil(nextRequest["postData"])
        let nextResponse = try XCTUnwrap(archive.last?["response"] as? Object)
        let nextContent = try XCTUnwrap(nextResponse["content"] as? Object)
        let nextText = try XCTUnwrap(nextContent["text"] as? String)
        XCTAssertTrue(nextText.utf8.elementsEqual(text.utf8))
        XCTAssertEqual(nextContent["size"] as? Int, requestBody.byteCount)
    }

    func testStreamsBase64AcrossUnalignedChunksWithPaddingOnlyAtEnd() throws {
        let backing = Data((0..<258).map { UInt8(truncatingIfNeeded: $0) })
        for count in [0, 1, 2, 3, 254, 255, 256] {
            let original = backing[1..<(1 + count)]
            for width in [1, 2, 5, 11] {
                var encoded = Data()
                try HARBodyStringWriter.write(encoding: .base64, to: { encoded.append($0) }) { append in
                    try append(Data())
                    for start in stride(from: original.startIndex, to: original.endIndex, by: width) {
                        try append(original[start..<min(start + width, original.endIndex)])
                        try append(Data())
                    }
                }
                let string = try JSONDecoder().decode(String.self, from: encoded)
                XCTAssertEqual(string, original.base64EncodedString())
                XCTAssertEqual(Data(base64Encoded: string), original)
            }
        }
    }

    func testLargeBodyOutputProgressesInBoundedChunks() throws {
        let blocks = 256
        let chunkSize = HARBodyStringWriter.chunkSize
        // Each input crosses the writer's internal split. Repeat it without allocating an entire body.
        var chunk = Data(repeating: 65, count: chunkSize * 4 + 3)
        chunk[chunkSize - 1] = 1
        chunk[chunkSize] = 34
        let inputSize = chunk.count * blocks
        for encoding in [HARBodyStringWriter.Encoding.utf8, .base64] {
            var written = 0
            try HARBodyStringWriter.write(encoding: encoding, to: { output in
                XCTAssertLessThanOrEqual(output.count, chunkSize * 6)
                written += output.count
            }) { append in
                for index in 0..<blocks {
                    try append(chunk)
                    XCTAssertGreaterThanOrEqual(written, (index + 1) * chunk.count)
                }
            }
            let expected = encoding == .utf8 ? inputSize + blocks * 6 : ((inputSize + 2) / 3) * 4
            XCTAssertEqual(written, expected + 2)
        }
    }

    func testStreamFailureKeepsExistingFileAndRemovesPartialExport() throws {
        struct SourceFailure: Error {}
        let directory = try makeTemporaryDirectory()
        let url = directory.appendingPathComponent("existing.har")
        let original = Data("existing export".utf8)
        try original.write(to: url)
        XCTAssertThrowsError(try writeCaptureFileAtomically(to: url) { file in
            try HARBodyStringWriter.write(encoding: .utf8, to: { try file.write(contentsOf: $0) }) { append in
                try append(Data("first part".utf8))
                XCTAssertGreaterThan(try file.offset(), 1)
                throw SourceFailure()
            }
        }) { error in
            XCTAssertTrue(error is SourceFailure)
        }
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [url.lastPathComponent])
    }
}
