import Foundation
import UniformTypeIdentifiers

/// How Save Body writes a body.
enum BodySaveMode: String, Sendable {
    /// Content codings removed, as an app would read it.
    case decoded
    /// The bytes as they crossed the wire, content coding and all.
    case asCaptured
}

/// Save Body…: writes a body as captured or decoded
/// to a temporary file beside the destination, then replaces the destination in one step. A cap, damaged
/// data, an error or cancellation leaves the destination as it was and removes the temporary file.
enum BodySaver {
    static let decodedLimit = 1 << 30

    enum Problem: LocalizedError, Equatable {
        case tooLarge(Int)
        case notDecoded(String)
        case damaged
        case exhausted

        var errorDescription: String? {
            switch self {
            case .tooLarge(let limit):
                "The decoded body is larger than \(BodyText.size(limit)). Save it as captured instead."
            case .notDecoded(let reason): "\(reason). Save it as captured instead."
            case .damaged: "The complete body on disk is damaged and was not saved."
            case .exhausted: "The body's stacked codings expand too far to decode. Save it as captured instead."
            }
        }
    }

    #if DEBUG
    /// Tests replace it to inject failures. Save Body stages through `StagedFile`.
    static var clearAccess: (Int32) -> Int32 {
        get { StagedFile.clearAccess }
        set { StagedFile.clearAccess = newValue }
    }
    #endif

    /// For a body Mitten kept only in part: what the user is told before saving it.
    static func warning(for stored: StoredBody) -> String? {
        guard !stored.complete else { return nil }
        return stored.label() + ". Mitten saves only the part it kept."
    }

    /// Never on the main thread.
    @discardableResult
    static func save(_ request: BodyRequest, from spool: BodySpool, as mode: BodySaveMode, to destination: URL,
                     tags: [String] = []) throws -> Int {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return try save(request, source: BodyLoader.open(request, in: spool), as: mode, to: destination, tags: tags)
    }

    /// Returns the number of bytes written.
    @discardableResult
    static func save(_ request: BodyRequest, source: WireSource, as mode: BodySaveMode, to destination: URL,
                     tags: [String] = [], decodedLimit: Int = decodedLimit) throws -> Int {
        var written = 0
        // StagedFile keeps the file private (0600, no inherited access) through the rename and after it, as
        // HAR export and saved captures leave theirs: a body can hold credentials. The rename publishes the
        // selected tags with the body bytes.
        let staged = try StagedFile(to: destination, tags: tags) { file in
            func put(_ data: Data) throws {
                try writeAll(file.fileDescriptor, data)
                written += data.count
            }
            do {
                switch mode {
                case .asCaptured:
                    let read = BodyLoader.reads(source)
                    while let data = try read() { try put(data) }
                case .decoded:
                    let outcome: BodyDecoder.Outcome
                    do {
                        outcome = try BodyDecoder.decode(encoding: request.stored.encoding, cap: decodedLimit,
                                                         read: BodyLoader.reads(source), write: put)
                    } catch let failure as BodyDecoder.Failure {
                        throw Problem.notDecoded(failure.label)
                    }
                    if outcome.end == .capped { throw Problem.tooLarge(decodedLimit) }
                    if outcome.end == .exhausted { throw Problem.exhausted }
                    // A kept prefix may end mid-stream; a complete body must not.
                    if request.stored.complete, let coding = outcome.unfinished {
                        throw Problem.notDecoded(BodyDecoder.Failure.incomplete(coding).label)
                    }
                }
            } catch is BodyReader.Failure {
                throw Problem.damaged
            }
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        try staged.commit()
        return written
    }

    /// A file name for the body: the URL's last path component, or "request" or "response", with an
    /// extension for its media type, and the coding's extensions when saved as captured.
    static func suggestedName(url: String?, request: BodyRequest, mode: BodySaveMode) -> String {
        var name = url.flatMap(URL.init(string:))?.lastPathComponent ?? ""
        name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" }
            .prefix(100).map(Character.init))
        if name.isEmpty || name.hasPrefix(".") { name = request.side.rawValue }
        let mime = request.mediaType.mime
        if (name as NSString).pathExtension.isEmpty, !mime.isEmpty,
           let suffix = UTType(mimeType: mime)?.preferredFilenameExtension {
            name += "." + suffix
        }
        guard mode == .asCaptured, let codings = try? BodyDecoder.codings(request.stored.encoding) else { return name }
        for coding in codings.reversed() {
            name += "." + coding.fileExtension
        }
        return name
    }
}
