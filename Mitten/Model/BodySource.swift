import Foundation

enum BodySource: Sendable, Equatable {
    case stored(BodyRequest, BodySpool)
    case retained(String)
    case unavailable(String)

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case let (.stored(a, spoolA), .stored(b, spoolB)): a == b && spoolA === spoolB
        case let (.retained(a), .retained(b)): a.utf8.elementsEqual(b.utf8)
        case let (.unavailable(a), .unavailable(b)): a == b
        default: false
        }
    }

    init(_ flow: TrafficFlow, spool: BodySpool?, availability: CompleteBodies) {
        let response = flow.response
        if flow.missingHARResponse { self = .unavailable("No response recorded"); return }
        if flow.error != nil { self = .unavailable("Response failed"); return }
        if flow.interrupted || response.stored?.reason == .interrupted {
            self = .unavailable("Response interrupted")
            return
        }
        if flow.isPending { self = .unavailable("Response pending"); return }

        if let spool, let request = BodyRequest(flow: flow, side: .response), request.stored.complete {
            self = .stored(request, spool)
            return
        }
        if let stored = response.stored, stored.complete, stored.bytes == 0 {
            self = .retained("")
            return
        }

        if let preview = response.body, preview.truncated != true {
            if preview.kind == .empty { self = .retained(""); return }
            if preview.kind == .text, let text = preview.text {
                let type = response.headers?.last(named: "content-type")?.value
                let (mime, charset) = BodyRequest.mediaType(of: type ?? preview.mime)
                let codings = response.headers?.filter { $0.name.lowercased() == "content-encoding" }.map(\.value)
                let identity = BodyDecoder.isIdentity(codings?.joined(separator: ","))
                let declared = TextCharset(declared: charset)
                let utf8 = declared == .utf8
                let ascii = declared == .ascii
                let byteCountMatches = identity && (utf8 || ascii) && preview.byteCount == text.utf8.count
                let isProven = preview.truncated == false || preview.replayUTF8 == true || byteCountMatches
                // Saved replays hold the URLSession preview, which decodes callback bytes as UTF-8.
                // For a non-identity origin coding we cannot determine the coding of those bytes.
                if flow.isLocallySent && (!identity || (!utf8 && !ascii) || (ascii && !text.utf8.allSatisfy { $0 < 128 })) {
                    self = .unavailable("Retained text has an unsupported encoding")
                } else if !BodyLoader.isText(mime) {
                    self = .unavailable("Binary body")
                } else if !isProven || (identity && (utf8 || ascii) && preview.byteCount != nil && !byteCountMatches) {
                    self = .unavailable("Complete text was not retained")
                } else {
                    self = .retained(text)
                }
                return
            }
        }

        if response.stored?.released == true || response.body?.kind == .released {
            self = .unavailable("Body released")
        } else if let stored = response.stored, !stored.complete {
            self = .unavailable(stored.label())
        } else if response.body?.truncated == true || response.effectiveStreamPreview?.truncated == true {
            self = .unavailable("Body truncated")
        } else if response.body?.kind == .binary {
            self = .unavailable("Binary body")
        } else if availability == .unavailable || response.stored?.onDisk == true {
            self = .unavailable("Complete body unavailable")
        } else {
            self = .unavailable("Body missing")
        }
    }

    init(requestOf flow: TrafficFlow, spool: BodySpool?, availability: CompleteBodies) {
        let message = flow.request
        if flow.tunnel != nil {
            self = .unavailable("Request body unavailable for an opaque connection")
            return
        }
        if flow.importedFromHAR {
            // A stored HAR body is the archive's representation, which may be rewritten or incomplete.
            if message.harWireBytes == 0, message.harBody == .absent || message.harBody == .empty {
                self = .retained("")
            } else if message.harBody == .unsupported {
                self = .unavailable("Unsupported HAR request body encoding")
            } else if message.harBody == .absent {
                self = .unavailable("No request body representation supplied in the HAR")
            } else {
                self = .unavailable("The HAR request body does not establish complete captured text")
            }
            return
        }

        // The first request event carries headers only. A response or a stored record can arrive before
        // the final request event, which identifies which request body actually reached capture.
        guard let preview = message.body else {
            if message.stored?.released == true { self = .unavailable("Request body released") }
            else if message.stored?.reason == .interrupted { self = .unavailable("Request body transfer ended early") }
            else if message.effectiveStreamPreview != nil || flow.requestStreamed == true {
                self = .unavailable("Complete streamed request body unavailable")
            } else if message.stored != nil { self = .unavailable("Final request body metadata missing") }
            else if flow.error != nil { self = .unavailable("Request body unavailable after the exchange failed") }
            else if flow.interrupted { self = .unavailable("Request body unavailable after the exchange was interrupted") }
            else { self = .unavailable(flow.isPending ? "Request body has not arrived" : "Request body missing") }
            return
        }
        if let spool, let request = BodyRequest(flow: flow, side: .request), request.stored.complete {
            self = .stored(request, spool)
            return
        }
        if message.stored?.reason == .interrupted {
            self = .unavailable("Request body transfer ended early")
            return
        }
        if preview.kind == .empty, preview.truncated != true, (preview.byteCount ?? 0) == 0, (message.stored?.bytes ?? 0) == 0 {
            self = .retained("")
            return
        }
        if preview.kind == .text, preview.truncated != true, let text = preview.text {
            let type = BodyRequest.contentType(of: message) ?? preview.contentType ?? preview.mime
            let (mime, charset) = BodyRequest.mediaType(of: type)
            guard BodyLoader.isText(mime) else { self = .unavailable("Binary request body"); return }
            let encodings = message.headers?.filter { $0.name.caseInsensitiveCompare("content-encoding") == .orderedSame }.map(\.value)
            let coding = message.stored?.encoding ?? encodings?.joined(separator: ",")
            guard let codings = try? BodyDecoder.codings(coding) else {
                self = .unavailable("Unsupported request Content-Encoding")
                return
            }
            let declared = TextCharset(declared: charset)
            let utf8Wire = codings.isEmpty && (declared == .utf8 || declared == .ascii)
            if let charset, declared == nil, CFStringConvertIANACharSetNameToEncoding(charset as CFString) == kCFStringEncodingInvalidId {
                self = .unavailable("Unsupported request body charset")
                return
            }
            if (flow.isLocallySent && !utf8Wire) || (declared == .ascii && !text.utf8.allSatisfy { $0 < 128 }) {
                self = .unavailable("Unsupported retained request text encoding")
                return
            }
            let wireBytes = preview.byteCount ?? message.stored.flatMap { $0.complete ? $0.bytes : nil }
            let lengthMatches = utf8Wire && wireBytes == text.utf8.count
            let proven = preview.truncated == false || (preview.replayUTF8 == true && utf8Wire) || lengthMatches
            if proven, !utf8Wire || wireBytes == nil || lengthMatches {
                self = .retained(text)
                return
            }
        }

        if message.stored?.released == true || preview.kind == .released {
            self = .unavailable("Request body released")
        } else if let stored = message.stored, !stored.complete {
            self = .unavailable(stored.label())
        } else if preview.truncated == true {
            self = .unavailable("Request body truncated")
        } else if preview.kind == .binary {
            self = .unavailable("Binary request body")
        } else if message.effectiveStreamPreview != nil || flow.requestStreamed == true {
            self = .unavailable("Complete streamed request body unavailable")
        } else if availability == .unavailable || message.stored?.onDisk == true {
            self = .unavailable("Complete request body unavailable")
        } else if preview.kind == .text || preview.kind == .empty {
            self = .unavailable("Complete request text was not retained")
        } else {
            self = .unavailable("Request body preview unavailable")
        }
    }

    /// Inspection can use the representation supplied in a HAR. Comparison and replay
    /// separately require evidence of the original request bytes.
    static func inspection(of flow: TrafficFlow, side: StoredRecord.Side, spool: BodySpool?,
                           availability: CompleteBodies) -> Self {
        let message = flow.message(side)
        if message.harBody == .text || message.harBody == .base64 {
            if let spool, let request = BodyRequest(flow: flow, side: side), request.stored.complete {
                return .stored(request, spool)
            }
            if let preview = message.body, preview.kind == .text, preview.truncated == false, let text = preview.text {
                return .retained(text)
            }
            return .unavailable("Complete HAR body unavailable.")
        }
        if side == .response { return BodySource(flow, spool: spool, availability: availability) }
        return BodySource(requestOf: flow, spool: spool, availability: availability)
    }

    enum Loaded {
        case text(String)
        case unavailable(String)

        var label: String {
            switch self {
            case .text(let text): text.isEmpty ? "Empty body" : "Complete text"
            case .unavailable(let reason): reason
            }
        }
    }

    func load(allowHARText: Bool = false) throws -> Loaded {
        try Task.checkCancellation()
        switch self {
        case .retained(let text):
            return text.utf8.count <= BodyPair.byteLimit ? .text(text) : .unavailable(BodyPair.sizeMessage)
        case .unavailable(let reason): return .unavailable(reason)
        case let .stored(request, spool):
            guard request.stored.bytes <= BodyPair.byteLimit else { return .unavailable(BodyPair.sizeMessage) }
            guard (allowHARText && request.harBody == .text) || BodyLoader.isText(request.mediaType.mime) else {
                return .unavailable("Binary body")
            }
            do {
                let reader = try BodyLoader.open(request, in: spool)
                guard reader.length == request.stored.bytes else { throw BodyLoader.Problem.damaged }
                var bytes = Data()
                let outcome = try BodyDecoder.decode(encoding: request.stored.encoding, cap: BodyPair.byteLimit,
                                                     read: BodyLoader.reads(reader)) { bytes.append($0) }
                switch outcome.end {
                case .complete: break
                case .capped, .exhausted: return .unavailable(BodyPair.sizeMessage)
                case .truncated: return .unavailable("Content encoding ends early")
                }
                try Task.checkCancellation()
                switch BodyLoader.text(bytes, request: request, partial: false) {
                case .failure(let problem):
                    return .unavailable(problem.reason ?? "Binary or invalid text body")
                case .success(let text):
                    let charset = request.mediaType.charset
                    // Foundation strips a UTF-8 BOM. Keep that scalar in the exact comparison.
                    if TextCharset(declared: charset) == .utf8 {
                        return .text(String(decoding: bytes, as: UTF8.self))
                    }
                    return .text(text)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let problem as BodyDecoder.Failure {
                return .unavailable(problem.label)
            } catch let problem as BodyLoader.Problem {
                return .unavailable(problem.localizedDescription)
            } catch is BodyReader.Failure {
                return .unavailable(BodyLoader.Problem.damaged.localizedDescription)
            } catch {
                return .unavailable(BodyLoader.Problem.unreadable.localizedDescription)
            }
        }
    }
}
