import Darwin.POSIX.iconv
import Foundation

enum HARBodyProblem: Error {
    case read, decoding, limit, charset, redaction

    var note: String {
        switch self {
        case .read: "Complete body omitted because it could not be verified."
        case .decoding: "Complete body omitted because it could not be decoded."
        case .limit: "Complete body omitted because decoding exceeded the per-body limit."
        case .charset: "Complete body omitted because its text encoding could not be decoded."
        case .redaction: "Complete body omitted because its contents could not be reliably redacted."
        }
    }
}

/// Consumes one complete, immutable wire source at a time. The enclosing HAR writer can
/// discard the message if a late read, decoder, charset or redaction check fails.
struct HARCompleteBody {
    enum Format {
        case text, binary, json, form, omitted
    }

    let request: BodyRequest
    let source: WireSource
    private(set) var format: Format
    let decodedLimit: Int

    init(request: BodyRequest, source: WireSource, redacted: Bool, decodedLimit: Int) {
        self.request = request
        self.source = source
        self.decodedLimit = decodedLimit
        format = Self.format(for: request.mediaType.mime, redacted: redacted)
    }

    static func format(for mime: String, redacted: Bool) -> Format {
        if redacted {
            if mime == "application/json" || mime.hasSuffix("+json") { return .json }
            if mime == "application/x-www-form-urlencoded" { return .form }
            return .omitted
        }
        return BodyLoader.isText(mime) ? .text : .binary
    }

    /// A body without a media type or charset can be binary if its bytes fail the text heuristic.
    private var infersText: Bool {
        let type = request.mediaType
        return format == .text && type.mime.isEmpty && type.charset == nil
    }

    func binaryFallback() -> Self? {
        guard infersText else { return nil }
        var body = self
        body.format = .binary
        return body
    }

    func stream(write: (Data) throws -> Void) throws -> Int {
        guard source.length == request.stored.bytes, source.length > 0 else { throw HARBodyProblem.read }
        guard source.length <= decodedLimit else { throw HARBodyProblem.limit }
        let charset: HARTextDecoder?
        switch format {
        case .text, .json, .form:
            charset = try HARTextDecoder(request.mediaType.charset, guess: infersText)
        case .binary, .omitted:
            charset = nil
        }
        var json = HARJSONRedactor()
        var form = format == .form ? try HARFormRedactor(charset: request.mediaType.charset) : nil
        func text(_ bytes: Data) throws {
            if format == .json { try write(json.accept(bytes)) }
            else { try write(bytes) }
        }
        func formBytes(_ bytes: Data, charset: HARTextDecoder) throws {
            var start = bytes.startIndex
            while start < bytes.endIndex {
                try Task.checkCancellation()
                let end = min(start + HARBodyStringWriter.chunkSize, bytes.endIndex)
                try autoreleasepool {
                    if let sanitized = try form?.accept(bytes[start..<end]) { try charset.accept(sanitized, write: write) }
                }
                start = end
            }
        }

        let read = BodyLoader.reads(source)
        var wireBytes = 0
        let outcome: BodyDecoder.Outcome
        do {
            outcome = try BodyDecoder.decode(encoding: request.stored.encoding, cap: decodedLimit, read: {
                do {
                    guard let bytes = try read() else {
                        guard wireBytes == source.length else { throw HARBodyProblem.read }
                        return nil
                    }
                    guard bytes.count <= min(BodyLoader.readStep, source.length - wireBytes) else {
                        throw HARBodyProblem.read
                    }
                    wireBytes += bytes.count
                    return bytes
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw HARBodyProblem.read
                }
            }, write: { bytes in
                try autoreleasepool {
                    if let charset {
                        if form != nil { try formBytes(bytes, charset: charset) }
                        else { try charset.accept(bytes, write: text) }
                    }
                    else if format == .binary { try write(bytes) }
                }
            })
        } catch is BodyDecoder.Failure {
            throw HARBodyProblem.decoding
        }
        switch outcome.end {
        case .complete: break
        case .truncated: throw HARBodyProblem.decoding
        case .capped, .exhausted: throw HARBodyProblem.limit
        }
        try charset?.finish()
        if format == .json { try json.finish() }
        try form?.finish()
        return outcome.bytes
    }
}

/// Convert the entire coded text strictly, carrying only an incomplete character between chunks.
/// The charset comes through Core Foundation's IANA registry before reaching iconv.
private final class HARTextDecoder {
    private static let step = HARBodyStringWriter.chunkSize
    private let descriptor: iconv_t?
    private let guess: Bool
    private var utf8 = HARUTF8Validation()
    private var pending = Data()
    private var output: [CChar] = []

    init(_ charset: String?, guess: Bool) throws {
        self.guess = guess
        guard let charset, TextCharset(charset) != .utf8 else {
            descriptor = nil
            return
        }
        let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        guard encoding != kCFStringEncodingInvalidId,
              let name = CFStringConvertEncodingToIANACharSetName(encoding),
              let converter = iconv_open("UTF-8", name as String), converter != OpaquePointer(bitPattern: -1) else {
            throw HARBodyProblem.charset
        }
        descriptor = converter
        output = Array(repeating: 0, count: Self.step)
    }

    deinit {
        if let descriptor { iconv_close(descriptor) }
    }

    func accept(_ bytes: Data, write: (Data) throws -> Void) throws {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            try Task.checkCancellation()
            let end = min(start + Self.step, bytes.endIndex)
            let piece = bytes[start..<end]
            try autoreleasepool {
                if let descriptor { try convert(piece, using: descriptor, write: write) }
                else { try validate(piece, write: write) }
            }
            start = end
        }
    }

    func finish() throws {
        guard pending.isEmpty, utf8.isComplete else { throw HARBodyProblem.charset }
    }

    private func validate(_ data: Data, write: (Data) throws -> Void) throws {
        for byte in data {
            guard utf8.accept(byte), !guess || byte >= 32 || byte == 9 || byte == 10 || byte == 13 else {
                throw HARBodyProblem.charset
            }
        }
        if !data.isEmpty { try write(data) }
    }

    private func convert(_ piece: Data, using descriptor: iconv_t, write: (Data) throws -> Void) throws {
        let data = pending.isEmpty ? piece : pending + piece
        pending = Data()
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var input = UnsafeMutablePointer(mutating: bytes.bindMemory(to: CChar.self).baseAddress)
            var remaining = bytes.count
            while remaining > 0 {
                let before = remaining
                var unused = Self.step
                let (value, failure) = output.withUnsafeMutableBufferPointer { out in
                    var target = out.baseAddress
                    let value = iconv(descriptor, &input, &remaining, &target, &unused)
                    return (value, errno)
                }
                let produced = Self.step - unused
                if value == -1 {
                    switch failure {
                    case EINVAL:
                        guard remaining <= 64 else { throw HARBodyProblem.charset }
                        pending = Data(data.suffix(remaining))
                    case E2BIG:
                        guard before != remaining || produced > 0 else { throw HARBodyProblem.charset }
                    default: throw HARBodyProblem.charset
                    }
                } else {
                    guard value == 0, remaining == 0 else { throw HARBodyProblem.charset }
                }
                if produced > 0 {
                    let converted = output.withUnsafeBytes { Data($0.prefix(produced)) }
                    try validate(converted, write: write)
                }
                if value == -1 && failure == EINVAL { return }
            }
        }
    }
}
