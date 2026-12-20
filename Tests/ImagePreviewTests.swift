import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import zlib
@testable import Mitten

@MainActor
final class ImagePreviewTests: XCTestCase {
    private var fixture: SpoolFixture!

    /// Cancellation stays on the waiting task; only the test releases the operation under test.
    private actor DecodeGate {
        private var opened = false
        private var waiter: CheckedContinuation<Void, Never>?

        func wait() async {
            if !opened { await withCheckedContinuation { waiter = $0 } }
        }

        func open() {
            opened = true
            waiter?.resume()
            waiter = nil
        }
    }

    /// 48 × 32, lossy, made with cwebp 1.5 (ImageIO reads WebP but cannot write it).
    static let webp = Data(base64Encoded: "UklGRngAAABXRUJQVlA4IGwAAABwBACdASowACAAPpU+mEg/o6KhNVgIA/ASiWYAw1GAn/4CeXGDk7NCYXqYMAD+4xN/szL+s//yp/Z9m8hPy76nDxIVnCvO7+EQjnqexGfnff7of/Wcp2fOohUEuj1wXBJDWh0KdbqzXnQAAAA=")!

    /// 48 × 32, made by ImageIO, so the tests do not depend on a HEIC encoder being available.
    static let heic = Data(base64Encoded: "AAAAJGZ0eXBoZWljAAAAAG1pZjFNaVBybWlhZk1pSEJoZWljAAABhm1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAADnBpdG0AAAAAAAEAAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABodmMxAAAAAOZpcHJwAAAAxWlwY28AAAATY29scm5jbHgAAgACAAaAAAAADGNsbGkAywBAAAAAFGlzcGUAAAAAAAAAMAAAACAAAAAJaXJvdAAAAAAQcGl4aQAAAAADCAgIAAAAcWh2Y0MBA3AAAACwAAAAAAAe8AD8/fj4AAALA6AAAQAXQAEMAf//A3AAAAMAsAAAAwAAAwAecCShAAEAI0IBAQNwAAADALAAAAMAAAMAHqAUIEHBzCOIe5FlU3AgIGAIogABAAlEAcBhcshEU2QAAAAZaXBtYQAAAAAAAAABAAEGgQIDBYaEAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAAboAAABwAAAAAW1kYXQAAAAAAAAAgAAAAGwoAa+j04AaXr3/XN6+W//PfnYch0ldqhF85P3XeT+YAz4B6BTS8jUTNjTgYsTy8+G1P0kHZGG0l7AY/E4H1fZHva2FYN/Op2/+ymx/6TpH8yWlPBVGvggiJoA0hx//+C5Lf8Rpj+4XVRii4yw=")!
    /// 64 × 40 baseline JPEG with a restart marker after every MCU, made with cjpeg -restart 1B.
    static let restarts = Data(base64Encoded: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAUDBAQEAwUEBAQFBQUGBwwIBwcHBw8LCwkMEQ8SEhEPERETFhwXExQaFRERGCEYGh0dHx8fExciJCIeJBweHx7/2wBDAQUFBQcGBw4ICA4eFBEUHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh7/wAARCAAoAEADASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/90ABAAB/9oADAMBAAIRAxEAPwDhf7akusIjNE5zsB4A54PFTPdTHbGw+dlxvxnvz157Vxlo81tcqIl2pwD3+v8An2rY0+e7nLxSxkggbTnGPrW+Ly+GH/fUXp5ny6pSk3CeiP/Q5OwvzJKImUh1HLqMH64x1Nasd3ukjWVmJDA7hxn2/wA461x0lzJFLsClcdAThs/n0/xq4dSkkiDSTDeqjbjr/n3qqeI9ouWrE+KlluJw8vaUpO3bc//RoR6h5IYxQSGRRnlgcc8U631XfKo81jsw7YPQ+n/1qwLa7KvG+/eoxkkDOPy+tVL+aWWdvszFX77WJB+vr/8AWrVVIwV+px5bVqYpKlWSfmf/0tzS9ZXCbs5XkFs+3FT3urSBP3kjI7tlSCT+WOlePQ63qFv5bG9LurFWDZ4H0rW/4SeW42xmV0cDcNynp757Vj7WvOpo7GqyqEanvL536n//0/JrgfZr1cs+3jt0+lb1oylUuYmQyABTuYn/AD1rR1nR5rVWMqJtfIU98fSuP1UiyZTbyeUeNyg5BHoK4cZXq0vdS0R6WaZdGpRSpWsf/9TzPUDJN5gKbCnzFhnBz3rJeSWG5Mn39vDYB6ev/wCup49aspXELuBJtyflHWsvULqM3Dq8wb5NwIIwR+HOajCY+GJSpzXL6mMcNXwySm9D/9XzvTSLmEIgOAeR0wcda2IrCWWIyEqu0beB1Pc1wWh3t41wFtp1ZSeMnnrnvXbadrCRtHDcIVLYUgfN1rkxVKpg5px1RzpRo1FOnH5H/9bgdW0eViQ2GcEMpGfw7c9a5m5nure7UMBuVsfMOw//AFcV6Y9reTxeZasSCPlHfr+lctr1vLcBzLGyOq8krz757UsDOjjKijyant0a1PFQ5G7dD//X0fGNuhVwVAbbxlTz649q8Y8V2TSLI6ZEmDtIHTiiivpKuCoWvy7mmArTnRtJ3P/Q+brqSbzds0xDId3AAyKxtQ1S5jf925AA4JAyOKKK9PHZfh6UVKMbM9Kol7K5/9H558H6pG6hsfvucHoBXb6fvuLnzWXLbR1wD29/880UVw1Ks5ScJO6PdweEpOLk1fQ//9LA8P3U8U5g87bER12nj2P6V1UOkabfwsJ0w5BJ+Y4oopYKlGDUo6Ndj18Rh4Uvfhoz/9k=")!
    /// The same picture as a progressive JPEG with a restart every two MCUs (cjpeg -progressive -restart 2B).
    static let progressiveRestarts = Data(base64Encoded: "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")!

    override func setUpWithError() throws {
        fixture = try SpoolFixture(self)
    }

    private func keep(_ wire: Data, _ flowID: String, in spool: BodySpool, type: String, encoding: String? = nil,
                      complete: Bool = true) throws -> BodyRequest {
        let record = try spool.keep(wire, flowID, complete: complete, reason: complete ? nil : .bodyLimit, encoding: encoding)
        return BodyRequest(flowID: flowID, side: .response, stored: record.body, contentType: type)
    }

    static func picture(width: Int = 64, height: Int = 40) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.13, green: 0.35, blue: 0.76, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.96, green: 0.63, blue: 0.34, alpha: 1)
        context.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        return context.makeImage()!
    }

    struct EncodingFailed: Error {}

    static func encode(_ image: CGImage, as type: String, properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { throw EncodingFailed() }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length > 0 else { throw EncodingFailed() }
        return data as Data
    }

    /// A picture of noise, so a JPEG of it has a long scan.
    static func noise(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let pixels = context.data!.bindMemory(to: UInt32.self, capacity: width * height)
        var seed: UInt32 = 0x9E37_79B9
        for index in 0..<(width * height) {
            seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5
            pixels[index] = seed
        }
        return context.makeImage()!
    }

    static func chunk(_ type: String, _ body: Data) -> Data {
        var data = withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) }
        let named = Data(type.utf8) + body
        data += named
        let crc = named.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
        return data + withUnsafeBytes(of: crc.bigEndian) { Data($0) }
    }

    /// A grey 8-bit PNG whose IDAT holds only `rows` of its `height`, with every CRC valid.
    static func greyPNG(width: Int, height: Int, rows: Int, level: Int32 = 6,
                        filter: UInt8 = 0, compressed: (Data) -> Data = { $0 }) -> Data {
        var stream = z_stream()
        deflateInit_(&stream, level, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        defer { deflateEnd(&stream) }
        var line = [UInt8](repeating: 0x80, count: width + 1)
        line[0] = filter
        var pixels = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        for index in 0..<rows {
            line.withUnsafeBytes { input in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                repeat {
                    buffer.withUnsafeMutableBytes { output in
                        stream.next_out = output.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(output.count)
                        deflate(&stream, index == rows - 1 ? Z_FINISH : Z_NO_FLUSH)
                        pixels.append(output.bindMemory(to: UInt8.self).baseAddress!, count: output.count - Int(stream.avail_out))
                    }
                } while stream.avail_out == 0
            }
        }
        let size = withUnsafeBytes(of: UInt32(width).bigEndian) { Data($0) } + withUnsafeBytes(of: UInt32(height).bigEndian) { Data($0) }
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", size + Data([8, 0, 0, 0, 0]))
            + chunk("IDAT", compressed(pixels)) + chunk("IEND", Data())
    }

    /// The offsets just after each SOS segment's header, and of EOI.
    static func scans(_ jpeg: Data) -> (starts: [Int], end: Int) {
        let bytes = [UInt8](jpeg)
        var starts: [Int] = []
        var index = 2
        while index + 3 < bytes.count {
            if bytes[index] == 0xFF, bytes[index + 1] == 0xDA {
                starts.append(index + 2 + (Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])))
            }
            index += 1
        }
        return (starts, bytes.count - 2)
    }

    /// The JPEG cut in the middle of its longest scan, with EOI put back on.
    static func cutMidScan(_ jpeg: Data) -> Data {
        let (starts, end) = scans(jpeg)
        let bounds = zip(starts, starts.dropFirst().map { $0 } + [end]).max { $0.1 - $0.0 < $1.1 - $1.0 }!
        var cut = Data(jpeg.prefix((bounds.0 + bounds.1) / 2))
        if cut.last == 0xFF { cut.removeLast() }
        return cut + Data([0xFF, 0xD9])
    }

    private func load(_ request: BodyRequest, _ spool: BodySpool) async -> Result<ImagePreview, Error> {
        do { return .success(try await ImageLoader.loadDetached(request, spool)) } catch { return .failure(error) }
    }

    private func reason(_ result: Result<ImagePreview, Error>, file: StaticString = #filePath, line: UInt = #line) -> String? {
        switch result {
        case .success(let preview):
            XCTFail("Expected a reason, decoded \(preview.summary)", file: file, line: line)
            return nil
        case .failure(let error):
            return (error as? LocalizedError)?.errorDescription
        }
    }

    // MARK: Formats

    func testEachSupportedFormatRendersFromARealEncryptedFixture() async throws {
        let spool = try fixture.spool()
        let picture = Self.picture()
        var bodies: [(String, String, Data)] = [
            ("PNG", "image/png", try Self.encode(picture, as: UTType.png.identifier)),
            ("JPEG", "image/jpeg", try Self.encode(picture, as: UTType.jpeg.identifier)),
            ("GIF", "image/gif", try Self.encode(picture, as: UTType.gif.identifier)),
            ("TIFF", "image/tiff", try Self.encode(picture, as: UTType.tiff.identifier)),
            ("BMP", "image/bmp", try Self.encode(picture, as: UTType.bmp.identifier)),
            ("WebP", "image/webp", Self.webp),
        ]
        bodies.append(("HEIC", "image/heic", Self.heic))
        for (index, (format, type, data)) in bodies.enumerated() {
            let request = try keep(data, "flow-\(index)", in: spool, type: type)
            let preview = try await ImageLoader.loadDetached(request, spool)
            XCTAssertEqual(preview.format, format)
            let size = format == "WebP" || format == "HEIC" ? (48, 32) : (64, 40)
            XCTAssertEqual(preview.pixelWidth, size.0, format)
            XCTAssertEqual(preview.pixelHeight, size.1, format)
            XCTAssertEqual(preview.image.width, size.0, format)
            XCTAssertEqual(preview.bytes, data.count)
            XCTAssertEqual(preview.summary, "\(format) · \(size.0) × \(size.1) pixels · \(BodyText.size(data.count))")
            let isBestEffort = ["GIF", "WebP", "TIFF"].contains(format)
            XCTAssertEqual(preview.pixelCompletenessNotice, isBestEffort ? "Pixel completeness unverified" : nil)
            let spokenNotice = isBestEffort ? ". Pixel completeness unverified" : ""
            XCTAssertEqual(preview.accessibilityLabel("Response"),
                           "Response image, \(format), \(size.0) by \(size.1) pixels\(spokenNotice)")
        }
        XCTAssertEqual(bodies.count, 7)
    }

    func testIncompletePixelsThatImageIORendersGetTheBestEffortNotice() async throws {
        let spool = try fixture.spool()
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ImagePreview", isDirectory: true)
        let formats = [("GIF", "gif"), ("WebP", "webp"), ("TIFF", "tiff")]
        for (format, fileExtension) in formats {
            let data = try Data(contentsOf: fixtures.appendingPathComponent("incomplete.\(fileExtension)"))
            let request = try keep(data, fileExtension, in: spool, type: "image/\(fileExtension)")
            let preview = try await ImageLoader.loadDetached(request, spool)
            XCTAssertEqual(preview.format, format)
            XCTAssertEqual(preview.image.width, 512)
            XCTAssertEqual(preview.image.height, 512)
            XCTAssertEqual(preview.pixelCompletenessNotice, "Pixel completeness unverified")
            XCTAssertEqual(preview.accessibilityLabel("Response"),
                           "Response image, \(format), 512 by 512 pixels. Pixel completeness unverified")
        }
    }

    func testAContentCodedImageDecodesBeforeItRenders() async throws {
        let spool = try fixture.spool()
        let png = try Self.encode(Self.picture(width: 300, height: 200), as: UTType.png.identifier)
        let request = try keep(PreviewFixture.gzip(png), "flow-a", in: spool, type: "image/png", encoding: "gzip")
        let preview = try await ImageLoader.loadDetached(request, spool)
        XCTAssertEqual(preview.format, "PNG")
        XCTAssertEqual(preview.pixelWidth, 300)
        XCTAssertEqual(preview.bytes, png.count)
        // A coding that does not decode is a reason, not a picture.
        let wrong = try keep(png, "flow-b", in: spool, type: "image/png", encoding: "gzip")
        let failed = await load(wrong, spool)
        XCTAssertEqual(reason(failed), "Not shown: could not decode gzip: the data is not valid gzip")
    }

    func testAnimatedGIFShowsItsFirstFrameAndItsFrameCount() throws {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 3, nil))
        for _ in 0..<3 { CGImageDestinationAddImage(destination, Self.picture(), nil) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let preview = try ImageLoader.image(from: data as Data)
        XCTAssertEqual(preview.frames, 3)
        XCTAssertTrue(preview.summary.hasSuffix("first of 3 frames"), preview.summary)
    }

    func testALargeImageIsShownAsAThumbnailOfAtMost4096Pixels() throws {
        let png = try Self.encode(Self.picture(width: 5000, height: 1000), as: UTType.png.identifier)
        let preview = try ImageLoader.image(from: png)
        XCTAssertEqual(preview.image.width, 4096)
        XCTAssertEqual(preview.pixelWidth, 5000)
        XCTAssertTrue(preview.summary.contains("shown at 4,096 ×"), preview.summary)
    }

    // MARK: Reasons

    func testMalformedAndTruncatedImagesShowAReason() async throws {
        let spool = try fixture.spool()
        let picture = Self.picture()
        let png = try Self.encode(picture, as: UTType.png.identifier)
        let jpeg = try Self.encode(picture, as: UTType.jpeg.identifier)
        let gif = try Self.encode(picture, as: UTType.gif.identifier)
        let bmp = try Self.encode(picture, as: UTType.bmp.identifier)
        let tiff = try Self.encode(picture, as: UTType.tiff.identifier)
        // Overwrite the start of the compressed pixels, after IDAT's length and type.
        var damaged = png
        let idat = try XCTUnwrap(damaged.range(of: Data("IDAT".utf8)))
        damaged.replaceSubrange((idat.upperBound + 2)..<(idat.upperBound + 22), with: Data(repeating: 0xAB, count: 20))
        var cases: [(String, Data, String)] = [
            ("png half", png.prefix(png.count / 2), "Not shown: the PNG data ends early"),
            ("png less 10", png.prefix(png.count - 10), "Not shown: the PNG data ends early"),
            ("png damaged", damaged, "Not shown: the PNG data is damaged"),
            ("jpeg half", jpeg.prefix(jpeg.count / 2), "Not shown: the JPEG data ends early"),
            ("jpeg less 10", jpeg.prefix(jpeg.count - 10), "Not shown: the JPEG data ends early"),
            ("gif less 1", gif.prefix(gif.count - 1), "Not shown: the GIF data ends early"),
            ("bmp half", bmp.prefix(bmp.count / 2), "Not shown: the BMP data ends early"),
            ("tiff half", tiff.prefix(tiff.count / 2), "Not shown: the TIFF data ends early"),
            ("tiff less 10", tiff.prefix(tiff.count - 10), "Not shown: the TIFF data ends early"),
            ("webp less 10", Self.webp.prefix(Self.webp.count - 10), "Not shown: the WebP data ends early"),
            ("text", Data(#"{"error":"not found"}"#.utf8), "Not shown: the body is not an image, though its Content-Type is image/png"),
            ("ico", try Self.encode(Self.picture(width: 32, height: 32), as: "com.microsoft.ico"),
             "Not shown: ICO images are not previewed. Mitten previews PNG, JPEG, GIF, WebP, HEIC, TIFF and BMP"),
        ]
        cases.append(("heic less 10", Self.heic.prefix(Self.heic.count - 10), "Not shown: the HEIC data ends early"))
        for (index, (name, data, expected)) in cases.enumerated() {
            let request = try keep(Data(data), "flow-\(index)", in: spool, type: "image/png")
            let result = await load(request, spool)
            XCTAssertEqual(reason(result), expected, name)
        }
    }

    func testAnImageOverTheDecodedCapStopsThereAndShowsAReason() async throws {
        let spool = try fixture.spool()
        // A gzip bomb: 65 MiB of zeros in about 65 KiB.
        let bomb = PreviewFixture.gzip(Data(count: 65 << 20))
        XCTAssertLessThan(bomb.count, 1 << 20)
        let request = try keep(bomb, "flow-a", in: spool, type: "image/png", encoding: "gzip")
        let result = await load(request, spool)
        XCTAssertEqual(reason(result), "Not shown: the decoded image is larger than 64 MiB")
        // The decoder stops at the cap: no more than the cap is ever decoded.
        var decoded = 0
        let source = WireBytes(PreviewFixture.gzip(Data(count: 8 << 20)))
        let outcome = try BodyDecoder.decode(encoding: "gzip", cap: 1 << 20, read: BodyLoader.reads(source), write: { decoded += $0.count })
        XCTAssertEqual(outcome.end, .capped)
        XCTAssertLessThanOrEqual(decoded, 1 << 20)
        let capped = await Task.detached { Result { try ImageLoader.load(request, source: source, decodedLimit: 1 << 20) } }.value
        XCTAssertEqual(reason(capped), "Not shown: the decoded image is larger than 64 MiB")
    }

    func testHugePixelDimensionsShowAReasonWithoutDecoding() throws {
        // About 2 MB that inflates to 400 MB. The limit refuses it before inflation.
        let side = 20_000
        let png = Self.greyPNG(width: side, height: side, rows: side, level: 1)
        XCTAssertLessThan(png.count, 3 << 20)
        let started = ContinuousClock.now
        XCTAssertThrowsError(try ImageLoader.image(from: png)) { error in
            XCTAssertEqual(error as? ImageLoader.Problem, .tooManyPixels(side, side))
            XCTAssertEqual((error as? LocalizedError)?.errorDescription,
                           "Not shown: 20,000 × 20,000 pixels is more than the 100 megapixels Mitten previews")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(500))
    }

    func testOnlyAWholeBodyIsDecoded() async throws {
        let spool = try fixture.spool()
        let png = try Self.encode(Self.picture(), as: UTType.png.identifier)
        let prefix = try keep(png, "flow-a", in: spool, type: "image/png", complete: false)
        let message = MessageSnapshot(headers: [Header("Content-Type", "image/png")], body: BodyPreview(kind: .binary, mime: "image/png"),
                                      stored: prefix.stored)
        XCTAssertNil(ImageLoader.request(flowID: "flow-a", side: .response, message: message, showing: true))
        let result = await load(prefix, spool)
        XCTAssertEqual(reason(result), "The Image view needs the whole body, and only part of it was kept")
        var released = prefix.stored
        released.complete = true
        released.released = true
        XCTAssertNil(ImageLoader.request(flowID: "flow-a", side: .response,
                                         message: MessageSnapshot(body: message.body, stored: released), showing: true))
    }

    func testSVGStaysText() {
        XCTAssertFalse(ImageLoader.isImage("image/svg+xml"))
        XCTAssertTrue(BodyLoader.isText("image/svg+xml"))
        XCTAssertTrue(ImageLoader.isImage("image/png"))
        XCTAssertTrue(ImageLoader.isImage("image/webp"))
        XCTAssertFalse(ImageLoader.isImage("application/octet-stream"))
    }

    // MARK: Which view shows

    func testThePreferredTabShowsWhenTheBodyOffersIt() {
        let kept = StoredBody(bytes: 1_000, complete: true)
        let prefix = StoredBody(bytes: 1_000, complete: false, reason: .bodyLimit)
        let released = StoredBody(bytes: 1_000, complete: true, released: true)
        let binary = BodyPreview(kind: .binary)
        let text = BodyPreview(kind: .text, text: "{}", mime: "application/json")
        typealias Tabs = MessagePane.Tabs
        func tabs(_ mime: String, _ shown: BodyPreview?, _ stored: StoredBody?, spool: Bool = true) -> Tabs {
            Tabs(mime: mime, shown: shown, stored: stored, spool: spool)
        }
        let png = tabs("image/png", binary, kept)
        XCTAssertEqual(png.display(.headers), .headers)
        XCTAssertEqual(png.display(.body), .body)
        XCTAssertEqual(png.display(.image), .image)
        XCTAssertEqual(png.display(.hex), .hex)
        XCTAssertEqual(png.display(.raw), .headers)
        XCTAssertEqual(tabs("image/svg+xml", text, kept).display(.image), .headers)
        let json = tabs("application/json", text, kept)
        XCTAssertEqual(json.display(.raw), .raw)
        XCTAssertEqual(json.display(.hex), .hex)
        XCTAssertEqual(json.display(.image), .headers)
        // Hex still shows the kept prefix of an image.
        XCTAssertEqual(tabs("image/png", binary, prefix).display(.image), .headers)
        XCTAssertEqual(tabs("image/png", binary, prefix).display(.hex), .hex)
        for (stored, spool) in [(nil, true), (kept, false), (released, true)] as [(StoredBody?, Bool)] {
            let preview = tabs("image/png", binary, stored, spool: spool)
            XCTAssertEqual(preview.display(.hex), .headers)
            XCTAssertEqual(preview.display(.image), .headers)
        }

        let storedText = tabs("application/json", nil, kept)
        XCTAssertEqual(storedText.display(.raw), .raw)
        let unreadable = Tabs(mime: "application/json", shown: nil, stored: kept, spool: true, storedText: false)
        XCTAssertEqual(unreadable.display(.raw), .headers)
        XCTAssertEqual(json.display(.formData), .headers)
        let form = Tabs(mime: "multipart/form-data", shown: nil, stored: nil, spool: false, formData: true)
        XCTAssertEqual(form.display(.formData), .formData)
    }

    // MARK: Pixel data that stops early

    func testPixelDataThatStopsEarlyShowsAReasonWhateverItsTrailer() throws {
        // A PNG with every CRC valid and only half its rows.
        XCTAssertEqual(try ImageIntegrity.raster(Self.greyPNG(width: 512, height: 512, rows: 512), type: "public.png"), .whole)
        let halfPNG = Self.greyPNG(width: 512, height: 512, rows: 256)
        XCTAssertEqual(try ImageIntegrity.container(halfPNG, type: "public.png"), .whole)
        XCTAssertThrowsError(try ImageLoader.image(from: halfPNG)) { XCTAssertEqual($0 as? ImageLoader.Problem, .truncated("PNG")) }
        // Baseline and progressive JPEGs cut in the middle of a scan, with EOI put back on.
        let noise = Self.noise(width: 512, height: 512)
        let baseline = try Self.encode(noise, as: UTType.jpeg.identifier)
        let progressive = try Self.encode(noise, as: UTType.jpeg.identifier,
                                          properties: [kCGImagePropertyJFIFDictionary: [kCGImagePropertyJFIFIsProgressive: true]])
        XCTAssertGreaterThan(Self.scans(progressive).starts.count, 1)
        for (name, jpeg) in [("baseline", baseline), ("progressive", progressive), ("restarts", Self.restarts),
                             ("progressive restarts", Self.progressiveRestarts)] {
            XCTAssertEqual(try ImageIntegrity.raster(jpeg, type: "public.jpeg"), .whole, name)
            XCTAssertNoThrow(try ImageLoader.image(from: jpeg), name)
            let cut = Self.cutMidScan(jpeg)
            XCTAssertEqual(try ImageIntegrity.container(cut, type: "public.jpeg"), .whole, name)
            XCTAssertThrowsError(try ImageLoader.image(from: cut), name) { XCTAssertEqual($0 as? ImageLoader.Problem, .truncated("JPEG")) }
        }
        // An uncompressed BMP with half its rows and a file size that matches what is left.
        let bmp = try Self.encode(Self.picture(), as: UTType.bmp.identifier)
        var half = Data(bmp.prefix(bmp.count / 2))
        withUnsafeBytes(of: UInt32(half.count).littleEndian) { half.replaceSubrange(2..<6, with: $0) }
        XCTAssertEqual(try ImageIntegrity.container(half, type: "com.microsoft.bmp"), .whole)
        XCTAssertThrowsError(try ImageLoader.image(from: half)) { XCTAssertEqual($0 as? ImageLoader.Problem, .truncated("BMP")) }
    }

    func testATIFFWithManyPagesRenders() throws {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 65, nil))
        for _ in 0..<65 { CGImageDestinationAddImage(destination, Self.picture(width: 48, height: 32), nil) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let preview = try ImageLoader.image(from: data as Data)
        XCTAssertEqual(preview.frames, 65)
    }

    func testPNGRequiresACompleteZlibStreamAndValidScanlineFilters() throws {
        let missingTrailer = Self.greyPNG(width: 128, height: 80, rows: 80) { Data($0.dropLast(4)) }
        let damagedTrailer = Self.greyPNG(width: 128, height: 80, rows: 80) {
            var damaged = $0
            damaged[damaged.count - 1] ^= 1
            return damaged
        }
        let invalidFilter = Self.greyPNG(width: 128, height: 80, rows: 80, filter: 5)
        let cases: [(Data, ImageLoader.Problem)] = [
            (missingTrailer, .truncated("PNG")), (damagedTrailer, .damaged("PNG")), (invalidFilter, .damaged("PNG")),
        ]
        for (bytes, expected) in cases {
            XCTAssertEqual(try ImageIntegrity.container(bytes, type: UTType.png.identifier), .whole)
            XCTAssertThrowsError(try ImageLoader.image(from: bytes)) {
                XCTAssertEqual($0 as? ImageLoader.Problem, expected)
            }
        }
    }

    func testInterlacedPNGChecksEveryAdam7Pass() throws {
        // A 9 × 11 greyscale PNG with all seven Adam7 passes.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAkAAAALCAAAAAH/NchRAAAARklEQVR4nC3FSRYAEQxAwY8giKnvf9jOwqJegaIHwRA1YqF0+iJK0Y6zhTsfIeWKa7iBm7iNu4SYJJeqjXcfvG3yXpv3uT+5hgN821MaSgAAAABJRU5ErkJggg=="))
        let preview = try ImageLoader.image(from: png)
        XCTAssertEqual(preview.pixelWidth, 9)
        XCTAssertEqual(preview.pixelHeight, 11)
    }

    func testCgBIPNGChecksRawDeflateThroughTheLastRow() throws {
        // A 9 × 11 RGBA fixture written by Apple's pngcrush -iphone.
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAAEQ2dCSTAAIAYXnoBlAAAADUlIRFIAAAAJAAAACwgGAAAArVmnGwAAAERlWElmTU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAA6ABAAMAAAABAAEAAKACAAQAAAABAAAACaADAAQAAAABAAAACwAAAABVgsrBAAAA5UlEQVQtj0lOA1EUA8uvJ4LEKTgiEhIZSNIBcQFOyDIsEUO6/39m0dl54bLKGl/X9qVBbc98qXQ3M56heqAfJj6+79H4dPA8QNigIAwpwMaYYUi0OW3dlhYBRohECvKa27lF29PRXTEJhArQkgmSsJKuN9ruj26UAAgIB8UiVCECr2b0fHxxk4VkWZMMxAKE+SoFHfajIUmZADKvFQkE02VC4+7Nbn+xhRcx5OVtlai1os1p7a70IGMLQhgjG9UgVz9ofHh0ubslbBIRgBJoRMU0rdDu/d1xPpN9D7WSrmRj8Ipumvi7fPIPxUvWfwAAAABJRU5ErkJggg=="))
        let preview = try ImageLoader.image(from: png)
        XCTAssertEqual(preview.pixelWidth, 9)
        XCTAssertEqual(preview.pixelHeight, 11)

        let idat = try XCTUnwrap(png.range(of: Data("IDAT".utf8)))
        let iend = try XCTUnwrap(png.range(of: Data("IEND".utf8)))
        let compressed = png[idat.upperBound..<(iend.lowerBound - 8)]
        let short = png.prefix(idat.lowerBound - 4) + Self.chunk("IDAT", Data(compressed.dropLast())) + png.suffix(12)
        XCTAssertEqual(try ImageIntegrity.container(short, type: UTType.png.identifier), .whole)
        XCTAssertThrowsError(try ImageLoader.image(from: short)) {
            XCTAssertEqual($0 as? ImageLoader.Problem, .truncated("PNG"))
        }
    }

    func testProgressiveJPEGSharesOneBlockBudgetAcrossScans() throws {
        let jpeg = Self.progressiveRestarts
        XCTAssertEqual(try ImageIntegrity.raster(jpeg, type: UTType.jpeg.identifier), .whole)
        XCTAssertEqual(try ImageIntegrity.raster(jpeg, type: UTType.jpeg.identifier, jpegBlockLimit: 100), .tooComplex)
    }

    func testPNGAndHEICContainerValidationHonorsCancellation() async throws {
        let png = Self.greyPNG(width: 128, height: 128, rows: 128)
        for (data, type) in [(png, UTType.png.identifier), (Self.heic, UTType.heic.identifier)] {
            let release = DecodeGate()
            let started = expectation(description: "The \(type) container task started")
            let finished = expectation(description: "The \(type) container task ended")
            let walk = Task.detached {
                defer { finished.fulfill() }
                started.fulfill()
                await release.wait()
                return try ImageIntegrity.container(data, type: type)
            }
            await fulfillment(of: [started], timeout: 3)
            walk.cancel()
            await release.open()
            let completion = await XCTWaiter.fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(completion, .completed)
            guard completion == .completed else { return }
            do {
                _ = try await walk.value
                XCTFail("The \(type) container walk ran after cancellation")
            } catch is CancellationError {
                // Expected from container validation.
            }
        }
    }

    /// A classic little-endian TIFF with each directory referencing the same two LONG tables.
    /// Each strip points at the single byte following the tables. Only the container walker uses this fixture.
    private static func tiffStripTables(strips: Int, directories: Int) -> Data {
        let directorySize = 32
        let firstDirectory = 10
        let offsets = 12 + directorySize * directories
        let lengths = offsets + 4 * strips
        let pixel = lengths + 4 * strips
        var data = Data(count: pixel + 1)
        data.withUnsafeMutableBytes { bytes in
            func short(_ offset: Int, _ value: UInt16) { bytes.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt16.self) }
            func long(_ offset: Int, _ value: Int) { bytes.storeBytes(of: UInt32(value).littleEndian, toByteOffset: offset, as: UInt32.self) }
            func table(_ offset: Int, _ tag: UInt16, _ address: Int) {
                short(offset, tag)
                short(offset + 2, 4)
                long(offset + 4, strips)
                long(offset + 8, address)
            }
            short(0, 0x4949)
            short(2, 42)
            long(4, firstDirectory)
            for index in 0..<directories {
                let directory = firstDirectory + index * directorySize
                short(directory, 2)
                table(directory + 2, 273, offsets)
                table(directory + 14, 279, lengths)
                long(directory + 26, index + 1 == directories ? 0 : directory + directorySize)
            }
            for index in 0..<strips {
                long(offsets + index * 4, pixel)
                long(lengths + index * 4, 1)
            }
        }
        return data
    }

    func testTIFFStripTablesAreReadInPlaceAndTheWalkCanBeCancelled() async throws {
        let tiff = Self.tiffStripTables(strips: 4 * 1_024 * 1_024, directories: 1)
        let before = HexTableView.footprint()
        XCTAssertGreaterThan(before, 0)
        var peak = before
        let sampler = Task {
            while !Task.isCancelled {
                peak = max(peak, HexTableView.footprint())
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        defer { sampler.cancel() }
        let result = try await Task.detached {
            try ImageIntegrity.container(tiff, type: UTType.tiff.identifier)
        }.value
        sampler.cancel()
        XCTAssertEqual(result, .whole)
        XCTAssertLessThan(peak - before, 32, "Checking in-place tables grew footprint from \(before) to \(peak) MiB")

        // Enough entries that the detached walk is still running when cancellation arrives.
        let repeatedTables = Self.tiffStripTables(strips: 4 * 1_024 * 1_024, directories: 8)
        let (begins, began) = AsyncStream<Void>.makeStream()
        let walk = Task.detached {
            began.yield(())
            return try ImageIntegrity.container(repeatedTables, type: UTType.tiff.identifier)
        }
        for await _ in begins { break }
        began.finish()
        try await Task.sleep(for: .milliseconds(20))
        walk.cancel()
        do {
            let completed = try await walk.value
            XCTFail("Cancelled TIFF walk completed with \(completed)")
        } catch is CancellationError {
            // Expected from a checkpoint in the strip walk.
        }
    }

    func testRepeatedTIFFStripTablesExhaustTheWalkBudget() throws {
        let tiff = Self.tiffStripTables(strips: 65_536, directories: 10)
        XCTAssertEqual(try ImageIntegrity.container(tiff, type: UTType.tiff.identifier), .tooComplex)
    }

    // MARK: Cancellation and the main thread

    func testASelectionTabOrPresentationChangeCancelsADecodeAndShowsNothingStale() async throws {
        let spool = try fixture.spool()
        let png = try Self.encode(Self.picture(), as: UTType.png.identifier)
        let jpeg = try Self.encode(Self.picture(width: 20, height: 10), as: UTType.jpeg.identifier)
        let a = try keep(png, "flow-a", in: spool, type: "image/png")
        let b = try keep(jpeg, "flow-b", in: spool, type: "image/jpeg")
        for change in ["selection", "tab", "presentation"] {
            // Finish throwing setup before a decode can wait at the gate.
            let other = try fixture.spool()
            let started = expectation(description: "Original decode started before \(change)")
            let checked = expectation(description: "Original decode observed cancellation after \(change)")
            let finished = expectation(description: "Original decode ended after \(change)")
            let release = DecodeGate()
            let pane = ImagePane { request, sourceSpool in
                guard request == a, sourceSpool.id == spool.id else {
                    return try await ImageLoader.loadDetached(request, sourceSpool)
                }
                let work = Task.detached { () throws -> ImagePreview in
                    defer { finished.fulfill() }
                    started.fulfill()
                    await release.wait()
                    XCTAssertTrue(Task.isCancelled, change)
                    checked.fulfill()
                    try Task.checkCancellation()
                    return try ImageLoader.load(request, from: sourceSpool)
                }
                return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            }
            pane.show(a, in: spool)
            XCTAssertEqual(pane.state, .loading)
            await fulfillment(of: [started], timeout: 3)
            switch change {
            case "selection": pane.show(b, in: spool)
            case "tab": pane.show(nil, in: spool)
            default: pane.show(a, in: other)
            }
            await release.open()
            await fulfillment(of: [checked, finished], timeout: 3)
            let settled = expectation(description: "Replacement pane settled after \(change)")
            let settling = Task {
                await pane.settle()
                settled.fulfill()
            }
            let completion = await XCTWaiter.fulfillment(of: [settled], timeout: 3)
            settling.cancel()
            XCTAssertEqual(completion, .completed)
            guard completion == .completed else {
                pane.show(nil, in: nil)
                return
            }
            switch change {
            case "selection": XCTAssertEqual(pane.preview?.format, "JPEG")
            case "tab": XCTAssertEqual(pane.state, .idle)
            default: XCTAssertEqual(pane.state, .failed(BodyLoader.Problem.missing.errorDescription!))
            }
        }
    }

    func testAHeavyDecodeNeverStallsTheMainThread() async throws {
        let spool = try fixture.spool()
        // About 90 megapixels of one colour: small on the wire, slow to decode.
        let png = try Self.encode(Self.picture(width: 9_400, height: 9_400), as: UTType.png.identifier)
        let request = try keep(png, "flow-a", in: spool, type: "image/png")
        let pane = ImagePane()
        pane.show(request, in: spool)
        var last = ContinuousClock.now
        var worst = Duration.zero
        let deadline = ContinuousClock.now + .seconds(30)
        while pane.state == .loading {
            guard ContinuousClock.now < deadline else { return XCTFail("The decode did not finish within 30 s") }
            try await Task.sleep(for: .milliseconds(5))
            let now = ContinuousClock.now
            worst = max(worst, now - last)
            last = now
        }
        XCTAssertEqual(pane.preview?.pixelWidth, 9_400)
        XCTAssertLessThan(worst, .milliseconds(250), "the main thread stalled for \(worst)")
    }
}
