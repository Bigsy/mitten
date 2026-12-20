import Foundation

/// Searches the inspector's bounded text without retaining body bytes in the result.
enum FullBodySearch {
    struct Result: Equatable, Sendable {
        var matched: Bool
        var request: String?
        var response: String?
        var partial: Int
        var unavailable: Int
        var skipped: Int
    }

    enum Body {
        case text(String, whole: Bool)
        case empty, unavailable, skipped
    }

    /// Every term must appear in a request or response body. Coverage counts each side at most once.
    static func search(_ flow: TrafficFlow, terms: [String], spool: BodySpool?) throws -> Result {
        dispatchPrecondition(condition: .notOnQueue(.main))
        try Task.checkCancellation()
        var result = Result(matched: terms.isEmpty, partial: 0, unavailable: 0, skipped: 0)
        guard !terms.isEmpty, flow.tunnel == nil else { return result }
        var matched = Array(repeating: false, count: terms.count)
        for side in StoredRecord.Side.allCases {
            try Task.checkCancellation()
            try autoreleasepool {
                switch try body(flow, side: side, spool: spool) {
                case .text(let text, let whole):
                    if !whole { result.partial += 1 }
                    let searchable = text as NSString
                    var first: String?
                    for (index, term) in terms.enumerated() {
                        try Task.checkCancellation()
                        if searchable.range(of: term, options: .caseInsensitive).location != NSNotFound {
                            matched[index] = true
                            if first == nil { first = term }
                        }
                    }
                    if side == .request { result.request = first } else { result.response = first }
                case .unavailable: result.unavailable += 1
                case .skipped: result.skipped += 1
                case .empty: break
                }
            }
        }
        try Task.checkCancellation()
        result.matched = matched.allSatisfy { $0 }
        return result
    }

    /// The scanner and inspector use the same text when a retained preview covers more of the body.
    static func prefersPreview(for message: MessageSnapshot, over loaded: BodyText) -> Bool {
        let stored = loaded.searchText
        guard stored == nil || !loaded.isWhole,
              let preview = message.retainedPreview, preview.kind == .text, let text = preview.text,
              canSearch(preview, in: message) else { return false }
        guard let stored else { return true }
        return text.utf8.count > stored.utf8.count && text.utf8.starts(with: stored.utf8)
    }

    private static func canSearch(_ preview: BodyPreview, in message: MessageSnapshot) -> Bool {
        if message.harBody == .unsupported { return false }
        let type = BodyRequest.contentType(of: message) ?? preview.contentType ?? preview.mime
        return message.harBody == .text || BodyLoader.isText(BodyRequest.mediaType(of: type).mime)
    }

    private static func previewBody(_ preview: BodyPreview, text: String, in message: MessageSnapshot) -> Body {
        let whole = message.effectiveStreamPreview == nil && preview.truncated != true
            && message.stored?.reason != .interrupted && (preview.truncated == false || preview.replayUTF8 == true)
        return whole || !text.isEmpty ? .text(text, whole: whole) : .unavailable
    }

    static func body(_ flow: TrafficFlow, side: StoredRecord.Side, spool: BodySpool?) throws -> Body {
        let message = flow.message(side)
        if message.harBody == .unsupported { return .skipped }
        var storedCoverage: Body?
        if let request = BodyRequest(flowID: flow.id, side: side, message: message) {
            let stored = try storedBody(request, spool: spool, message: message)
            if case .text = stored { return stored }
            storedCoverage = stored
        }

        if let preview = message.retainedPreview {
            switch preview.kind {
            case .text:
                if let text = preview.text {
                    guard canSearch(preview, in: message) else { return .skipped }
                    return previewBody(preview, text: text, in: message)
                }
            case .empty:
                if message.stored == nil || message.stored?.complete == true && message.stored?.bytes == 0 {
                    return (message.harWireBytes ?? 0) > 0 ? .unavailable : .empty
                }
            case .binary:
                return storedCoverage ?? .skipped
            case .unavailable, .released:
                break
            }
            return storedCoverage ?? .unavailable
        }

        if let storedCoverage { return storedCoverage }
        if let stored = message.stored { return stored.complete && stored.bytes == 0 ? .empty : .unavailable }
        if let wireBytes = message.harWireBytes { return wireBytes > 0 ? .unavailable : .empty }
        if message.harBody == .absent {
            return side == .response && flow.missingHARResponse ? .empty : .unavailable
        }
        if side == .request {
            // The first request event carries only headers. An early response can arrive before the request body.
            return message.headers != nil || flow.requestStreamed == true ? .unavailable : .empty
        }
        return flow.isPending ? .unavailable : .empty
    }

    private static func storedBody(_ request: BodyRequest, spool: BodySpool?, message: MessageSnapshot) throws -> Body {
        guard request.harBody == .text || BodyLoader.isText(request.mediaType.mime),
              (try? BodyDecoder.codings(request.stored.encoding)) != nil else { return .skipped }
        guard let spool else { return .unavailable }
        do {
            let body = try BodyLoader.load(request, from: spool)
            if prefersPreview(for: message, over: body), let preview = message.retainedPreview, let text = preview.text {
                return previewBody(preview, text: text, in: message)
            }
            if let text = body.searchText {
                return .text(text, whole: body.isWhole)
            }
            return body.fallback != nil || body.exhausted || body.text != nil ? .unavailable : .skipped
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unavailable
        }
    }
}
