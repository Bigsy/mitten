import Foundation

struct RequestComparison: Equatable {
    private static let queryFieldLimit = 128

    private let original: Side
    private let replay: Side

    @MainActor
    init(before: TrafficFlow, after: TrafficFlow, in store: FlowStore) {
        original = Side(before, spool: store.bodySpool(for: before), availability: store.completeBodies(for: before))
        replay = Side(after, spool: store.bodySpool(for: after), availability: store.completeBodies(for: after))
    }

    struct Field {
        let name: String
        let original: [String]
        let replay: [String]
        let originalComplete: Bool
        let replayComplete: Bool
        let kind: String

        /// Incomplete evidence stays visible when the view hides unchanged fields.
        var differs: Bool { kind != "Unchanged" }

        fileprivate init(_ name: String, _ original: [String], _ replay: [String], complete: (Bool, Bool)) {
            self.name = name
            self.original = original
            self.replay = replay
            (originalComplete, replayComplete) = complete
            if !originalComplete || !replayComplete { kind = "Incomplete" }
            else if original.elementsEqual(replay, by: RequestComparison.sameText) { kind = "Unchanged" }
            else if original.isEmpty { kind = "Added" }
            else if replay.isEmpty { kind = "Removed" }
            else { kind = "Changed" }
        }
    }

    var bodies: BodyPair { BodyPair(original: original.body, replay: replay.body) }

    var method: Field {
        Field("Method", Self.values(original.method), Self.values(replay.method),
              complete: (original.method != nil && !original.methodTruncated, replay.method != nil && !replay.methodTruncated))
    }

    var url: Field {
        Field("URL", Self.values(original.url.map { Target($0).base }), Self.values(replay.url.map { Target($0).base }),
              complete: completeURLs)
    }

    var query: [Field] {
        let before = original.url.flatMap { Target($0).query }
        let after = replay.url.flatMap { Target($0).query }
        guard let beforeFields = Self.queryFields(before), let afterFields = Self.queryFields(after) else {
            return [Field("Raw query", Self.values(before), Self.values(after), complete: completeURLs)]
        }
        return (0..<max(beforeFields.count, afterFields.count)).map { index in
            let a = beforeFields.indices.contains(index) ? [beforeFields[index]] : []
            let b = afterFields.indices.contains(index) ? [afterFields[index]] : []
            return Field("#\(index + 1)", a, b, complete: completeURLs)
        }
    }

    var headers: [Field] {
        let before = Self.headerValues(original.headers)
        let after = Self.headerValues(replay.headers)
        let complete = (original.headers != nil && original.headersTruncated != true,
                        replay.headers != nil && replay.headersTruncated != true)
        return Set(before.keys).union(after.keys).sorted { $0.lexicographicallyPrecedes($1) }.map { name in
            Field(String(decoding: name, as: UTF8.self), before[name] ?? [], after[name] ?? [], complete: complete)
        }
    }

    var notes: [String] {
        var notes: [String] = []
        if original.prepared || replay.prepared {
            notes.append("Requests sent by Mitten show the request prepared for URLSession. Headers and framing can change in transit.")
        }
        if original.method == nil || replay.method == nil { notes.append("A request method is unavailable.") }
        if original.methodTruncated || replay.methodTruncated { notes.append("A request method is truncated.") }
        if original.url == nil || replay.url == nil { notes.append("A request URL is unavailable.") }
        if original.urlTruncated || replay.urlTruncated { notes.append("A request URL is truncated.") }
        if original.headers == nil || replay.headers == nil { notes.append("Request headers are unavailable on at least one side.") }
        if original.headersTruncated == true || replay.headersTruncated == true { notes.append("A request header list is truncated.") }
        return notes
    }

    var bothHeaderListsEmpty: Bool {
        original.headers?.isEmpty == true && replay.headers?.isEmpty == true &&
            original.headersTruncated != true && replay.headersTruncated != true
    }

    private var completeURLs: (Bool, Bool) {
        (original.url != nil && !original.urlTruncated, replay.url != nil && !replay.urlTruncated)
    }

    private static func values(_ value: String?) -> [String] { value.map { [$0] } ?? [] }

    private static func queryFields(_ query: String?) -> [String]? {
        guard let query else { return [] }
        if query.isEmpty { return [""] }
        let fields = query.utf8.split(separator: 0x26, maxSplits: queryFieldLimit, omittingEmptySubsequences: false)
        guard fields.count <= queryFieldLimit else { return nil }
        return fields.map { String(decoding: $0, as: UTF8.self) }
    }

    private static func headerValues(_ headers: [Header]?) -> [[UInt8]: [String]] {
        var values: [[UInt8]: [String]] = [:]
        for header in headers ?? [] {
            // HTTP field names ignore ASCII case. Preserve all other captured bytes, even in malformed names.
            let name = header.name.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 }
            values[name, default: []].append(header.value)
        }
        return values
    }

    static func sameText(_ lhs: String?, _ rhs: String?) -> Bool {
        guard var lhs, var rhs else { return lhs == nil && rhs == nil }
        return lhs.withUTF8 { a in
            rhs.withUTF8 { b in
                a.count == b.count && (a.baseAddress == b.baseAddress || a.elementsEqual(b))
            }
        }
    }

    static func sameHeaders(_ lhs: [Header]?, _ rhs: [Header]?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        guard lhs.count == rhs.count else { return false }
        // Selected rows usually share storage with their snapshots during unrelated deliveries.
        return lhs.withUnsafeBufferPointer { a in
            rhs.withUnsafeBufferPointer { b in
                a.baseAddress == b.baseAddress || a.elementsEqual(b) {
                    sameText($0.name, $1.name) && sameText($0.value, $1.value)
                }
            }
        }
    }

    /// Delimiters are ASCII bytes. The raw URL can contain an encoded delimiter or an invalid fragment.
    private struct Target {
        let raw: String
        let separator: String.Index?
        let fragment: String.Index

        init(_ raw: String) {
            self.raw = raw
            let bytes = raw.utf8
            let fragment = bytes.firstIndex(of: 0x23) ?? bytes.endIndex
            self.fragment = fragment
            separator = bytes[..<fragment].firstIndex(of: 0x3F)
        }

        var base: String {
            guard let separator else { return raw }
            let bytes = raw.utf8
            return String(decoding: bytes[..<separator], as: UTF8.self) + String(decoding: bytes[fragment...], as: UTF8.self)
        }

        var query: String? {
            guard let separator else { return nil }
            let bytes = raw.utf8
            return String(decoding: bytes[bytes.index(after: separator)..<fragment], as: UTF8.self)
        }
    }

    private struct Side: Equatable {
        let id: String
        let method: String?
        let methodTruncated: Bool
        let url: String?
        let urlTruncated: Bool
        let headers: [Header]?
        let headersTruncated: Bool?
        let prepared: Bool
        let body: BodySource

        init(_ flow: TrafficFlow, spool: BodySpool?, availability: CompleteBodies) {
            id = flow.id
            method = flow.method
            methodTruncated = flow.methodTruncated
            url = flow.url
            urlTruncated = flow.urlTruncated
            headers = flow.request.headers
            headersTruncated = flow.request.headersTruncated
            prepared = flow.isLocallySent
            body = BodySource(requestOf: flow, spool: spool, availability: availability)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard sameText(lhs.id, rhs.id), lhs.methodTruncated == rhs.methodTruncated, lhs.urlTruncated == rhs.urlTruncated,
                  lhs.headersTruncated == rhs.headersTruncated, lhs.prepared == rhs.prepared,
                  sameText(lhs.method, rhs.method), sameText(lhs.url, rhs.url), lhs.body == rhs.body else { return false }
            return sameHeaders(lhs.headers, rhs.headers)
        }
    }
}
