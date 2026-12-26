import Darwin
import Foundation

/// Reads an HTTP Archive for offline inspection. The staged spool is adopted only after the
/// entire document has been validated and the session admits the replacement.
final class HARImport {
    static let maximumBytes = 256 * 1024 * 1024

    enum Problem: LocalizedError {
        case invalid(Int, String), version, tooLarge, stringLimit(Int), bodyLimit, base64, changed

        var errorDescription: String? {
            switch self {
            case .invalid(let offset, let reason): "Invalid HAR near byte \(offset + 1). \(reason)"
            case .version: "This archive uses an unsupported HAR version. Export it as HAR 1.2."
            case .tooLarge: "HAR files must be no larger than \(ByteSize.text(HARImport.maximumBytes))."
            case .stringLimit(let limit): "A HAR metadata field exceeds \(limit.formatted()) UTF-8 bytes."
            case .bodyLimit: "A HAR body representation exceeds the per-body storage limit."
            case .base64: "A HAR body contains invalid base64."
            case .changed: "The HAR file changed while it was being read. Try opening it again."
            }
        }
    }

    private struct Representation {
        var text: Range<Int>?
        var encoding: String?
        var mime: String?
    }

    /// Timing notes can precede the creator. Keep only the two flags until the log is read.
    private struct MittenNotes {
        var missingStart: Bool
        var missingDuration: Bool

        init(_ comment: String) {
            var leading = comment[...]
            let start = "Start time unavailable. The Unix epoch is a placeholder."
            let duration = "Duration unavailable."
            func begins(with note: String) -> Bool { leading == note || leading.hasPrefix(note + " ") }
            let hasStart = begins(with: start)
            if hasStart { leading = leading.dropFirst(start.count + 1) }
            missingStart = hasStart
            missingDuration = begins(with: duration)
        }
    }

    private let root: URL
    private let storedLimit: Int
    private var spool: BodySpool?
    private var storedBytes = 0
    private var retention = CaptureFile.Retention()
    private var flows: [TrafficFlow] = []
    private var notes: [MittenNotes?] = []
    private var mittenCreator = false

    private init(root: URL, storedLimit: Int) {
        self.root = root
        self.storedLimit = min(storedLimit, BodySpoolPolicy.current.sessionLimit)
    }

    static func read(from url: URL, spoolRoot: URL = BodySpoolPolicy.root,
                     storedLimit: Int = BodySpoolPolicy.current.sessionLimit,
                     observeRead: ((HARJSON.Pass, Int) -> Void)? = nil) throws -> CaptureFile.Imported {
        try Task.checkCancellation()
        guard url.isFileURL else { throw Problem.invalid(0, "Choose a regular HAR file.") }
        let file: RegularFile
        do { file = try RegularFile.open(url, limit: maximumBytes) }
        catch RegularFile.Failure.unopenable(let error) { throw error }
        catch RegularFile.Failure.tooLarge { throw Problem.tooLarge }
        catch { throw Problem.invalid(0, "Choose a regular HAR file.") }
        defer { file.close() }
        let fd = file.descriptor
        let before = file.info
        let importer = HARImport(root: spoolRoot, storedLimit: storedLimit)
        do {
            var json = HARJSON(descriptor: fd, observeRead: observeRead)
            try json.acceptBOM()
            var foundLog = false
            try json.object(["log"]) { json, _ in
                foundLog = true
                try importer.readLog(&json)
            }
            guard foundLog else { throw json.problem("The document needs a 'log' object.") }
            try json.verifyEnd()
            // The same descriptor serves both cursors. Reject files modified during inspection.
            var after = stat()
            guard fstat(fd, &after) == 0, after.st_size == before.st_size,
                  before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                  before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Problem.changed }
            let capture = try importer.capture()
            return .init(capture: capture, spool: importer.spool, storedBytes: importer.storedBytes, source: .har)
        } catch {
            importer.spool?.discardNow()
            throw error
        }
    }

    private func readLog(_ json: inout HARJSON) throws {
        var hasVersion = false
        var hasEntries = false
        try json.object(["version", "creator", "entries"]) { json, key in
            switch key {
            case "version":
                guard try json.string(limit: 64) == "1.2" else { throw Problem.version }
                hasVersion = true
            case "creator":
                try json.object(["name", "version"]) { json, key in
                    let value = try json.string(limit: CaptureFile.fieldLimit)
                    if key == "name" { mittenCreator = value == "Mitten" }
                }
            case "entries":
                hasEntries = true
                try json.array { json in
                    guard flows.count < CaptureFile.rowLimit else { throw json.problem("An archive can contain at most 5,000 entries.") }
                    try autoreleasepool { try readEntry(&json) }
                }
            default: break
            }
        }
        guard hasVersion, hasEntries else { throw json.problem("The 'log' object needs 'version' and 'entries' fields.") }
    }

    private func readEntry(_ json: inout HARJSON) throws {
        var flow = TrafficFlow(id: UUID().uuidString)
        var start: Double?
        var time: Double?
        var request: MessageSnapshot?
        var response: MessageSnapshot?
        var entryNotes: MittenNotes?
        let previewRoom = CaptureFile.previewLimit - retention.previewBytes
        let fields: Set<String> = ["startedDateTime", "time", "request", "response", "comment", "cache", "timings"]
        try json.object(fields) { json, key in
            switch key {
            case "startedDateTime":
                let value = try json.string(limit: 64)
                guard let date = Self.timestamp(value) else {
                    throw json.problem("'startedDateTime' must be an ISO 8601 timestamp with a time zone.")
                }
                start = date
            case "time":
                guard let value = Double(try json.number()), value.isFinite else {
                    throw json.problem("'time' must be a finite number of milliseconds.")
                }
                time = value
            case "request":
                request = try readMessage(&json, side: .request, flow: &flow, previewRoom: previewRoom - (response?.body?.size ?? 0))
            case "response":
                response = try readMessage(&json, side: .response, flow: &flow, previewRoom: previewRoom - (request?.body?.size ?? 0))
            case "comment":
                entryNotes = MittenNotes(try json.string(limit: CaptureFile.fieldLimit))
            case "cache": try json.object([]) { _, _ in }
            case "timings":
                try json.object(["blocked", "dns", "connect", "send", "wait", "receive", "ssl"]) { json, _ in
                    _ = try json.number()
                }
            default: break
            }
        }
        guard let start, let time, let request, let response else {
            throw json.problem("Each entry needs 'startedDateTime', 'time', 'request' and 'response'.")
        }
        flow.started = start
        if time >= 0 { flow.ended = start + time / 1000 }
        if start != 0 { entryNotes?.missingStart = false }
        if time != 0 { entryNotes?.missingDuration = false }
        flow.request = request
        flow.response = response
        flow.interrupted = flow.status == nil
        // HAR shares the native metadata budget, including the storage for each retained header.
        // Existing native files use their original accounting, with a separate per-message header cap.
        let headerMetadata = [request.headers ?? [], response.headers ?? []].reduce(0) { total, headers in
            headers.reduce(total) { $0 + MemoryLayout<Header>.stride + $1.name.utf8.count + $1.value.utf8.count }
        }
        do { try retention.add(flow, includingBodies: true, headerMetadata: headerMetadata) }
        catch { throw json.problem("Retained HAR metadata exceeds Mitten's capture limits.") }
        flows.append(flow)
        notes.append(entryNotes)
    }

    private func readMessage(_ json: inout HARJSON, side: StoredRecord.Side, flow: inout TrafficFlow,
                             previewRoom: Int) throws -> MessageSnapshot {
        let isRequest = side == .request
        var message = MessageSnapshot(harBody: .absent)
        var body = Representation()
        var hasMethod = false
        var hasURL = false
        var hasStatus = false
        let fields: Set<String> = isRequest
            ? ["method", "url", "headers", "bodySize", "postData", "httpVersion", "headersSize", "cookies", "queryString"]
            : ["status", "statusText", "headers", "bodySize", "content", "httpVersion", "headersSize", "cookies", "redirectURL"]
        try json.object(fields) { json, key in
            switch key {
            case "method":
                let method = try json.string(limit: CaptureFile.fieldLimit)
                if !method.allSatisfy(\.isWhitespace) { flow.method = method }
                hasMethod = true
            case "url":
                let url = try json.string(limit: FrameReader.limit)
                if !url.isEmpty { flow.url = url }
                hasURL = true
            case "status":
                guard let status = Int(try json.number()), status == 0 || (100...999).contains(status) else {
                    throw json.problem("'status' must be 0 or an HTTP status from 100 to 999.")
                }
                flow.status = status == 0 ? nil : status
                hasStatus = true
            case "statusText":
                let reason = try json.string(limit: CaptureFile.fieldLimit)
                if !reason.isEmpty { flow.statusReason = reason }
            case "headers": message.headers = try readHeaders(&json)
            case "bodySize":
                let size = try integer(&json, field: key)
                if size >= 0 { message.harWireBytes = size }
            case "postData", "content": body = try readRepresentation(&json, isRequest: isRequest)
            case "httpVersion", "redirectURL": _ = try json.string(limit: CaptureFile.fieldLimit)
            case "headersSize": _ = try integer(&json, field: key)
            case "cookies", "queryString": try json.array { try $0.object([]) { _, _ in } }
            default: break
            }
        }
        guard isRequest ? hasMethod && hasURL : hasStatus else {
            throw json.problem(isRequest ? "Each request needs 'method' and 'url'." : "Each response needs 'status'.")
        }
        try keep(body, in: &message, document: json, flowID: flow.id, side: side, previewLimit: min(previewRoom, BodyPreview.limit))
        return message
    }

    private func readHeaders(_ json: inout HARJSON) throws -> [Header] {
        var headers: [Header] = []
        var remaining = CaptureFile.headerBytesLimit
        try json.array { json in
            guard headers.count < CaptureFile.headerCountLimit else { throw json.problem("A message can contain at most \(CaptureFile.headerCountLimit) headers.") }
            var name: String?
            var value: String?
            try json.object(["name", "value"]) { json, key in
                let field = try json.string(limit: remaining)
                remaining -= field.utf8.count
                if key == "name" { name = field } else { value = field }
            }
            guard let name, let value else { throw json.problem("Each header needs a 'name' and 'value'.") }
            headers.append(Header(name, value))
        }
        return headers
    }

    private func readRepresentation(_ json: inout HARJSON, isRequest: Bool) throws -> Representation {
        var body = Representation()
        let encoding = isRequest ? "_encoding" : "encoding"
        let fields: Set<String> = isRequest ? ["text", "mimeType", encoding, "params"]
            : ["text", "mimeType", encoding, "size", "compression"]
        try json.object(fields) { json, key in
            switch key {
            case "text": body.text = try json.stringRange()
            case "mimeType": body.mime = try json.string(limit: CaptureFile.fieldLimit)
            case encoding: body.encoding = try json.string(limit: CaptureFile.fieldLimit)
            case "params": try json.array { try $0.object([]) { _, _ in } }
            default: _ = try integer(&json, field: key)
            }
        }
        return body
    }

    private func integer(_ json: inout HARJSON, field: String) throws -> Int64 {
        guard let value = Int64(try json.number()) else { throw json.problem("'\(field)' must be an integer.") }
        return value
    }

    private func keep(_ body: Representation, in message: inout MessageSnapshot, document: HARJSON,
                      flowID: String, side: StoredRecord.Side, previewLimit: Int) throws {
        guard let range = body.text else { return }
        let kind: MessageSnapshot.HARBody
        switch body.encoding {
        case nil: kind = .text
        case "base64": kind = .base64
        default:
            message.harBody = .unsupported
            message.body = .init(kind: .unavailable, mime: body.mime)
            return
        }
        var prefix = Data()
        var bytes = 0
        var writer: BodySpool.IncrementalWriter?
        func append(_ data: Data) throws {
            try Task.checkCancellation()
            guard !data.isEmpty else { return }
            let count = bytes + data.count
            let disk = BodyFormat.diskSize(count)
            guard disk <= BodySpoolPolicy.current.bodyLimit else { throw Problem.bodyLimit }
            guard disk <= storedLimit - storedBytes else { throw CaptureFileError.bodyBudget }
            let storage = try bodySpool()
            guard storage.hasSpaceForReplay(disk - (writer?.diskBytes ?? 0)) else { throw POSIXError(.ENOSPC) }
            if writer == nil { writer = try storage.startWrite(BodySpool.bodyName(flowID: flowID, side: side)) }
            try writer?.append(data)
            prefix.append(data.prefix(previewLimit - prefix.count))
            bytes = count
        }

        // JSON members can arrive in either order. Reread just this validated string from the
        // same descriptor after learning its encoding. No raw or base64 staging file is needed.
        var json = document.bodyCursor(for: range)
        var base64 = Base64()
        try json.readString { data in
            try autoreleasepool {
                if kind == .base64 { try base64.decode(data, to: append) }
                else { try append(data) }
            }
        }
        guard json.offset == range.upperBound else { throw Problem.changed }
        guard base64.remainder.isEmpty else { throw Problem.base64 }
        try Task.checkCancellation()
        guard let writer else {
            message.harBody = .empty
            message.body = .init(kind: .empty, mime: body.mime)
            return
        }
        storedBytes += try writer.finish()
        let stored = StoredBody(bytes: bytes, complete: true)
        message.stored = stored
        message.harBody = kind
        message.body = .init(kind: .binary, mime: body.mime, byteCount: bytes)
        if let request = BodyRequest(flowID: flowID, side: side, message: message),
           case .success(let preview) = BodyLoader.text(prefix, request: request, partial: prefix.count < bytes) {
            // A byte of Latin-1, for example, can take two bytes in the UTF-8 preview budget.
            let text = UTF8Bytes.prefix(preview, limit: previewLimit)
            message.body = .init(kind: .text, text: text, truncated: prefix.count < bytes || text.utf8.count < preview.utf8.count,
                                 mime: body.mime, byteCount: bytes)
        }
    }

    private func bodySpool() throws -> BodySpool {
        if let spool { return spool }
        let created = try BodySpool(root: root, id: UUID().uuidString)
        spool = created
        return created
    }

    private func capture() throws -> CaptureFile {
        if mittenCreator {
            for index in flows.indices {
                var flow = flows[index]
                if flow.url == "about:blank" { flow.url = nil }
                if notes[index]?.missingStart == true {
                    flow.started = nil
                    flow.ended = nil
                }
                if notes[index]?.missingDuration == true { flow.ended = nil }
                flows[index] = flow
            }
        }
        let file = CaptureFile(version: CaptureFile.bodyVersion, title: "HAR", flows: flows,
                               selectedID: flows.first?.id, filter: "", scope: .all, evicted: 0, released: 0)
        try file.validate()
        try Task.checkCancellation()
        return file
    }

    private static func timestamp(_ raw: String) -> Double? {
        // DateFormatter only retains milliseconds. Parse the zone with the whole second
        // and add the fraction separately so close requests keep their relative timing.
        let pattern = #/([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})/#
        guard let parts = raw.wholeMatch(of: pattern),
              let date = wholeTimestamp.date(from: String(parts.1) + parts.3) else { return nil }
        return date.timeIntervalSince1970 + (parts.2.flatMap { Double($0) } ?? 0)
    }

    private static let wholeTimestamp: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .iso8601)
        format.isLenient = false
        format.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        return format
    }()

    private struct Base64 {
        var remainder = Data()
        private var padded = false

        mutating func decode(_ data: Data, to append: (Data) throws -> Void) throws {
            try Task.checkCancellation()
            guard !padded else { throw Problem.base64 }
            remainder.append(data)
            let count = remainder.count / 4 * 4
            guard count > 0 else { return }
            let block = remainder.prefix(count)
            guard let decoded = Data(base64Encoded: block), decoded.base64EncodedData() == block else { throw Problem.base64 }
            padded = block.last == 61
            remainder = Data(remainder.dropFirst(count))
            if padded, !remainder.isEmpty { throw Problem.base64 }
            try append(decoded)
        }
    }
}
