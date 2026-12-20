import Compression
import CZstd
import Foundation
import zlib

/// A content coding Mitten undoes for complete bodies.
enum ContentCoding: String, Sendable {
    case gzip, deflate, br, zstd

    /// The file extension a body saved as captured gets for this coding.
    var fileExtension: String {
        switch self {
        case .gzip: "gz"
        case .deflate: "zz"
        case .br: "br"
        case .zstd: "zst"
        }
    }
}

/// Streams a body's wire bytes through its content codings: gzip and deflate (zlib or raw) with the
/// system zlib, br with the Compression framework and zstd with the vendored decoder
/// (Mitten/Vendor/zstd). Each stage produces at most `step` bytes at a time and decoding stops once the
/// consumer's cap is reached, so a decompression bomb costs at most that cap. Nothing here holds a whole
/// body: the caller supplies wire bytes and takes decoded bytes piece by piece.
enum BodyDecoder {
    /// The most output any stage produces at once.
    static let step = 1 << 20
    /// Stacked codings beyond this many are shown as captured.
    static let codingLimit = 2
    /// RFC 9659: the zstd content coding uses a window of at most 8 MiB.
    static let zstdWindowLog: Int32 = 23

    enum End: Equatable, Sendable {
        /// The input and every coded stream ended.
        case complete
        /// Output reached the consumer's cap and more would follow.
        case capped
        /// The input ended before a coded stream did, as a kept prefix does.
        case truncated
        /// An outer coding produced more than the work budget while the inner one gave the consumer too
        /// little to reach its cap: nothing is known about the decoded size.
        case exhausted
    }

    struct Outcome: Equatable, Sendable {
        var end: End
        /// Decoded bytes passed to the consumer, never more than the cap.
        var bytes: Int
        /// For `truncated`: the first coding whose stream did not end.
        var unfinished: ContentCoding? = nil
    }

    enum Failure: Error, Equatable, Sendable {
        /// A coding Mitten does not decode, or more than `codingLimit` of them.
        case unsupported(String)
        /// The coded data is not valid for this coding.
        case corrupt(ContentCoding)
        /// The input ended before this coding's stream did, in a body that should be whole.
        case incomplete(ContentCoding)

        /// Why the body is shown or saved as captured instead.
        var label: String {
            switch self {
            case .unsupported(let reason): "Not decoded: \(reason)"
            case .corrupt(let coding): "Could not decode \(coding.rawValue): the data is not valid \(coding.rawValue)"
            case .incomplete(let coding): "Could not decode \(coding.rawValue): the data ends early"
            }
        }
    }

    /// Whether `encoding` names no coding to undo. An unsupported or unrecognized coding is not identity.
    static func isIdentity(_ encoding: String?) -> Bool {
        (try? codings(encoding))?.isEmpty == true
    }

    /// The codings to undo, in decoding order (the reverse of the header's), or none for identity.
    static func codings(_ encoding: String?) throws -> [ContentCoding] {
        guard let encoding else { return [] }
        var codings: [ContentCoding] = []
        for part in encoding.split(separator: ",") {
            let token = part.trimmingCharacters(in: .whitespaces).lowercased()
            switch token {
            case "", "identity": continue
            case "gzip", "x-gzip": codings.append(.gzip)
            case "deflate": codings.append(.deflate)
            case "br": codings.append(.br)
            case "zstd": codings.append(.zstd)
            case "unrecognized": throw Failure.unsupported("unrecognized content encoding")
            default: throw Failure.unsupported("\(token.prefix(32)) encoding")
            }
        }
        guard codings.count <= codingLimit else { throw Failure.unsupported("more than \(codingLimit) stacked encodings") }
        return codings.reversed()
    }

    /// Decodes the wire bytes `read` returns (nil at the end) and passes decoded bytes to `write`, in
    /// pieces of at most `step`, until `cap` bytes have been passed. Throws `Failure` for an unsupported
    /// coding or corrupt data, `CancellationError` when the task is cancelled, and whatever `read` or
    /// `write` throws. Bytes already written stay written.
    static func decode(encoding: String?, cap: Int, read: () throws -> Data?, write: (Data) throws -> Void) throws -> Outcome {
        let codings = try codings(encoding)
        let stages = try codings.map(stage)
        var delivered = 0
        var capped = false
        func sink(_ piece: Data) throws -> Bool {
            try Task.checkCancellation()
            let room = cap - delivered
            guard piece.count <= room else {
                if room > 0 {
                    try write(piece.prefix(room))
                    delivered += room
                }
                capped = true
                return false
            }
            if !piece.isEmpty {
                try write(piece)
                delivered += piece.count
            }
            return true
        }
        // Bytes passed between two stacked codings. Without a bound, an inner coding that consumes much and
        // emits little (padding, skippable frames) would let the outer one run far past the consumer's cap.
        let budget = cap > Int.max - step ? Int.max : cap + step
        var intermediate = 0
        var exhausted = false
        // Stage `index` takes the piece; past the last stage, the consumer does.
        func push(_ piece: Data, _ index: Int) throws -> Bool {
            try Task.checkCancellation()
            guard index < stages.count else { return try sink(piece) }
            if index > 0 {
                intermediate += piece.count
                guard intermediate <= budget else {
                    exhausted = true
                    return false
                }
            }
            return try stages[index].feed(piece) { try push($0, index + 1) }
        }
        while let chunk = try read() {
            try Task.checkCancellation()
            var offset = chunk.startIndex
            // Identity output and every stage's input go in pieces of at most one step.
            while offset < chunk.endIndex {
                let end = chunk.index(offset, offsetBy: min(step, chunk.endIndex - offset))
                guard try push(chunk[offset..<end], 0) else { return Outcome(end: exhausted ? .exhausted : .capped, bytes: delivered) }
                offset = end
            }
        }
        var unfinished: ContentCoding?
        for (index, stage) in stages.enumerated() {
            let ended = try stage.finish { try push($0, index + 1) }
            if exhausted { return Outcome(end: .exhausted, bytes: delivered) }
            if capped { return Outcome(end: .capped, bytes: delivered) }
            if !ended && unfinished == nil { unfinished = codings[index] }
        }
        return Outcome(end: unfinished == nil ? .complete : .truncated, bytes: delivered, unfinished: unfinished)
    }

    private static func stage(_ coding: ContentCoding) throws -> DecodeStage {
        switch coding {
        case .gzip, .deflate: return InflateStage(coding)
        case .br: return try BrotliStage()
        case .zstd: return try ZstdStage()
        }
    }
}

private protocol DecodeStage: AnyObject {
    /// Decodes `input`, passing each output piece of at most `BodyDecoder.step` bytes to `emit`. Returns
    /// false as soon as `emit` does, which means the consumer wants no more.
    func feed(_ input: Data, _ emit: (Data) throws -> Bool) throws -> Bool
    /// The input has ended. Returns whether the coded stream ended with it; false means truncated.
    func finish(_ emit: (Data) throws -> Bool) throws -> Bool
}

/// gzip (one member or several) and deflate, zlib-wrapped or raw, with the system zlib.
private final class InflateStage: DecodeStage {
    private let coding: ContentCoding
    private var stream = z_stream()
    private var initialized = false
    /// The coded stream reached its end; only another gzip member may follow.
    private var ended = false
    private var received = false
    /// The first bytes of a deflate stream, held only until wrapper selection.
    private var head = Data()
    private var output = [UInt8](repeating: 0, count: BodyDecoder.step)

    init(_ coding: ContentCoding) {
        self.coding = coding
    }

    deinit {
        if initialized { inflateEnd(&stream) }
    }

    private func start(windowBits: Int32) throws {
        guard inflateInit2_(&stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw BodyDecoder.Failure.corrupt(coding)
        }
        initialized = true
    }

    func feed(_ input: Data, _ emit: (Data) throws -> Bool) throws -> Bool {
        guard !input.isEmpty else { return true }
        received = true
        var input = input
        if !initialized {
            if coding == .gzip {
                try start(windowBits: 15 + 16)
            } else {
                let wasSplit = !head.isEmpty
                // Two wrapper bytes, one block type byte and four stored-block length bytes.
                let lookahead = input.prefix(7 - head.count)
                head.append(lookahead)
                guard let windowBits = deflateWindowBits() else { return true }
                try start(windowBits: windowBits)
                let prefix = head
                head = Data()
                if wasSplit {
                    guard try inflate(prefix, emit) else { return false }
                    input = input.dropFirst(lookahead.count)
                }
            }
        }
        return input.isEmpty ? true : try inflate(input, emit)
    }

    private func deflateWindowBits() -> Int32? {
        guard head.count >= 2 else { return nil }
        let first = Int(head[0]), second = Int(head[1])
        let zlibHeader = first & 0x0F == 8 && first >> 4 <= 7 && (first << 8 | second) % 31 == 0
        guard zlibHeader else { return -15 }
        if second & 0x20 != 0 { return 15 } // FDICT: zlib will report the missing dictionary.

        // A zlib CMF byte also encodes a nonfinal raw stored block. Choose raw only if its
        // length pair matches and the first block of the wrapped interpretation is impossible.
        guard head.count >= 3 else { return nil }
        let wrappedType = (head[2] >> 1) & 3
        guard wrappedType == 0 || wrappedType == 3 else { return 15 }
        guard head.count >= 5 else { return nil }
        guard head[1] ^ head[3] == 0xFF, head[2] ^ head[4] == 0xFF else { return 15 }
        if wrappedType == 3 { return -15 } // Reserved block type.
        // The low byte alone can rule out the wrapped length pair. Decide before EOF
        // if this is the first available byte of the raw payload.
        guard head.count >= 6 else { return nil }
        guard head[3] ^ head[5] == 0xFF else { return -15 }
        guard head.count >= 7 else { return nil }
        return head[4] ^ head[6] == 0xFF ? 15 : -15
    }

    func finish(_ emit: (Data) throws -> Bool) throws -> Bool {
        if head.count >= 2 {
            // EOF during an inconclusive probe. Let zlib distinguish truncation from corruption.
            try Task.checkCancellation()
            try start(windowBits: 15)
            guard try inflate(head, emit) else { return false }
        }
        return ended || !received
    }

    private func inflate(_ input: Data, _ emit: (Data) throws -> Bool) throws -> Bool {
        let coding = coding
        return try input.withUnsafeBytes { (source: UnsafeRawBufferPointer) throws -> Bool in
            var next = source.bindMemory(to: Bytef.self).baseAddress
            var available = source.count
            defer {
                stream.next_in = nil
                stream.avail_in = 0
            }
            while true {
                if ended {
                    guard available > 0 else { return true }
                    // Another gzip member may follow; anything after a zlib or raw stream is invalid.
                    guard coding == .gzip, inflateReset(&stream) == Z_OK else { throw BodyDecoder.Failure.corrupt(coding) }
                    ended = false
                }
                stream.next_in = UnsafeMutablePointer(mutating: next)
                stream.avail_in = uInt(available)
                let (status, produced) = output.withUnsafeMutableBytes { buffer -> (Int32, Int) in
                    stream.next_out = buffer.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(buffer.count)
                    let status = zlib.inflate(&stream, Z_NO_FLUSH)
                    return (status, buffer.count - Int(stream.avail_out))
                }
                next = UnsafePointer(stream.next_in)
                available = Int(stream.avail_in)
                if produced > 0, !(try emit(Data(output[0..<produced]))) { return false }
                switch status {
                case Z_STREAM_END:
                    ended = true
                case Z_OK, Z_BUF_ERROR:
                    // Z_BUF_ERROR: no progress was possible, which is only valid when the input is used up.
                    if available == 0 && produced < output.count { return true }
                    if status == Z_BUF_ERROR && produced == 0 { throw BodyDecoder.Failure.corrupt(coding) }
                default:
                    throw BodyDecoder.Failure.corrupt(coding)
                }
            }
        }
    }
}

/// br with the Compression framework.
private final class BrotliStage: DecodeStage {
    private let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    private var ended = false
    private var received = false
    private var output = [UInt8](repeating: 0, count: BodyDecoder.step)

    init() throws {
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else {
            stream.deallocate()
            throw BodyDecoder.Failure.corrupt(.br)
        }
    }

    deinit {
        compression_stream_destroy(stream)
        stream.deallocate()
    }

    func feed(_ input: Data, _ emit: (Data) throws -> Bool) throws -> Bool {
        guard !input.isEmpty else { return true }
        received = true
        guard !ended else { throw BodyDecoder.Failure.corrupt(.br) }
        return try input.withUnsafeBytes { source in
            stream.pointee.src_ptr = source.bindMemory(to: UInt8.self).baseAddress!
            stream.pointee.src_size = source.count
            return try process(flags: 0, emit)
        }
    }

    func finish(_ emit: (Data) throws -> Bool) throws -> Bool {
        guard received, !ended else { return true }
        // An empty source with FINALIZE flushes what is left. A stream that cannot end was cut short.
        var empty: UInt8 = 0
        return try withUnsafePointer(to: &empty) { pointer in
            stream.pointee.src_ptr = pointer
            stream.pointee.src_size = 0
            do {
                _ = try process(flags: Int32(COMPRESSION_STREAM_FINALIZE.rawValue), emit)
            } catch BodyDecoder.Failure.corrupt {
                return false
            }
            return ended
        }
    }

    private func process(flags: Int32, _ emit: (Data) throws -> Bool) throws -> Bool {
        while true {
            let (status, produced) = output.withUnsafeMutableBytes { buffer -> (compression_status, Int) in
                stream.pointee.dst_ptr = buffer.bindMemory(to: UInt8.self).baseAddress!
                stream.pointee.dst_size = buffer.count
                let status = compression_stream_process(stream, flags)
                return (status, buffer.count - stream.pointee.dst_size)
            }
            if produced > 0, !(try emit(Data(output[0..<produced]))) { return false }
            switch status {
            case COMPRESSION_STATUS_END:
                ended = true
                // Bytes after the end of a br stream are not part of it.
                if stream.pointee.src_size > 0 { throw BodyDecoder.Failure.corrupt(.br) }
                return true
            case COMPRESSION_STATUS_OK:
                if stream.pointee.src_size == 0 && produced < output.count { return true }
            default:
                throw BodyDecoder.Failure.corrupt(.br)
            }
        }
    }
}

/// zstd with the vendored single-file decoder. Concatenated frames decode in turn, as RFC 8878 allows.
private final class ZstdStage: DecodeStage {
    private let stream: OpaquePointer
    /// The streaming decoder is ready for a new frame header.
    private var between = true
    /// Only a header that straddles two input pieces is retained (at most 18 bytes).
    private var header = Data()
    private var output = [UInt8](repeating: 0, count: BodyDecoder.step)

    init() throws {
        guard let stream = ZSTD_createDStream() else { throw BodyDecoder.Failure.corrupt(.zstd) }
        self.stream = stream
        guard ZSTD_isError(ZSTD_initDStream(stream)) == 0,
              ZSTD_isError(ZSTD_DCtx_setParameter(stream, ZSTD_d_windowLogMax, BodyDecoder.zstdWindowLog)) == 0 else {
            ZSTD_freeDStream(stream)
            throw BodyDecoder.Failure.corrupt(.zstd)
        }
    }

    deinit {
        ZSTD_freeDStream(stream)
    }

    func feed(_ input: Data, _ emit: (Data) throws -> Bool) throws -> Bool {
        return try input.withUnsafeBytes { source in
            var inBuffer = ZSTD_inBuffer(src: source.baseAddress, size: source.count, pos: 0)
            while inBuffer.pos < inBuffer.size {
                try Task.checkCancellation()
                if between {
                    guard try validateHeader(in: source, from: &inBuffer.pos) else { return true }
                    if !header.isEmpty {
                        let prefix = header
                        header = Data()
                        guard try prefix.withUnsafeBytes({ bytes in
                            var prefix = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
                            return try decompress(&prefix, emit)
                        }) else { return false }
                        // A header alone can finish a skippable frame with an empty payload.
                        continue
                    }
                }
                guard try decompress(&inBuffer, emit) else { return false }
            }
            return true
        }
    }

    /// Checks a frame before libzstd sees it. Its single-pass shortcut can bypass windowLogMax.
    private func validateHeader(in source: UnsafeRawBufferPointer, from offset: inout Int) throws -> Bool {
        if header.isEmpty {
            let bytes = UnsafeRawBufferPointer(rebasing: source[offset...])
            if try headerSizeNeeded(bytes) == 0 { return true }
            header.append(contentsOf: bytes)
            return false
        }
        while true {
            let needed = try header.withUnsafeBytes(headerSizeNeeded)
            if needed == 0 { return true }
            guard offset < source.count else { return false }
            let end = min(source.count, offset + needed - header.count)
            header.append(contentsOf: source[offset..<end])
            offset = end
        }
    }

    private func headerSizeNeeded(_ bytes: UnsafeRawBufferPointer) throws -> Int {
        var frame = ZSTD_FrameHeader()
        let needed = ZSTD_getFrameHeader(&frame, bytes.baseAddress, bytes.count)
        guard ZSTD_isError(needed) == 0 else { throw BodyDecoder.Failure.corrupt(.zstd) }
        if needed == 0, frame.windowSize > 1 << BodyDecoder.zstdWindowLog {
            throw BodyDecoder.Failure.corrupt(.zstd)
        }
        return needed
    }

    private func decompress(_ input: inout ZSTD_inBuffer, _ emit: (Data) throws -> Bool) throws -> Bool {
        while true {
            let (hint, produced) = output.withUnsafeMutableBytes { buffer -> (Int, Int) in
                var outBuffer = ZSTD_outBuffer(dst: buffer.baseAddress, size: buffer.count, pos: 0)
                let hint = ZSTD_decompressStream(stream, &outBuffer, &input)
                return (hint, outBuffer.pos)
            }
            guard ZSTD_isError(hint) == 0 else { throw BodyDecoder.Failure.corrupt(.zstd) }
            between = hint == 0
            if produced > 0, !(try emit(Data(output[0..<produced]))) { return false }
            if between || (input.pos == input.size && produced < output.count) { return true }
        }
    }

    func finish(_ emit: (Data) throws -> Bool) throws -> Bool {
        between && header.isEmpty
    }
}
