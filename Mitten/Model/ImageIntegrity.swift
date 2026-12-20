import Foundation
import zlib

/// Checks ImageIO does not make. ImageIO draws a cut PNG,
/// JPEG or BMP as if it were whole, filling the rest, decodes a PNG whose CRCs fail, and draws a JPEG whose
/// scan stops early as long as the file still ends with EOI. So before a thumbnail is drawn, the file must
/// reach its format's end (`container`) and hold all of its pixel data (`raster`). Both read the
/// bytes in place and check for cancellation. TIFF's directory work is bounded by its file size, and
/// JPEG's scan work is bounded by the encoded bytes and the number of pixels.
enum ImageIntegrity: Equatable {
    case whole, truncated, damaged
    /// Checking would take more work than the file's size justifies.
    case tooComplex

    typealias Bytes = UnsafeBufferPointer<UInt8>

    /// The file reaches its format's end, and for PNG every chunk's CRC holds. Cheap: run before the pixel limit.
    static func container(_ data: Data, type: String) throws -> ImageIntegrity {
        try data.withUnsafeBytes { buffer in
            try Task.checkCancellation()
            let bytes = buffer.bindMemory(to: UInt8.self)
            switch type {
            case "public.png": return try pngChunks(bytes, inflating: false)
            case "public.tiff": return try tiff(bytes)
            default: return try ends(bytes, type: type) ? .whole : .truncated
            }
        }
    }

    /// Check the raster after the container and pixel limit. PNG's chunk CRCs were checked by the container walk.
    static func raster(_ data: Data, type: String, jpegBlockLimit: Int = 32_000_000) throws -> ImageIntegrity {
        try data.withUnsafeBytes { buffer in
            try Task.checkCancellation()
            let bytes = buffer.bindMemory(to: UInt8.self)
            switch type {
            case "public.png": return try pngChunks(bytes, inflating: true)
            case "public.jpeg":
                var scans = JPEGScans(bytes, blockLimit: jpegBlockLimit)
                return try scans.check()
            case "com.microsoft.bmp": return bmp(bytes)
            default: return .whole
            }
        }
    }

    static func be16(_ bytes: Bytes, _ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
    static func be32(_ bytes: Bytes, _ at: Int) -> Int { be16(bytes, at) << 16 | be16(bytes, at + 2) }
    static func le16(_ bytes: Bytes, _ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
    static func le32(_ bytes: Bytes, _ at: Int) -> Int { le16(bytes, at) | le16(bytes, at + 2) << 16 }

    private static func ends(_ bytes: Bytes, type: String) throws -> Bool {
        // Trailing padding some servers add after the end marker.
        var end = bytes.count
        while end > 0, [0x00, 0x0A, 0x0D, 0x20].contains(bytes[end - 1]), bytes.count - end < 1024 { end -= 1 }
        switch type {
        case "public.jpeg":
            return end >= 2 && bytes[end - 2] == 0xFF && bytes[end - 1] == 0xD9
        case "com.compuserve.gif":
            return end >= 1 && bytes[end - 1] == 0x3B
        case "org.webmproject.webp":
            return bytes.count >= 12 && bytes.count >= le32(bytes, 4) + 8
        case "com.microsoft.bmp":
            return bytes.count >= 6 && bytes.count >= le32(bytes, 2)
        case "public.heic", "public.heif":
            // ISO base media boxes: each one's size must fit, and the last must end the file.
            var offset = 0
            while offset + 8 <= bytes.count {
                try Task.checkCancellation()
                var size = be32(bytes, offset)
                if size == 0 { return true }
                if size == 1 {
                    guard offset + 16 <= bytes.count, bytes[offset + 8] < 128 else { return false }
                    size = be32(bytes, offset + 8) << 32 | be32(bytes, offset + 12)
                    guard size >= 16 else { return false }
                }
                guard size >= 8 else { return false }
                let (next, overflow) = offset.addingReportingOverflow(size)
                if overflow || next > bytes.count { return false }
                offset = next
            }
            return offset == bytes.count
        default:
            return true
        }
    }

    // MARK: PNG

    /// A container pass checks chunk bounds and CRCs. The raster pass checks the IDAT stream and each
    /// scanline filter. Ordinary PNG uses a zlib wrapper. Apple's CgBI chunk precedes IHDR and signals raw deflate.
    private static func pngChunks(_ bytes: Bytes, inflating: Bool) throws -> ImageIntegrity {
        var raster: PNGScanlines?
        var stream = z_stream()
        let blockSize = 1 << 16
        var output = [UInt8](repeating: 0, count: inflating ? blockSize : 0)
        if inflating {
            let cgbi = bytes.count >= 16 && bytes[12...15].elementsEqual("CgBI".utf8)
            let header = cgbi ? 20 + be32(bytes, 8) : 8
            let window = cgbi ? -MAX_WBITS : MAX_WBITS
            guard let scanlines = PNGScanlines(bytes, header: header),
                  inflateInit2_(&stream, window, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                return .damaged
            }
            raster = scanlines
        }
        defer { if inflating { inflateEnd(&stream) } }
        var offset = 8
        var ended = false
        while offset + 8 <= bytes.count {
            try Task.checkCancellation()
            let length = be32(bytes, offset)
            let next = offset + 12 + length
            if next > bytes.count { return .truncated }
            if !inflating {
                var crc: uLong = 0
                for start in stride(from: offset + 4, to: next - 4, by: blockSize) {
                    try Task.checkCancellation()
                    let count = min(blockSize, next - 4 - start)
                    crc = crc32(crc, bytes.baseAddress! + start, uInt(count))
                }
                if Int(crc) != be32(bytes, next - 4) { return .damaged }
            }
            let name = bytes[(offset + 4)..<(offset + 8)]
            if name.elementsEqual("IEND".utf8) {
                if length != 0 { return .damaged }
                return !inflating || (ended && raster?.complete == true) ? .whole : .truncated
            }
            if inflating, name.elementsEqual("IDAT".utf8), length > 0 {
                for start in stride(from: offset + 8, to: next - 4, by: blockSize) {
                    guard !ended else { return .damaged }
                    let count = min(blockSize, next - 4 - start)
                    stream.next_in = UnsafeMutablePointer(mutating: bytes.baseAddress! + start)
                    stream.avail_in = uInt(count)
                    while true {
                        try Task.checkCancellation()
                        let (status, made) = output.withUnsafeMutableBytes { buffer -> (Int32, Int) in
                            stream.next_out = buffer.bindMemory(to: Bytef.self).baseAddress
                            stream.avail_out = uInt(buffer.count)
                            let status = inflate(&stream, Z_NO_FLUSH)
                            return (status, buffer.count - Int(stream.avail_out))
                        }
                        guard raster?.consume(output.prefix(made)) == true else { return .damaged }
                        if status == Z_STREAM_END {
                            guard stream.avail_in == 0 else { return .damaged }
                            ended = true
                            break
                        }
                        guard status == Z_OK || status == Z_BUF_ERROR else { return .damaged }
                        if status == Z_BUF_ERROR || (stream.avail_in == 0 && stream.avail_out > 0) { break }
                    }
                }
            }
            offset = next
        }
        return .truncated
    }

    private struct PNGScanlines {
        let passes: [(rows: Int, stride: Int)]
        var pass = 0
        var row = 0
        var nextFilter = 0
        var produced = 0

        var complete: Bool { pass == passes.count && produced == nextFilter }

        init?(_ bytes: Bytes, header: Int) {
            guard header + 25 <= bytes.count, be32(bytes, header) == 13,
                  bytes[(header + 4)..<(header + 8)].elementsEqual("IHDR".utf8) else { return nil }
            let fields = header + 8
            let width = be32(bytes, fields), height = be32(bytes, fields + 4), depth = Int(bytes[fields + 8])
            guard width > 0, height > 0, depth > 0, depth <= 16,
                  width <= ImageLoader.pixelLimit / height,
                  let channels = [0: 1, 2: 3, 3: 1, 4: 2, 6: 4][Int(bytes[fields + 9])],
                  bytes[fields + 10] == 0, bytes[fields + 11] == 0, bytes[fields + 12] <= 1 else { return nil }
            let geometry = bytes[fields + 12] == 0 ? [(0, 0, 1, 1)]
                : [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]
            passes = geometry.compactMap { x, y, dx, dy in
                guard width > x, height > y else { return nil }
                let columns = (width - x + dx - 1) / dx
                let rows = (height - y + dy - 1) / dy
                return (rows, (columns * depth * channels + 7) / 8 + 1)
            }
        }

        mutating func consume(_ bytes: ArraySlice<UInt8>) -> Bool {
            let end = produced + bytes.count
            while nextFilter < end {
                guard pass < passes.count, bytes[nextFilter - produced] <= 4 else { return false }
                nextFilter += passes[pass].stride
                row += 1
                if row == passes[pass].rows {
                    pass += 1
                    row = 0
                }
            }
            produced = end
            return true
        }
    }

    // MARK: BMP

    /// Uncompressed and bit-field rows must all lie within the file.
    private static func bmp(_ bytes: Bytes) -> ImageIntegrity {
        guard bytes.count >= 26 else { return .truncated }
        let pixels = le32(bytes, 10)
        let header = le32(bytes, 14)
        let width: Int, height: Int, depth: Int, compression: Int
        if header == 12 {
            width = le16(bytes, 18)
            height = le16(bytes, 20)
            depth = le16(bytes, 24)
            compression = 0
        } else {
            guard header >= 40, bytes.count >= 34 else { return .truncated }
            width = Int(Int32(bitPattern: UInt32(le32(bytes, 18))))
            height = Int(Int32(bitPattern: UInt32(le32(bytes, 22))))
            depth = le16(bytes, 28)
            compression = le32(bytes, 30)
        }
        // Run-length and embedded JPEG or PNG data are left to ImageIO.
        guard [0, 3, 6].contains(compression) else { return .whole }
        let row = (depth * abs(width) + 31) / 32 * 4
        let (size, overflow) = row.multipliedReportingOverflow(by: abs(height))
        return !overflow && pixels + size <= bytes.count ? .whole : .truncated
    }

    // MARK: TIFF

    /// Every image file directory, every value stored outside its entry, and every strip or tile lies within
    /// the file. The strip and tile tables are read where they are, never copied, and the walk stops at a work
    /// budget of one step per byte of the file. BigTIFF is left to ImageIO.
    private static func tiff(_ bytes: Bytes) throws -> ImageIntegrity {
        guard bytes.count >= 8 else { return .truncated }
        let little = bytes[0] == 0x49
        func value(_ at: Int, _ width: Int) -> Int? {
            guard at >= 0, at + width <= bytes.count else { return nil }
            var result = 0
            for index in 0..<width { result = result << 8 | Int(bytes[little ? at + width - 1 - index : at + index]) }
            return result
        }
        guard let version = value(2, 2), version == 42 || version == 43 else { return .damaged }
        if version == 43 { return .whole }
        let sizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4]
        var budget = bytes.count + 1_024
        var directory = value(4, 4) ?? 0
        var seen = Set<Int>()
        while directory != 0 {
            guard seen.insert(directory).inserted else { return .damaged }
            guard let entries = value(directory, 2), let next = value(directory + 2 + entries * 12, 4) else { return .truncated }
            budget -= entries + 1
            if budget < 0 { return .tooComplex }
            try Task.checkCancellation()
            // (where, width, count) of the strip or tile offsets and byte counts.
            var offsets: (Int, Int, Int)?
            var counts: (Int, Int, Int)?
            for index in 0..<entries {
                let entry = directory + 2 + index * 12
                guard let tag = value(entry, 2), let type = value(entry + 2, 2), let count = value(entry + 4, 4) else { return .truncated }
                let width = sizes[type] ?? 1
                let (size, overflow) = width.multipliedReportingOverflow(by: count)
                guard !overflow, let at = size <= 4 ? entry + 8 : value(entry + 8, 4), at + size <= bytes.count else { return .truncated }
                guard [273, 279, 324, 325].contains(tag), type == 3 || type == 4 else { continue }
                if tag == 273 || tag == 324 { offsets = (at, width, count) } else { counts = (at, width, count) }
            }
            guard offsets?.2 == counts?.2 else { return .damaged }
            if let offsets, let counts {
                budget -= offsets.2
                if budget < 0 { return .tooComplex }
                for index in 0..<offsets.2 {
                    if index & 0xFFFF == 0xFFFF { try Task.checkCancellation() }
                    guard let start = value(offsets.0 + index * offsets.1, offsets.1),
                          let length = value(counts.0 + index * counts.1, counts.1) else { return .truncated }
                    if start + length > bytes.count { return .truncated }
                }
            }
            directory = next
        }
        return .whole
    }
}
