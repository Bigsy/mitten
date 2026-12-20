import CryptoKit
import Foundation
import XCTest
@testable import Mitten

/// Coded bodies made by the libraries real servers use (Python's gzip and zlib, brotli and compression.zstd),
/// which the bundled engine runtime ships. Generated once per test run.
enum CodingCorpus {
    static let names = ["plain", "gzip", "gzip-members", "deflate", "deflate-raw", "br", "zstd", "zstd-checked",
                        "zstd-frames", "gzip,br", "br,zstd", "deflate,gzip", "gzip,br,zstd", "bomb-gzip", "bomb-deflate",
                        "bomb-br", "bomb-zstd", "bomb-gzip,br", "zstd-wide", "large", "large-gzip",
                        "mock-text-at-limit", "mock-text-over-limit", "mock-binary-over-limit"]

    nonisolated(unsafe) private static var files: [String: Data]?
    nonisolated(unsafe) private static var problem: String?
    private static let lock = NSLock()

    static func data(_ name: String) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if files == nil && problem == nil { generate() }
        guard let data = files?[name] else {
            XCTFail(problem ?? "No corpus file \(name)")
            throw CocoaError(.fileNoSuchFile)
        }
        return data
    }

    static var plain: Data { get throws { try data("plain") } }

    private static func generate() {
        let engine = CaptureRuntime.embeddedEngine()
        guard FileManager.default.isExecutableFile(atPath: engine.path) else {
            problem = "The bundled engine is needed to make the corpus"
            return
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("mitten-corpus-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let script = base.appendingPathComponent("corpus.py")
            try #"""
            import gzip, json, os, threading, zlib
            OUT = \#(String(reflecting: base.path))

            def put(name, data):
                with open(os.path.join(OUT, name), "wb") as target:
                    target.write(data)

            def deflate(data, bits):
                coder = zlib.compressobj(6, zlib.DEFLATED, bits)
                return coder.compress(data) + coder.flush()

            def main():
                try:
                    import brotli
                    from compression import zstd
                    items = [{"id": i, "name": "parcel %d" % i, "tags": ["a", "é", "☃"], "note": "x" * (i % 61)}
                             for i in range(30000)]
                    doc = json.dumps(items, ensure_ascii=False).encode("utf-8")
                    put("plain", doc)
                    put("gzip", gzip.compress(doc))
                    put("gzip-members", gzip.compress(doc[:5000]) + gzip.compress(doc[5000:]))
                    put("deflate", deflate(doc, 15))
                    put("deflate-raw", deflate(doc, -15))
                    put("br", brotli.compress(doc, quality=5))
                    put("zstd", zstd.compress(doc))
                    put("zstd-checked", zstd.compress(doc, options={zstd.CompressionParameter.checksum_flag: 1}))
                    put("zstd-frames", zstd.compress(doc[:5000]) + zstd.compress(doc[5000:]))
                    # Content-Encoding lists codings in the order applied.
                    put("gzip,br", brotli.compress(gzip.compress(doc), quality=5))
                    put("br,zstd", zstd.compress(brotli.compress(doc, quality=5)))
                    put("deflate,gzip", gzip.compress(deflate(doc, 15)))
                    put("gzip,br,zstd", zstd.compress(brotli.compress(gzip.compress(doc), quality=5)))
                    zeros = bytes(16 << 20)
                    put("bomb-gzip", gzip.compress(zeros, 9))
                    text = (b"Parcel order.\n" * 300000)[:4 << 20]
                    put("mock-text-at-limit", gzip.compress(text))
                    put("mock-text-over-limit", gzip.compress(text + b"!"))
                    put("mock-binary-over-limit", gzip.compress(zeros + b"\xff"))
                    put("bomb-deflate", deflate(zeros, 15))
                    put("bomb-br", brotli.compress(zeros, quality=5))
                    put("bomb-zstd", zstd.compress(zeros))
                    put("bomb-gzip,br", brotli.compress(gzip.compress(zeros, 9), quality=5))
                    # A 128 MiB window, over the 8 MiB the zstd content coding allows (RFC 9659).
                    stream = zstd.ZstdCompressor(options={zstd.CompressionParameter.window_log: 27})
                    put("zstd-wide", stream.compress(doc * 4) + stream.flush())
                    large = json.dumps([dict(item, extra="y" * 64) for item in items * 2], ensure_ascii=False).encode("utf-8")
                    put("large", large)
                    put("large-gzip", gzip.compress(large))
                    put("done", b"ok")
                except Exception as error:
                    put("error", repr(error).encode())
                finally:
                    os._exit(0)

            threading.Thread(target=main).start()
            """#.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = engine
            process.arguments = ["-q", "--listen-host", "127.0.0.1", "--listen-port", "0",
                                 "--set", "confdir=\(base.appendingPathComponent("conf").path)", "-s", script.path]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            if let error = try? String(contentsOf: base.appendingPathComponent("error"), encoding: .utf8) {
                problem = "The corpus script failed: \(error)"
                return
            }
            var found: [String: Data] = [:]
            for name in names { found[name] = try Data(contentsOf: base.appendingPathComponent(name)) }
            files = found
        } catch {
            problem = "Could not make the corpus: \(error)"
        }
    }
}

final class BodyDecoderTests: XCTestCase {
    private struct Run {
        var outcome: BodyDecoder.Outcome
        var output = Data()
        var reads = 0
        var largestWrite = 0
    }

    private func decode(_ wire: Data, _ encoding: String?, cap: Int = .max, chunk: Int = 64 * 1024,
                        splitAt: Int? = nil, onWrite: (Data) -> Void = { _ in }) throws -> Run {
        var run = Run(outcome: .init(end: .complete, bytes: 0))
        var offset = 0
        run.outcome = try BodyDecoder.decode(encoding: encoding, cap: cap, read: {
            guard offset < wire.count else { return nil }
            run.reads += 1
            let size = offset == 0 ? splitAt ?? chunk : chunk
            let piece = wire.subdata(in: offset..<(offset + min(wire.count - offset, size)))
            offset += piece.count
            return piece
        }, write: { piece in
            run.largestWrite = max(run.largestWrite, piece.count)
            run.output.append(piece)
            onWrite(piece)
        })
        return run
    }

    func testEachEncodingDecodes() throws {
        let plain = try CodingCorpus.plain
        for (name, header) in [("gzip", "gzip"), ("gzip", "GZIP"), ("gzip-members", "gzip"), ("deflate", "deflate"),
                               ("deflate-raw", "deflate"), ("br", "br"), ("zstd", "zstd"), ("zstd-checked", "zstd"),
                               ("zstd-frames", "zstd"), ("plain", "identity"), ("plain", "")] {
            let run = try decode(try CodingCorpus.data(name), header)
            XCTAssertEqual(run.outcome, .init(end: .complete, bytes: plain.count), name)
            XCTAssertTrue(run.output == plain, name)
            XCTAssertLessThanOrEqual(run.largestWrite, BodyDecoder.step, name)
        }
        // One read of the whole body works as well as many small ones.
        XCTAssertTrue(try decode(try CodingCorpus.data("br"), "br", chunk: .max).output == plain)
        XCTAssertTrue(try decode(try CodingCorpus.data("deflate"), "deflate", chunk: 1_000).output == plain)
    }

    private var rawDeflateWithZlibPrefix: Data {
        // The first two bytes are also a zlib header. The wrapped stored block has inconsistent lengths.
        Data([0x78, 0x9C, 0x00, 0x63, 0xFF]) + Data(repeating: 65, count: 156) + Data([1, 0, 0, 0xFF, 0xFF])
    }

    func testRawDeflateWithAZlibPrefixDecodes() throws {
        let wire = rawDeflateWithZlibPrefix
        let plain = Data(repeating: 65, count: 156)
        for split in [nil, 1, 2, 3, 4, 5, 6, 7] {
            let full = try decode(wire, "deflate", cap: plain.count, chunk: .max, splitAt: split)
            XCTAssertEqual(full.outcome, .init(end: .complete, bytes: plain.count))
            XCTAssertEqual(full.output, plain)
            let capped = try decode(wire, "deflate", cap: plain.count - 1, chunk: .max, splitAt: split)
            XCTAssertEqual(capped.outcome, .init(end: .capped, bytes: plain.count - 1))
            XCTAssertEqual(capped.output, plain.dropLast())
            let partial = try decode(wire.prefix(20), "deflate", chunk: .max, splitAt: split)
            XCTAssertEqual(partial.outcome, .init(end: .truncated, bytes: 15, unfinished: .deflate))
            XCTAssertEqual(partial.output, plain.prefix(15))
            let firstByte = try decode(wire.prefix(6), "deflate", chunk: .max, splitAt: split)
            XCTAssertEqual(firstByte.outcome, .init(end: .truncated, bytes: 1, unfinished: .deflate))
            XCTAssertEqual(firstByte.output, plain.prefix(1))
            XCTAssertThrowsError(try decode(wire + Data([0]), "deflate", chunk: .max, splitAt: split)) {
                XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.deflate))
            }
        }
        let stacked = try decode(PreviewFixture.gzip(wire), "deflate, gzip", chunk: 1)
        XCTAssertEqual(stacked.outcome, .init(end: .complete, bytes: plain.count))
        XCTAssertEqual(stacked.output, plain)
        // Byte 2 also starts a reserved block type in the wrapped interpretation.
        let zeros = Data(count: 0x069C)
        let reserved = Data([0x78, 0x9C, 0x06, 0x63, 0xF9]) + zeros + Data([1, 0, 0, 0xFF, 0xFF])
        let decoded = try decode(reserved, "deflate", chunk: 1)
        XCTAssertEqual(decoded.outcome, .init(end: .complete, bytes: zeros.count))
        XCTAssertEqual(decoded.output, zeros)
    }

    func testPlausibleWrappedDeflateKeepsItsChecksumAndDictionaryChecks() throws {
        // This is valid both as wrapped and as raw deflate. The second raw stored block starts
        // at wire offset 417 and includes the wrapper's Adler-32 in its payload.
        var plain = Data(count: 65_123)
        plain.replaceSubrange(410..<415, with: [0x01, 0xC8, 0xFC, 0x37, 0x03])
        let wrapped = Data([0x78, 0x9C, 0x01, 0x63, 0xFE, 0x9C, 0x01]) + plain + Data([0xAD, 0xC0, 0x02, 0x00])
        var wrongChecksum = wrapped
        wrongChecksum[wrapped.count - 1] ^= 1
        // Another raw-valid input. Here the wrapped stream emits zero bytes before its bad checksum.
        let wrongEmptyChecksum = Data([0x08, 0x5B, 0x03, 0xA4, 0xFC]) + Data(count: 859) + Data([1, 0, 0, 0xFF, 0xFF])
        // FDICT replaces the initial block framing with a dictionary ID. This is also valid raw.
        let dictionary = Data([0x78, 0xBB, 0x06, 0x44, 0xF9]) + Data(count: 0x06BB) + Data([1, 0, 0, 0xFF, 0xFF])
        for split in [nil, 1, 2, 3, 4, 5, 6, 7] {
            let good = try decode(wrapped, "deflate", chunk: .max, splitAt: split)
            XCTAssertEqual(good.outcome, .init(end: .complete, bytes: plain.count))
            XCTAssertEqual(good.output, plain)
            for (wire, expected) in [(wrongChecksum, plain), (wrongEmptyChecksum, Data()), (dictionary, Data())] {
                var output = Data()
                XCTAssertThrowsError(try decode(wire, "deflate", chunk: .max, splitAt: split, onWrite: { output.append($0) })) {
                    XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.deflate))
                }
                XCTAssertEqual(output, expected)
            }
        }
        // Before a decision, EOF leaves plausible framing to zlib, including a definitive block error.
        XCTAssertEqual(try decode(wrapped.prefix(6), "deflate", chunk: 1).outcome,
                       .init(end: .truncated, bytes: 0, unfinished: .deflate))
        XCTAssertThrowsError(try decode(Data([0x78, 0x9C, 0x06]), "deflate", chunk: 1)) {
            XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.deflate))
        }
    }

    func testDeflateProbePropagatesReaderAndWriterErrors() {
        let wire = rawDeflateWithZlibPrefix
        let readError = BodyDecoder.Failure.incomplete(.deflate)
        var reads = 0
        XCTAssertThrowsError(try BodyDecoder.decode(encoding: "deflate", cap: .max, read: {
            reads += 1
            if reads == 1 { return wire.prefix(5) }
            throw readError
        }, write: { _ in XCTFail("The header probe emitted output") })) {
            XCTAssertEqual($0 as? BodyDecoder.Failure, readError)
        }
        XCTAssertEqual(reads, 2)

        let writeError = BodyDecoder.Failure.corrupt(.deflate)
        reads = 0
        var writes = 0
        XCTAssertThrowsError(try BodyDecoder.decode(encoding: "deflate", cap: .max, read: {
            reads += 1
            return reads == 1 ? wire : nil
        }, write: { piece in
            writes += 1
            XCTAssertEqual(piece, Data(repeating: 65, count: 156))
            throw writeError
        })) {
            XCTAssertEqual($0 as? BodyDecoder.Failure, writeError)
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(writes, 1)
    }

    func testDeflateProbeHonorsCancellationBeforeOutput() async {
        let wire = rawDeflateWithZlibPrefix
        for eof in [false, true] {
            let result = await Task.detached {
                var reads = 0
                return try BodyDecoder.decode(encoding: "deflate", cap: .max, read: {
                    reads += 1
                    if reads == 1 { return wire.prefix(5) }
                    XCTAssertEqual(reads, 2)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return eof ? nil : wire.dropFirst(5)
                }, write: { _ in XCTFail("The cancelled probe emitted output") })
            }.result
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        }
    }

    func testTwoStackedEncodingsDecodeInReverseOrder() throws {
        let plain = try CodingCorpus.plain
        for header in ["gzip,br", "br,zstd", "deflate,gzip"] {
            let run = try decode(try CodingCorpus.data(header), header.replacingOccurrences(of: ",", with: ", "))
            XCTAssertEqual(run.outcome.end, .complete, header)
            XCTAssertTrue(run.output == plain, header)
        }
        XCTAssertEqual(try BodyDecoder.codings("gzip, br"), [.br, .gzip])
        XCTAssertEqual(try BodyDecoder.codings("identity, zstd"), [.zstd])
    }

    func testMoreThanTwoEncodingsAreNotDecoded() throws {
        XCTAssertThrowsError(try decode(try CodingCorpus.data("gzip,br,zstd"), "gzip, br, zstd")) { error in
            XCTAssertEqual(error as? BodyDecoder.Failure, .unsupported("more than 2 stacked encodings"))
        }
    }

    func testUnknownEncodingsAreNotDecoded() {
        for (header, reason) in [("compress", "compress encoding"), ("unrecognized", "unrecognized content encoding"),
                                 ("gzip, exi", "exi encoding")] {
            XCTAssertThrowsError(try decode(Data("abc".utf8), header), header) { error in
                XCTAssertEqual(error as? BodyDecoder.Failure, .unsupported(reason))
                XCTAssertEqual((error as? BodyDecoder.Failure)?.label, "Not decoded: " + reason)
            }
        }
    }

    func testAnUnknownEncodingFallsBackToLabelledWireBytes() throws {
        let plain = try CodingCorpus.plain
        let request = BodyRequest(flowID: "flow", side: .response,
                                  stored: StoredBody(bytes: plain.count, complete: true, encoding: "compress"),
                                  contentType: "application/json")
        let shown = try BodyLoader.load(request, source: WireBytes(plain))
        XCTAssertEqual(shown.fallback, "Not decoded: compress encoding")
        XCTAssertEqual(shown.text?.utf8.count, plain.count)
        XCTAssertEqual(shown.label, "Not decoded: compress encoding: showing the body as captured")
        XCTAssertFalse(shown.isWhole)
        // A failing coding falls back the same way, and binary wire bytes are shown as binary.
        var corrupt = try CodingCorpus.data("gzip")
        corrupt[0] ^= 0xFF
        let failed = try BodyLoader.load(BodyRequest(flowID: "flow", side: .response,
                                                     stored: StoredBody(bytes: corrupt.count, complete: true, encoding: "gzip"),
                                                     contentType: "application/json"), source: WireBytes(corrupt))
        XCTAssertEqual(failed.fallback, "Could not decode gzip: the data is not valid gzip")
        XCTAssertEqual(failed.content, .binary)
        XCTAssertEqual(failed.total, corrupt.count)
    }

    func testTruncatedInputsDecodeTheirPrefix() throws {
        let plain = try CodingCorpus.plain
        for (name, header) in [("gzip", "gzip"), ("deflate", "deflate"), ("deflate-raw", "deflate"), ("br", "br"),
                               ("zstd", "zstd"), ("gzip,br", "gzip, br")] {
            let wire = try CodingCorpus.data(name)
            let run = try decode(wire.prefix(wire.count * 2 / 3), header)
            XCTAssertEqual(run.outcome.end, .truncated, name)
            XCTAssertNotNil(run.outcome.unfinished, name)
            XCTAssertGreaterThan(run.output.count, 0, name)
            XCTAssertLessThan(run.output.count, plain.count, name)
            XCTAssertTrue(plain.starts(with: run.output), name)
        }
        // Too short to start: nothing decoded, still truncated.
        for (name, header) in [("deflate", "deflate"), ("gzip", "gzip"), ("zstd", "zstd")] {
            let run = try decode(try CodingCorpus.data(name).prefix(1), header)
            XCTAssertEqual(run.outcome, .init(end: .truncated, bytes: 0, unfinished: ContentCoding(rawValue: header)), name)
        }
    }

    func testCorruptInputsFail() throws {
        // br has no magic number, so its damage is checked in the middle below.
        for (name, header, coding) in [("gzip", "gzip", ContentCoding.gzip), ("deflate", "deflate", .deflate),
                                       ("zstd", "zstd", .zstd)] {
            var wire = try CodingCorpus.data(name)
            // A damaged header.
            wire[wire.startIndex] ^= 0xFF
            XCTAssertThrowsError(try decode(wire, header), name) { XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(coding)) }
        }
        for (name, header, coding) in [("gzip", "gzip", ContentCoding.gzip), ("zstd-checked", "zstd", .zstd)] {
            var wire = try CodingCorpus.data(name)
            // Damage in the middle, caught by the stream's checksum.
            for offset in stride(from: wire.count / 2, to: wire.count / 2 + 64, by: 8) { wire[offset] ^= 0x5A }
            XCTAssertThrowsError(try decode(wire, header), name) { XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(coding)) }
        }
        // br has no checksum. This damage leaves its decoder waiting for more: the stream never ends.
        var damaged = try CodingCorpus.data("br")
        for offset in stride(from: damaged.count / 2, to: damaged.count / 2 + 64, by: 8) { damaged[offset] ^= 0x5A }
        do {
            let run = try decode(damaged, "br")
            XCTAssertEqual(run.outcome.end, .truncated)
            XCTAssertEqual(run.outcome.unfinished, .br)
        } catch {
            XCTAssertEqual(error as? BodyDecoder.Failure, .corrupt(.br))
        }
        // In a body kept whole, that is damage: the inspector shows the wire bytes, labelled.
        let shown = try BodyLoader.load(BodyRequest(flowID: "flow", side: .response,
                                                    stored: StoredBody(bytes: damaged.count, complete: true, encoding: "br"),
                                                    contentType: "application/json"), source: WireBytes(damaged))
        XCTAssertTrue(shown.fallback?.hasPrefix("Could not decode br") == true, "\(String(describing: shown.fallback))")
        var stacked = try CodingCorpus.data("gzip,br")
        for offset in stride(from: stacked.count / 2, to: stacked.count / 2 + 64, by: 8) { stacked[offset] ^= 0x5A }
        XCTAssertThrowsError(try decode(stacked, "gzip, br")) {
            XCTAssertTrue([.corrupt(.br), .corrupt(.gzip)].contains($0 as? BodyDecoder.Failure), "\($0)")
        }
        // Bytes after the end of the coded stream.
        for (name, header, coding) in [("gzip", "gzip", ContentCoding.gzip), ("deflate", "deflate", .deflate),
                                       ("br", "br", .br), ("zstd", "zstd", .zstd)] {
            let wire = try CodingCorpus.data(name) + Data("trailing".utf8)
            XCTAssertThrowsError(try decode(wire, header), name) { XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(coding)) }
        }
    }

    func testBombsStopAtTheCap() throws {
        let cap = 4 << 20
        for (name, header) in [("bomb-gzip", "gzip"), ("bomb-deflate", "deflate"), ("bomb-br", "br"), ("bomb-zstd", "zstd"),
                               ("bomb-gzip,br", "gzip, br")] {
            let wire = try CodingCorpus.data(name)
            let run = try decode(wire, header, cap: cap)
            XCTAssertEqual(run.outcome, .init(end: .capped, bytes: cap), name)
            XCTAssertEqual(run.output.count, cap, name)
            XCTAssertLessThanOrEqual(run.largestWrite, BodyDecoder.step, name)
            // 64 KiB of these inputs expands to far more than the cap: decoding stops without reading on.
            XCTAssertLessThanOrEqual(run.reads, 2, name)
            XCTAssertTrue(run.output.allSatisfy { $0 == 0 }, name)
        }
        // A cap equal to the whole decoded size is not reached; one byte less is.
        let zeros = try CodingCorpus.data("bomb-zstd")
        XCTAssertEqual(try decode(zeros, "zstd", cap: 16 << 20).outcome, .init(end: .complete, bytes: 16 << 20))
        XCTAssertEqual(try decode(zeros, "zstd", cap: (16 << 20) - 1).outcome, .init(end: .capped, bytes: (16 << 20) - 1))
        XCTAssertEqual(try decode(try CodingCorpus.data("bomb-gzip"), "gzip", cap: 16 << 20).outcome,
                       .init(end: .complete, bytes: 16 << 20))
        XCTAssertEqual(try decode(Data(count: 10), nil, cap: 4).outcome, .init(end: .capped, bytes: 4))
    }

    /// A zstd skippable frame: magic, length, then bytes a decoder must skip without output.
    private func skippable(_ count: Int) -> Data {
        var data = Data([0x50, 0x2A, 0x4D, 0x18])
        var length = UInt32(count).littleEndian
        data.append(Data(bytes: &length, count: 4))
        return data + Data(count: count)
    }

    func testStackedCodingsStopOnTheirWorkBudget() throws {
        // gzip around 3 MiB that zstd skips: the outer coding produces much, the inner nothing.
        let wire = PreviewFixture.gzip(skippable(3 << 20))
        let run = try decode(wire, "zstd, gzip", cap: 64)
        XCTAssertEqual(run.outcome, .init(end: .exhausted, bytes: 0))
        // Within the budget it completes, with nothing to show.
        XCTAssertEqual(try decode(PreviewFixture.gzip(skippable(64 * 1024)), "zstd, gzip", cap: 64).outcome, .init(end: .complete, bytes: 0))
        let shown = try BodyLoader.load(BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: wire.count, complete: true, encoding: "zstd, gzip")),
                                        source: WireBytes(wire), measureLimit: 64)
        XCTAssertTrue(shown.exhausted)
        XCTAssertNil(shown.total)
        XCTAssertEqual(shown.label, "Decoding stopped: its stacked codings expand too far to read")
        XCTAssertThrowsError(try BodySaver.save(BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: wire.count, complete: true, encoding: "zstd, gzip")),
                                                source: WireBytes(wire), as: .decoded,
                                                to: FileManager.default.temporaryDirectory.appendingPathComponent("never-\(UUID().uuidString)"),
                                                decodedLimit: 64)) {
            XCTAssertEqual($0 as? BodySaver.Problem, .exhausted)
        }
    }

    func testCancellationReachesStackedCodingsBeforeAnyOutput() async throws {
        let wire = PreviewFixture.gzip(skippable(48 << 20))
        let task = Task.detached { () throws -> BodyDecoder.Outcome in
            var offset = 0
            return try BodyDecoder.decode(encoding: "zstd, gzip", cap: .max, read: {
                guard offset < wire.count else { return nil }
                // Cancelled as the first wire bytes arrive; no final output ever comes.
                withUnsafeCurrentTask { $0?.cancel() }
                let piece = wire.subdata(in: offset..<min(wire.count, offset + 1024))
                offset += piece.count
                return piece
            }, write: { _ in XCTFail("nothing to write") })
        }
        let started = Date()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "($0)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testAZstdWindowOverEightMiBIsRefused() throws {
        XCTAssertThrowsError(try decode(try CodingCorpus.data("zstd-wide"), "zstd")) {
            XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.zstd))
        }
    }

    func testZstdChecksEveryFrameWindowBeforeOutput() throws {
        // Known content size (3), one final raw block. The window descriptor is the only difference.
        let limit = Data([0x28, 0xB5, 0x2F, 0xFD, 0x80, 0x68, 3, 0, 0, 0, 0x19, 0, 0, 97, 98, 99])
        var oversized = limit
        oversized[5] = 0x70 // 16 MiB, versus 8 MiB for 0x68.
        let abc = Data("abc".utf8)
        for (prefix, priorOutput) in [(Data(), Data()), (limit, abc), (skippable(3), Data()),
                                      (limit + skippable(0), abc)] {
            let splits: [Int?] = [nil] + (1..<10).map { prefix.count + $0 }
            for split in splits {
                let accepted = try decode(prefix + limit, "zstd", chunk: .max, splitAt: split)
                XCTAssertEqual(accepted.outcome, .init(end: .complete, bytes: priorOutput.count + abc.count))
                XCTAssertEqual(accepted.output, priorOutput + abc)
                var output = Data()
                XCTAssertThrowsError(try decode(prefix + oversized, "zstd", chunk: .max, splitAt: split,
                                                onWrite: { output.append($0) })) {
                    XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.zstd))
                }
                XCTAssertEqual(output, priorOutput)
            }
        }
        // A split in an empty skippable frame must still leave the next frame to be checked.
        let skipped = skippable(0)
        let accepted = try decode(skipped + limit, "zstd", chunk: .max, splitAt: 5)
        XCTAssertEqual(accepted.output, abc)
        XCTAssertEqual(accepted.outcome.end, .complete)
        XCTAssertThrowsError(try decode(skipped + oversized, "zstd", chunk: .max, splitAt: 5)) {
            XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.zstd))
        }
        // A capped prior frame stops the reader. An exact cap still checks subsequent frames.
        let capped = try decode(limit + oversized, "zstd", cap: 2, chunk: limit.count)
        XCTAssertEqual(capped.outcome, .init(end: .capped, bytes: 2))
        XCTAssertEqual(capped.reads, 1)
        XCTAssertThrowsError(try decode(limit + oversized, "zstd", cap: 3, chunk: .max)) {
            XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.zstd))
        }
    }

    func testZstdDistinguishesAnIncompleteNextHeaderFromABadChecksum() throws {
        // One raw block of "abc" with its checksum.
        let checked = Data([0x28, 0xB5, 0x2F, 0xFD, 0x04, 0x58, 0x19, 0, 0, 97, 98, 99, 0x99, 0x09, 0x77, 0xAD])
        var damaged = checked
        damaged[damaged.count - 1] ^= 1
        for split in [nil, checked.count + 5] {
            let truncated = try decode(checked + checked.prefix(5), "zstd", chunk: .max, splitAt: split)
            XCTAssertEqual(truncated.outcome, .init(end: .truncated, bytes: 3, unfinished: .zstd))
            XCTAssertEqual(truncated.output, Data("abc".utf8))
            let valid = try decode(checked + checked, "zstd", chunk: .max, splitAt: split)
            XCTAssertEqual(valid.outcome, .init(end: .complete, bytes: 6))
            XCTAssertEqual(valid.output, Data("abcabc".utf8))
            XCTAssertThrowsError(try decode(checked + damaged, "zstd", chunk: .max, splitAt: split)) {
                XCTAssertEqual($0 as? BodyDecoder.Failure, .corrupt(.zstd))
            }
        }
    }

    func testEmptyInputDecodesToNothing() throws {
        for header in ["gzip", "deflate", "br", "zstd", "gzip, br"] {
            XCTAssertEqual(try decode(Data(), header).outcome, .init(end: .complete, bytes: 0), header)
        }
    }

    func testDecodingStopsWhenItsTaskIsCancelled() async throws {
        let wire = try CodingCorpus.data("large-gzip")
        let task = Task.detached { () throws -> BodyDecoder.Outcome in
            var offset = 0
            return try BodyDecoder.decode(encoding: "gzip", cap: .max, read: {
                if offset > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                guard offset < wire.count else { return nil }
                let piece = wire.subdata(in: offset..<min(wire.count, offset + 65_536))
                offset += piece.count
                return piece
            }, write: { _ in })
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    func testTheVendoredDecoderMatchesItsRecordedHashes() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Mitten/Vendor/zstd")
        let readme = try String(contentsOf: folder.appendingPathComponent("README.md"), encoding: .utf8)
        let quote = CharacterSet(charactersIn: "\u{60}")
        var checked = 0
        for line in readme.split(separator: "\n") where line.hasPrefix("| \u{60}") {
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count == 3 else { continue }
            let name = cells[0].trimmingCharacters(in: quote)
            let recorded = cells[2].trimmingCharacters(in: quote)
            let digest = SHA256.hash(data: try Data(contentsOf: folder.appendingPathComponent(name)))
            XCTAssertEqual(digest.map { String(format: "%02x", $0) }.joined(), recorded, name)
            checked += 1
        }
        XCTAssertEqual(checked, 4)
    }

    func testTheZstdNoticeShipsInTheApp() throws {
        let bundled = try XCTUnwrap(Bundle(for: BodySpool.self).url(forResource: "zstd-LICENSE", withExtension: "txt"),
                                    "The app must ship zstd's BSD notice")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Mitten/Vendor/zstd/zstd-LICENSE.txt")
        XCTAssertEqual(try Data(contentsOf: bundled), try Data(contentsOf: source))
        XCTAssertTrue(try String(contentsOf: bundled, encoding: .utf8).contains("BSD License\n\nFor Zstandard software"))
    }
}
