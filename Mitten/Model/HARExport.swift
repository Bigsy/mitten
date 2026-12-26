import Foundation

enum HARScope {
    case selection, filtered

    @MainActor
    func snapshot(in store: FlowStore) -> [TrafficFlow] {
        switch self {
        // HAR has no place for a connection without a request: tunnel rows are never offered or counted.
        case .selection: store.selected.flatMap { $0.tunnel == nil ? [$0] : nil } ?? []
        case .filtered:
            store.canExportFilteredRows ? store.visibleRows.compactMap { store.flows[$0.id] }.filter { $0.tunnel == nil } : []
        }
    }
}

/// Encodes one retained row at a time and streams body strings separately from the metadata.
struct HARExport {
    let flows: [TrafficFlow]
    var redacted = true
    private typealias Object = [String: Any]
    private typealias Pair = [String: String]
    private static let mask = "[REDACTED]"

    private struct Message {
        var fields: Object
        let bodyFields: Object?
        let text: String?
        let headerNotes: [String]
    }

    /// The optional source opens a verified reader from the export snapshot. The caller owns
    /// the snapshot for this entire call. Only one body reader is held at a time.
    func write(to url: URL, openBody: ((BodyRequest) throws -> WireSource?)? = nil) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let creator = ["name": "Mitten", "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"]
        try writeCaptureFileAtomically(to: url, beforeCommit: { try Task.checkCancellation() }) { file in
            try file.write(contentsOf: Data(#"{"log":{"version":"1.2","creator":"#.utf8))
            try file.write(contentsOf: JSONSerialization.data(withJSONObject: creator))
            try file.write(contentsOf: Data(#","entries":["#.utf8))
            // HAR has no place for a connection without a request: tunnel rows are left out.
            var first = true
            for flow in flows where flow.tunnel == nil {
                try autoreleasepool {
                    if !first { try file.write(contentsOf: Data([44])) }
                    first = false
                    try writeEntry(for: flow, formatter: formatter, to: file, openBody: openBody)
                }
            }
            try file.write(contentsOf: Data("]}}\n".utf8))
        }
    }

    /// Serialize the metadata as usual, leaving the closing brace for any streamed fields.
    private func writeObject(_ fields: Object, to file: FileHandle, appending: (() throws -> Void)? = nil) throws {
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
        if let appending {
            try file.write(contentsOf: data.dropLast())
            try appending()
            try file.write(contentsOf: Data([125]))
        } else {
            try file.write(contentsOf: data)
        }
    }

    private func writePreview(_ message: Message, bodyKey: String, to file: FileHandle) throws {
        guard let body = message.bodyFields else {
            try writeObject(message.fields, to: file)
            return
        }
        try writeObject(message.fields, to: file) {
            try file.write(contentsOf: Data(",\"\(bodyKey)\":".utf8))
            if let text = message.text {
                try writeObject(body, to: file) {
                    try file.write(contentsOf: Data(#","text":"#.utf8))
                    try HARBodyStringWriter.write(text: text) { try file.write(contentsOf: $0) }
                }
            } else {
                try writeObject(body, to: file)
            }
        }
    }

    /// HAR's additive phases cannot represent overlapping upload, connection setup and response.
    /// Use the inspector's validated spans and keep setup as separate, non-additive measurements.
    private static func timings(for flow: TrafficFlow) -> Object {
        let waterfall = RequestTimingWaterfall(flow)
        let total = waterfall.elapsed ?? 0
        var fields: Object = [:]
        var requestEnd: Double?
        var responseStart: Double?
        for lane in waterfall.lanes {
            guard case .measured(let span, let clipped) = lane.measurement else { continue }
            switch lane.phase {
            case .requestRead: requestEnd = span.upperBound
            case .responseTransfer:
                if span.upperBound == total { responseStart = span.lowerBound }
            case .tcpConnect, .tlsHandshake:
                if !clipped {
                    let key = lane.phase == .tcpConnect ? "_mittenTCPConnect" : "_mittenTLSHandshake"
                    fields[key] = (span.upperBound - span.lowerBound) * 1000
                }
            case .wait: break
            }
        }

        let response = responseStart ?? total
        let send = min(requestEnd ?? 0, response)
        fields["send"] = send * 1000
        fields["wait"] = (response - send) * 1000
        fields["receive"] = (total - response) * 1000
        switch (requestEnd, responseStart) {
        case (nil, nil): fields["comment"] = "Individual phases unavailable. HAR wait holds the elapsed time."
        case (nil, _): fields["comment"] = "Request end unavailable. HAR wait includes the request read."
        case (_, nil): fields["comment"] = "Response timing unavailable. HAR wait includes the response transfer."
        case let (request?, response?) where request > response:
            fields["comment"] = "The response began during upload. Overlap is counted only in receive."
        default: fields["comment"] = "Send measures the request read at the proxy. Setup can overlap send or wait."
        }
        return fields
    }

    /// Format UTC to microseconds without rounding the whole timestamp to milliseconds first.
    private static func timestamp(_ start: Double, formatter: ISO8601DateFormatter) -> String {
        let whole = start.rounded(.down)
        let micros = Int(((start - whole) * 1_000_000).rounded())
        let date = Date(timeIntervalSince1970: whole + (micros == 1_000_000 ? 1 : 0))
        let fraction = micros % 1_000_000
        let suffix = fraction.isMultiple(of: 1000) ? String(format: ".%03dZ", fraction / 1000)
            : String(format: ".%06dZ", fraction)
        return formatter.string(from: date).dropLast() + suffix
    }

    private func writeEntry(for flow: TrafficFlow, formatter: ISO8601DateFormatter, to file: FileHandle,
                            openBody: ((BodyRequest) throws -> WireSource?)?) throws {
        var notes: [String] = []
        let started = flow.started.flatMap { (0..<253402300799).contains($0) ? $0 : nil }
        if started == nil { notes.append("Start time unavailable. The Unix epoch is a placeholder.") }
        let duration = flow.milliseconds
        if duration == nil { notes.append("Duration unavailable.") }
        if flow.method == nil { notes.append("Request method unavailable.") }
        if flow.methodTruncated { notes.append("Request method truncated.") }
        if flow.urlTruncated { notes.append("Request URL truncated.") }
        let address = address(flow.url, truncated: flow.urlTruncated)
        if address.url == "about:blank" { notes.append("Request URL unavailable or omitted.") }
        var request = message(flow.request, isRequest: true)
        request.fields["method"] = flow.method ?? ""
        request.fields["url"] = address.url
        request.fields["queryString"] = address.query

        var response = message(flow.response, isRequest: false, decodedBySession: flow.isLocallySent || flow.replayOf != nil)
        response.fields["status"] = flow.status ?? 0
        // Custom reason phrases and transport errors can contain credential-bearing URLs.
        response.fields["statusText"] = redacted ? "" : flow.statusReason ?? ""
        if flow.error != nil { notes.append(redacted ? "Request failed." : "Request failed: " + (flow.error ?? "")) }
        if flow.interrupted { notes.append("Request interrupted.") }
        if flow.isPending { notes.append("Request pending at export.") }
        let timings = Self.timings(for: flow)
        var entry: Object = ["startedDateTime": Self.timestamp(started ?? 0, formatter: formatter),
                             "time": duration ?? 0, "cache": Object(), "timings": timings]
        if !notes.isEmpty { entry["comment"] = notes.joined(separator: " ") }
        // The app that made the request (capture everything), as HAR custom field.
        if let app = flow.isLocallySent || flow.replayOf != nil ? "Mitten" : flow.appScope?.title ?? flow.origin?.name {
            entry["_mitten"] = ["app": app]
        }
        try writeObject(entry, to: file) {
            try file.write(contentsOf: Data(#","request":"#.utf8))
            try writeMessage(request, in: flow, side: .request, to: file, openBody: openBody)
            try file.write(contentsOf: Data(#","response":"#.utf8))
            try writeMessage(response, in: flow, side: .response, to: file, openBody: openBody)
        }
    }

    private func writeMessage(_ preview: Message, in flow: TrafficFlow, side: StoredRecord.Side, to file: FileHandle,
                              openBody: ((BodyRequest) throws -> WireSource?)?) throws {
        let captured = flow.message(side)
        let bodyKey = side == .request ? "postData" : "content"
        var preview = preview
        func fallback() throws {
            let note = "Complete body unavailable. Using the retained preview when possible."
            preview.fields["comment"] = [preview.fields["comment"] as? String, note].compactMap { $0 }.joined(separator: " ")
            try writePreview(preview, bodyKey: bodyKey, to: file)
        }
        guard !flow.importedFromHAR, let openBody else {
            try writePreview(preview, bodyKey: bodyKey, to: file)
            return
        }
        try Task.checkCancellation()
        guard let stored = captured.stored else {
            if preview.text != nil { try fallback() }
            else { try writePreview(preview, bodyKey: bodyKey, to: file) }
            return
        }
        guard stored.complete, let request = BodyRequest(flow: flow, side: side) else {
            try fallback()
            return
        }

        let wireSize = stored.urlSessionDelivered == true && !identity(captured) ? -1 : stored.bytes
        let type = request.contentType ?? request.mime
        let mime = redacted ? mediaType(type) : type ?? ""
        func omit(_ problem: HARBodyProblem) throws {
            var fields = completeFields(preview, wireSize: wireSize, note: problem.note)
            if side == .response { fields["content"] = ["mimeType": mime, "size": -1] as Object }
            try writeObject(fields, to: file)
        }
        let typeInfo = request.mediaType
        let format = HARCompleteBody.format(for: typeInfo.mime, redacted: redacted)
        if format == .json || format == .form {
            guard HARStructuredType.agrees(in: captured, request: request),
                  format != .form || HARFormRedactor.supports(charset: typeInfo.charset) else {
                try omit(.redaction)
                return
            }
        }
        let source: WireSource?
        do {
            source = try openBody(request)
        } catch BodyLoader.Problem.missing {
            source = nil
        } catch let failure as POSIXError where failure.code == .ENOENT {
            source = nil
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try omit(.read)
            return
        }
        guard let source else {
            try fallback()
            return
        }
        let complete = HARCompleteBody(request: request, source: source, redacted: redacted,
                                       decodedLimit: BodySpoolPolicy.current.bodyLimit)
        let offset = try file.offset()
        func rewind() throws {
            try file.truncate(atOffset: offset)
            try file.seek(toOffset: offset)
        }
        do {
            do {
                try writeComplete(complete, preview: preview, mime: mime, wireSize: wireSize, to: file)
            } catch HARBodyProblem.charset {
                guard let binary = complete.binaryFallback() else { throw HARBodyProblem.charset }
                try rewind()
                try writeComplete(binary, preview: preview, mime: mime, wireSize: wireSize, to: file)
            }
        } catch let problem as HARBodyProblem {
            try rewind()
            try omit(problem)
        }
    }

    private func completeFields(_ preview: Message, wireSize: Int, note: String? = nil) -> Object {
        var fields = preview.fields
        fields["bodySize"] = wireSize
        fields["_mittenReportedBodySize"] = nil
        let comments = preview.headerNotes + (note.map { [$0] } ?? [])
        fields["comment"] = comments.isEmpty ? nil : comments.joined(separator: " ")
        return fields
    }

    /// Following the streamed text, add each object's remaining fields and closing brace.
    private func writeTail(_ fields: Object, to file: FileHandle) throws {
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
        try file.write(contentsOf: Data([44]))
        try file.write(contentsOf: data.dropFirst())
    }

    private func writeComplete(_ body: HARCompleteBody, preview: Message, mime: String, wireSize: Int,
                               to file: FileHandle) throws {
        let format = body.format
        let isResponse = body.request.side == .response
        var fields = completeFields(preview, wireSize: wireSize, note: format == .omitted
                                    ? "Body omitted because its contents could not be reliably redacted." : nil)
        var mime = mime
        if format == .form, HARFormRedactor.retainsLatin1(charset: body.request.mediaType.charset) {
            // The textual HAR body keeps percent escapes such as %E9 in the original form charset.
            mime += "; charset=iso-8859-1"
            fields["headers"] = (fields["headers"] as? [Pair])?.map { field in
                guard field["name"]?.caseInsensitiveCompare("content-type") == .orderedSame else { return field }
                var field = field
                field["value"] = mime
                return field
            }
        }
        var bodyFields: Object = ["mimeType": mime]
        let size: Int
        if format == .omitted {
            size = try body.stream { _ in }
        } else {
            let prefix = isResponse ? #"{"content":{"text":"# : #"{"postData":{"text":"#
            try file.write(contentsOf: Data(prefix.utf8))
            var decoded = 0
            try HARBodyStringWriter.write(encoding: format == .binary ? .base64 : .utf8,
                                          to: { try file.write(contentsOf: $0) }) { append in
                decoded = try body.stream(write: append)
            }
            size = decoded
        }
        if isResponse {
            bodyFields["size"] = size
            if wireSize >= 0, wireSize != size || body.request.stored.encoding != nil {
                bodyFields["compression"] = size - wireSize
            }
        }
        // HAR 1.2 specifies the encoding field for response content. Request post data uses a custom field.
        if format == .binary { bodyFields[isResponse ? "encoding" : "_encoding"] = "base64" }
        if format == .omitted {
            if isResponse { fields["content"] = bodyFields }
            try writeObject(fields, to: file)
        } else {
            try writeTail(bodyFields, to: file)
            try writeTail(fields, to: file)
        }
    }

    private func message(_ message: MessageSnapshot, isRequest: Bool, decodedBySession: Bool = false) -> Message {
        let headers = message.headers ?? []
        let fields = headers.map(header)
        let body = message.harBody == nil ? message.body : nil
        // Match the header selection that BodyRequest uses to read the complete body.
        let contentType = message.headersTruncated == true
            ? BodyRequest.contentType(of: message) : headers.last(named: "content-type")?.value
        let baseType = mediaType(body?.mime ?? contentType)
        let mime = redacted ? baseType : contentType ?? body?.mime ?? ""
        let rendered: (text: String?, note: String?) = message.harBody == nil
            ? bodyText(message, mime: baseType, decodedBySession: decodedBySession)
            : (nil, "Body omitted because this request was imported from HAR. Original wire bytes are unavailable.")
        // The bridge may report Content-Length when no bytes were available.
        // URLSession delivers decoded bytes, whereas the bridge counts the encoded body.
        let count = body?.kind == .unavailable ? -1 : body?.byteCount ?? (body?.kind == .empty ? 0 : -1)
        let identity = identity(message)
        let wireSize: Int64 = message.harBody != nil ? message.harWireBytes ?? -1 : decodedBySession && !identity ? -1 : Int64(count)
        var notes: [String] = []
        if message.headers == nil { notes.append("Headers unavailable.") }
        if message.headersTruncated == true { notes.append("Headers truncated.") }
        let headerNotes = notes
        if let note = rendered.note { notes.append(note) }
        var result: Object = ["headers": fields, "cookies": cookies(headers, isRequest: isRequest),
                              "httpVersion": "", "headersSize": -1, "bodySize": wireSize]
        if body?.kind == .unavailable, let retainedCount = body?.byteCount {
            result["_mittenReportedBodySize"] = retainedCount
            notes.append("Reported size may come from Content-Length.")
        }
        if !notes.isEmpty { result["comment"] = notes.joined(separator: " ") }
        if isRequest {
            return Message(fields: result, bodyFields: rendered.text.map { _ in ["mimeType": mime] },
                           text: rendered.text, headerNotes: headerNotes)
        }
        let decodedSize = decodedBySession || identity || count == 0 ? count : -1
        result["redirectURL"] = fields.first { $0["name"]?.lowercased() == "location" }?["value"] ?? ""
        return Message(fields: result, bodyFields: ["mimeType": mime, "size": decodedSize],
                       text: rendered.text, headerNotes: headerNotes)
    }

    private func identity(_ message: MessageSnapshot) -> Bool {
        guard let headers = message.headers, message.headersTruncated != true else { return false }
        return headers.filter { $0.name.lowercased() == "content-encoding" }
            .allSatisfy { $0.value.lowercased().trimmingCharacters(in: .whitespaces) == "identity" }
    }

    private func mediaType(_ raw: String?) -> String {
        let type = (raw ?? "").components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
        return type.range(of: #"^[a-z0-9!#$&^_.+-]+/[a-z0-9!#$&^_.+-]+$"#, options: .regularExpression) == nil ? "" : type
    }

    private func bodyText(_ message: MessageSnapshot, mime: String, decodedBySession: Bool) -> (text: String?, note: String?) {
        guard let body = message.body else { return (nil, "Body was not retained.") }
        guard body.kind == .text, let text = body.text else { return (nil, body.label) }
        if !redacted { return (text, body.label) }
        if body.truncated == true { return (nil, "Truncated body omitted during redaction.") }
        let omission = "Body omitted because its contents could not be reliably redacted."
        guard let type = HARStructuredType.preview(in: message, mime: mime, decodedBySession: decodedBySession),
              !type.ascii || text.utf8.allSatisfy({ $0 < 128 }) else { return (nil, omission) }
        if mime == "application/json" || mime.hasSuffix("+json"), let json = Self.cleanJSON(text) {
            return (json, nil)
        }
        if mime == "application/x-www-form-urlencoded", let form = Self.cleanForm(text, charset: type.charset) {
            return (form, nil)
        }
        return (nil, omission)
    }

    static func secretField(_ key: String) -> Bool {
        let name = key.lowercased().filter { $0.isLetter || $0.isNumber }
        let indicators = ["password", "passwd", "passphrase", "secret", "token", "credential", "authorization",
                          "apikey", "privatekey", "accesskey", "session", "cookie", "signature", "csrf", "xsrf"]
        let shortNames: Set<String> = ["key", "auth", "bearer", "pwd", "pass", "sid", "code", "otp", "pin", "jwt", "sig"]
        let credentialFields = ["assertion", "clientassertion", "verificationuricomplete", "samlresponse", "samlassertion"]
        let words = key.replacingOccurrences(of: #"([a-z0-9])([A-Z])|([A-Z])([A-Z][a-z])"#,
                                             with: "$1$3 $2$4", options: .regularExpression)
        let tokens = words.lowercased().split { !$0.isLetter && !$0.isNumber }
        return credentialFields.contains(name) || indicators.contains(where: name.contains) ||
            tokens.contains { shortNames.contains(String($0)) }
    }

    /// Replace only value ranges. Re-encoding a JSON object would collapse duplicate
    /// keys and can round large numbers unrelated to the redaction.
    private static func cleanJSON(_ text: String) -> String? {
        let source = text as NSString
        guard let tokens = JSONLexemes.validated(in: text), let first = tokens.first,
              ["{", "["].contains(source.substring(with: first.range)) else { return nil }
        // Foundation also accepts trailing commas. A malformed body is omitted.
        for (left, right) in zip(tokens, tokens.dropFirst())
            where source.character(at: left.range.location) == 44 {
            let next = source.character(at: right.range.location)
            if next == 125 || next == 93 { return nil }
        }
        var output = ""
        var copied = 0
        var index = 0
        let decoder = JSONDecoder()
        while index + 2 < tokens.count {
            let key = source.substring(with: tokens[index].range)
            index += 1
            guard source.substring(with: tokens[index].range) == ":" else { continue }
            guard let name = try? decoder.decode(String.self, from: Data(key.utf8)) else { return nil }
            guard secretField(name) else { continue }
            index += 1
            let start = tokens[index].range.location
            var depth = 0
            repeat {
                guard index < tokens.count else { return nil }
                switch source.substring(with: tokens[index].range) {
                case "{", "[": depth += 1
                case "}", "]": depth -= 1
                default: break
                }
                index += 1
            } while depth > 0
            output += source.substring(with: NSRange(location: copied, length: start - copied))
            output += #""[REDACTED]""#
            copied = NSMaxRange(tokens[index - 1].range)
        }
        return output + source.substring(from: copied)
    }

    private static func cleanForm(_ text: String, charset: String?) -> String? {
        do {
            var form = try HARFormRedactor(charset: charset)
            let redacted = try form.accept(Data(text.utf8))
            try form.finish()
            return String(data: redacted, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func address(_ raw: String?, truncated: Bool, allowRelative: Bool = false) -> (url: String, query: [Pair]) {
        guard let raw, !raw.isEmpty else { return ("about:blank", []) }
        let components = URLComponents(string: raw, encodingInvalidCharacters: false)
        if !redacted {
            let withoutFragment = String(decoding: raw.utf8.prefix { $0 != 0x23 }, as: UTF8.self)
            return (withoutFragment, (components?.queryItems ?? []).map { ["name": $0.name, "value": $0.value ?? ""] })
        }
        guard !truncated, var parts = components else { return ("about:blank", []) }
        if let scheme = parts.scheme {
            guard ["http", "https"].contains(scheme.lowercased()), parts.host?.isEmpty == false else { return ("about:blank", []) }
        } else {
            guard allowRelative else { return ("about:blank", []) }
            // Browsers can interpret an empty authority followed by extra slashes
            // as a new host with user information. Omit ambiguous references.
            if raw.utf8.starts(with: [47, 47]), parts.host?.isEmpty != false { return ("about:blank", []) }
        }
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        // Matrix parameters can carry session credentials (for example, ;jsessionid=…).
        // Drop a parameterized segment's suffix, including percent-encoded delimiters.
        let segments = parts.percentEncodedPath.components(separatedBy: "/")
        parts.percentEncodedPath = segments.map { segment in
            if let separator = segment.range(of: #";|%3b"#, options: [.regularExpression, .caseInsensitive]) {
                return String(segment[..<separator.lowerBound])
            }
            return segment
        }.joined(separator: "/")
        // A bare query segment may itself be a token. Rebuild both representations
        // from the same masked items, without copying an opaque segment as a name.
        let items = parts.queryItems?.map { item in
            let opaque = item.value?.utf8.allSatisfy { $0 == 0x3d } ?? true
            return URLQueryItem(name: opaque ? "redacted" : item.name, value: Self.mask)
        }
        parts.queryItems = items
        guard let url = parts.string,
              !url.utf8.starts(with: [47, 47]) || parts.host?.isEmpty == false else { return ("about:blank", []) }
        return (url, (items ?? []).map { ["name": $0.name, "value": Self.mask] })
    }

    private func header(_ field: Header) -> Pair {
        var value = field.value
        if redacted {
            switch field.name.lowercased() {
            case "location", "referer", "content-location":
                value = address(value, truncated: false, allowRelative: true).url
            case "content-type":
                value = mediaType(value)
            case "content-length":
                value = !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) } ? value : Self.mask
            default:
                value = Self.mask
            }
        }
        return ["name": field.name, "value": value]
    }

    private func cookies(_ headers: [Header], isRequest: Bool) -> [Pair] {
        guard !redacted else { return [] }
        var result: [Pair] = []
        for header in headers where header.name.lowercased() == (isRequest ? "cookie" : "set-cookie") {
            let pieces = header.value.split(separator: ";")
            for piece in pieces.prefix(isRequest ? pieces.count : 1) {
                guard let split = piece.firstIndex(of: "=") else { continue }
                result.append(["name": piece[..<split].trimmingCharacters(in: .whitespaces),
                               "value": String(piece[piece.index(after: split)...]).trimmingCharacters(in: .whitespaces)])
            }
        }
        return result
    }
}

/// Redaction needs a single interpretation of the text encoding. The inspector's media type
/// parser is intentionally tolerant of duplicate parameters and incomplete header snapshots.
private struct HARStructuredType: Equatable {
    let mime: String
    let charset: String?

    private static let token = #"[!#$%&'*+.^_|~0-9A-Za-z-]+"#
    private static let media = try! NSRegularExpression(pattern: #"[ \t]*("# + token + "/" + token + #")[ \t]*"#)
    private static let parameter = try! NSRegularExpression(
        pattern: #";[ \t]*("# + token + #")[ \t]*=[ \t]*(?:"([^"\\\x00-\x1f\x7f]*)"|("# + token + #"))[ \t]*"#
    )

    var ascii: Bool { charset.flatMap(TextCharset.init) == .ascii }

    static func agrees(in message: MessageSnapshot, request: BodyRequest) -> Bool {
        guard let headers = contentTypeHeaders(in: message), headers.count == 1, let contentType = request.contentType,
              let chosen = parse(contentType), chosen.mime == request.mediaType.mime,
              chosen.charset == request.mediaType.charset,
              let declarations = parsedTypes(in: message, headers: headers) else { return false }
        return declarations.allSatisfy { $0 == chosen }
    }

    /// Replay previews are constructed as UTF-8, regardless of their declared charset. Only
    /// UTF-8 and ASCII have the same interpretation as the preview text across capture sources.
    static func preview(in message: MessageSnapshot, mime: String, decodedBySession: Bool) -> Self? {
        guard mime == "application/json" || mime.hasSuffix("+json") || mime == "application/x-www-form-urlencoded",
              let headers = contentTypeHeaders(in: message), !decodedBySession || headers.count == 1,
              let declarations = parsedTypes(in: message, headers: headers) else { return nil }
        let type = declarations.first ?? Self(mime: mime, charset: nil)
        guard type.mime == mime, declarations.allSatisfy({ $0 == type }) else { return nil }
        guard TextCharset(declared: type.charset) != nil else { return nil }
        return type
    }

    private static func contentTypeHeaders(in message: MessageSnapshot) -> [Header]? {
        guard message.headersTruncated != true else { return nil }
        let types = (message.headers ?? []).filter {
            $0.name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("content-type") == .orderedSame
        }
        guard types.count <= 1, types.allSatisfy({ $0.name.caseInsensitiveCompare("content-type") == .orderedSame }) else {
            return nil
        }
        return types
    }

    private static func parsedTypes(in message: MessageSnapshot, headers: [Header]) -> [Self]? {
        let previewDeclaration = message.body?.mime.flatMap { $0.contains(";") ? $0 : nil }
        let retained = [message.stored?.contentType, message.streamPreview?.contentType,
                        message.body?.contentType, previewDeclaration].compactMap { $0 }
        let declarations = headers.map(\.value) + retained
        let parsed = declarations.compactMap(parse)
        return declarations.count == parsed.count ? parsed : nil
    }

    private static func parse(_ type: String) -> Self? {
        let source = type as NSString
        let length = source.length
        guard let mime = media.firstMatch(in: type, options: .anchored, range: NSRange(location: 0, length: length)) else {
            return nil
        }
        var offset = NSMaxRange(mime.range)
        var charset: String?
        while offset < length {
            guard let field = parameter.firstMatch(in: type, options: .anchored,
                                                   range: NSRange(location: offset, length: length - offset)) else { return nil }
            let name = source.substring(with: field.range(at: 1)).lowercased()
            guard !name.hasPrefix("charset*") else { return nil }
            if name == "charset" {
                guard charset == nil else { return nil }
                let quoted = field.range(at: 2)
                let value = source.substring(with: quoted.location == NSNotFound ? field.range(at: 3) : quoted)
                guard !value.isEmpty, value == value.trimmingCharacters(in: .whitespaces) else { return nil }
                charset = value.lowercased()
            }
            offset = NSMaxRange(field.range)
        }
        return Self(mime: source.substring(with: mime.range(at: 1)).lowercased(), charset: charset)
    }
}

/// Encodes a body as a JSON string without constructing its escaped or base64 representation in memory.
enum HARBodyStringWriter {
    enum Encoding { case utf8, base64 }

    static let chunkSize = 64 * 1024
    private static let hex = Array("0123456789abcdef".utf8)
    private static let quote = Data([34])

    static func write(text: String, to output: @escaping (Data) throws -> Void) throws {
        let utf8 = text.utf8
        try write(encoding: .utf8, to: output) { append in
            var start = utf8.startIndex
            while start < utf8.endIndex {
                let end = utf8.index(start, offsetBy: chunkSize, limitedBy: utf8.endIndex) ?? utf8.endIndex
                try append(Data(utf8[start..<end]))
                start = end
            }
        }
    }

    /// The UTF-8 source supplies validated text, already redacted if required. A chunk can end
    /// inside a scalar: JSON only escapes ASCII bytes and a UTF-8 continuation byte is never ASCII.
    static func write(encoding: Encoding, to output: @escaping (Data) throws -> Void,
                      read: (_ append: (Data) throws -> Void) throws -> Void) throws {
        var carry = Data()
        try output(quote)
        try read { bytes in
            var start = bytes.startIndex
            while start < bytes.endIndex {
                let end = start + min(chunkSize, bytes.endIndex - start)
                try autoreleasepool {
                    let chunk = bytes[start..<end]
                    switch encoding {
                    case .utf8:
                        try output(escaped(chunk))
                    case .base64:
                        // Only the last group of a base64 string may contain padding.
                        var buffer = carry
                        buffer.append(chunk)
                        let remaining = buffer.count % 3
                        if buffer.count > remaining {
                            try output(buffer.dropLast(remaining).base64EncodedData())
                        }
                        carry = Data(buffer.suffix(remaining))
                    }
                }
                start = end
            }
        }
        if !carry.isEmpty { try output(carry.base64EncodedData()) }
        try output(quote)
    }

    private static func escaped(_ bytes: Data) -> Data {
        bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let input = raw.bindMemory(to: UInt8.self)
            var result = Data()
            var start = 0
            for (index, byte) in input.enumerated() {
                guard byte < 32 || byte == 34 || byte == 92 else { continue }
                if index > start { result.append(input.baseAddress! + start, count: index - start) }
                switch byte {
                case 8: result.append(contentsOf: [92, 98])    // \b
                case 9: result.append(contentsOf: [92, 116])   // \t
                case 10: result.append(contentsOf: [92, 110])  // \n
                case 12: result.append(contentsOf: [92, 102])  // \f
                case 13: result.append(contentsOf: [92, 114])  // \r
                case 34, 92: result.append(contentsOf: [92, byte])
                default: result.append(contentsOf: [92, 117, 48, 48, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
                }
                start = index + 1
            }
            guard start > 0 else { return bytes }
            if start < input.count { result.append(input.baseAddress! + start, count: input.count - start) }
            return result
        }
    }
}
