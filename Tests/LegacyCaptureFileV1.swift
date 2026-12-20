import Darwin
import Foundation
@testable import Mitten

// A frozen copy of the version 1 capture reader as it is on main before capture everything (c728269):
// CaptureFile, TrafficFlow, TargetLabel, TrafficScope and the message types they use, renamed. Saved
// captures stay version 1, so files written with tunnel rows, a nil target and the default scope must
// decode and validate here. The only change
// from main: MessageSnapshot drops its `stored` reference, which capture files never contain.

struct LegacyHeader: Codable, Equatable, Sendable {
    let name: String
    let value: String

    init(from decoder: Decoder) throws {
        var pair = try decoder.unkeyedContainer()
        name = try pair.decode(String.self)
        value = try pair.decode(String.self)
        guard pair.isAtEnd else {
            throw DecodingError.dataCorruptedError(in: pair, debugDescription: "Expected a header pair")
        }
    }

    func encode(to encoder: Encoder) throws {
        var pair = encoder.unkeyedContainer()
        try pair.encode(name)
        try pair.encode(value)
    }
}

struct LegacyBodyPreview: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case text, empty, binary, unavailable, released
    }

    static let limit = 64 * 1024

    var kind: Kind
    var text: String? = nil
    var truncated: Bool? = nil
    var mime: String? = nil
    var byteCount: Int? = nil
    // Explicit engine attestation: complete text whose UTF-8 bytes equal the wire body.
    var replayUTF8: Bool? = nil

    var size: Int { text?.utf8.count ?? 0 }
}

struct LegacyMessageSnapshot: Codable, Equatable, Sendable {
    var headers: [LegacyHeader]? = nil
    var body: LegacyBodyPreview? = nil
    var headersTruncated: Bool? = nil
    var replayUnsupported: String? = nil
}

struct LegacyTargetLabel: Codable, Equatable, Sendable {
    let name: String
    let pid: Int32
    var appIdentity: String? = nil
}

struct LegacyTrafficFlow: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var method: String?
    var mockRoute: UUID?
    var mocked: Bool?
    var methodTruncated = false
    var url: String?
    var urlTruncated = false
    var started: Double?
    var ended: Double?
    var status: Int?
    var statusReason: String?
    var error: String?
    var interrupted = false
    var request = LegacyMessageSnapshot()
    var response = LegacyMessageSnapshot()
    var origin: LegacyTargetLabel?
    var isLocallySent = false
    var replayOf: String?
    var appScope: LegacyTrafficScope?
    var domainScope: LegacyTrafficScope?
}

// Version-1 captures written before request composition omitted this flag.
// Keep the memberwise initializer and synthesized encoder for the complete snapshot.
extension LegacyTrafficFlow {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id),
                  method: try values.decodeIfPresent(String.self, forKey: .method),
                  mockRoute: try values.decodeIfPresent(UUID.self, forKey: .mockRoute),
                  mocked: try values.decodeIfPresent(Bool.self, forKey: .mocked),
                  methodTruncated: try values.decode(Bool.self, forKey: .methodTruncated),
                  url: try values.decodeIfPresent(String.self, forKey: .url),
                  urlTruncated: try values.decode(Bool.self, forKey: .urlTruncated),
                  started: try values.decodeIfPresent(Double.self, forKey: .started),
                  ended: try values.decodeIfPresent(Double.self, forKey: .ended),
                  status: try values.decodeIfPresent(Int.self, forKey: .status),
                  statusReason: try values.decodeIfPresent(String.self, forKey: .statusReason),
                  error: try values.decodeIfPresent(String.self, forKey: .error),
                  interrupted: try values.decode(Bool.self, forKey: .interrupted),
                  request: try values.decode(LegacyMessageSnapshot.self, forKey: .request),
                  response: try values.decode(LegacyMessageSnapshot.self, forKey: .response),
                  origin: try values.decodeIfPresent(LegacyTargetLabel.self, forKey: .origin),
                  isLocallySent: try values.decodeIfPresent(Bool.self, forKey: .isLocallySent) ?? false,
                  replayOf: try values.decodeIfPresent(String.self, forKey: .replayOf),
                  appScope: try values.decodeIfPresent(LegacyTrafficScope.self, forKey: .appScope),
                  domainScope: try values.decodeIfPresent(LegacyTrafficScope.self, forKey: .domainScope))
    }
}

struct LegacyTrafficScope: Codable, Equatable, Sendable {
    enum Kind: String, Codable { case all, app, domain }
    let kind: Kind
    let key: String
    let title: String

    static let all = Self(kind: .all, key: "", title: "All Traffic")
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.kind == rhs.kind && lhs.key == rhs.key }

    static func app(_ target: LegacyTargetLabel) -> Self {
        Self(kind: .app, key: target.appIdentity ?? "process:\(target.pid):\(target.name)", title: target.name)
    }

    static func domain(_ url: String?) -> Self? {
        guard let url, let host = URLComponents(string: url)?.host, !host.isEmpty else { return nil }
        // Ports belong to requests, not domains. A DNS trailing dot is equivalent.
        var key = host.lowercased()
        if key.hasSuffix(".") { key.removeLast() }
        guard !key.isEmpty else { return nil }
        return Self(kind: .domain, key: key, title: key)
    }

    func matches(_ flow: LegacyTrafficFlow) -> Bool {
        switch kind {
        case .all: true
        case .app: flow.appScope == self
        case .domain: flow.domainScope == self
        }
    }
}

struct LegacyCaptureFileV1: Codable, Sendable {
    static let version = 1
    // Escaped JSON can expand text sixfold. These bounds cover the retained 312.5 MiB
    // of headers plus body/URL budgets and 128 MiB of other metadata.
    static let maximumBytes = 4 * 1024 * 1024 * 1024
    static let recordLimit = 8 * 1024 * 1024
    static let metadataLimit = 128 * 1024 * 1024
    var format = "com.hedworth.mitten.capture"
    var version = Self.version
    var target: LegacyTargetLabel?
    var flows: [LegacyTrafficFlow]
    var selectedID: String?
    var filter: String
    var scope: LegacyTrafficScope
    var evicted: Int
    var released: Int

    func validate(rowLimit: Int = 5_000, previewLimit: Int = 16 * 1024 * 1024 - 1536 * 1024,
                  urlLimit: Int = 16 * 1024 * 1024) throws {
        guard format == "com.hedworth.mitten.capture" else { throw CaptureFileError.invalid }
        guard version == Self.version else { throw CaptureFileError.version(version) }
        guard flows.count <= rowLimit, filter.utf8.count <= 64 * 1024,
              evicted >= 0, released >= 0, valid(target), valid(scope) else { throw CaptureFileError.invalid }
        var ids = Set<String>()
        var bodyBytes = 0
        var urlBytes = 0
        var metadataBytes = 0
        for flow in flows {
            guard !flow.id.isEmpty, flow.id.utf8.count <= 256, ids.insert(flow.id).inserted,
                  valid(flow.origin), flow.appScope.map({ valid($0) && $0.kind == .app }) ?? true,
                  (flow.started?.isFinite ?? true), (flow.ended?.isFinite ?? true),
                  flow.status.map({ (100...999).contains($0) }) ?? true,
                  (flow.url?.utf8.count ?? 0) <= (512 * 1024),
                  [flow.method, flow.statusReason, flow.error].allSatisfy({ ($0?.utf8.count ?? 0) <= 64 * 1024 })
            else { throw CaptureFileError.invalid }
            metadataBytes += Self.metadataSize(flow)
            for message in [flow.request, flow.response] {
                guard (message.replayUnsupported?.utf8.count ?? 0) <= 64 * 1024 else { throw CaptureFileError.invalid }
                if let headers = message.headers {
                    guard headers.count <= 128,
                          headers.reduce(0, { $0 + $1.name.utf8.count + $1.value.utf8.count }) <= 32 * 1024
                    else { throw CaptureFileError.invalid }
                }
                if let body = message.body {
                    guard body.size <= LegacyBodyPreview.limit, (body.kind == .text) == (body.text != nil),
                          (body.byteCount ?? 0) >= 0, (body.mime?.utf8.count ?? 0) <= 64 * 1024
                    else { throw CaptureFileError.invalid }
                    if body.kind == .empty, (body.byteCount ?? 0) != 0 { throw CaptureFileError.invalid }
                    if body.kind == .text, body.replayUTF8 == true, body.truncated != true,
                       let count = body.byteCount, count != body.size { throw CaptureFileError.invalid }
                    bodyBytes += body.size
                }
            }
            urlBytes += flow.url?.utf8.count ?? 0
        }
        guard bodyBytes <= previewLimit, urlBytes <= urlLimit, metadataBytes <= Self.metadataLimit,
              selectedID.map({ ids.contains($0) }) ?? true else { throw CaptureFileError.invalid }
        let roots = Set(flows.filter { $0.replayOf == nil }.map(\.id))
        for flow in flows {
            if let root = flow.replayOf, !roots.contains(root) || root == flow.id { throw CaptureFileError.invalid }
        }
    }

    private static func metadataSize(_ flow: LegacyTrafficFlow) -> Int {
        let fields = [flow.id, flow.method, flow.statusReason, flow.error, flow.replayOf,
                      flow.origin?.name, flow.origin?.appIdentity, flow.appScope?.key, flow.appScope?.title,
                      flow.domainScope?.key, flow.domainScope?.title, flow.request.replayUnsupported,
                      flow.response.replayUnsupported, flow.request.body?.mime, flow.response.body?.mime]
        return fields.compactMap { $0 }.reduce(0) { $0 + $1.utf8.count }
    }

    private func valid(_ target: LegacyTargetLabel?) -> Bool {
        guard let target else { return true }
        return target.name.utf8.count <= 4096 && (target.appIdentity?.utf8.count ?? 0) <= 16 * 1024
    }

    private func valid(_ scope: LegacyTrafficScope) -> Bool {
        scope.key.utf8.count <= 16 * 1024 && scope.title.utf8.count <= 4096
            && (scope.kind != .all || (scope.key.isEmpty && scope.title == LegacyTrafficScope.all.title))
    }

    /// A manifest line followed by exactly `count` flow lines. A missing final
    /// record/newline is an interrupted write, never a silently partial capture.
    private struct Manifest: Codable {
        var capture: LegacyCaptureFileV1
        let count: Int
    }
    private struct FormatHeader: Decodable {
        struct Capture: Decodable { let format: String; let version: Int }
        let capture: Capture
    }

    static func read(from url: URL) throws -> Self {
        guard url.isFileURL else { throw CaptureFileError.invalid }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CaptureFileError.invalid }
        guard info.st_size <= maximumBytes else { throw CaptureFileError.tooLarge }
        var reader = RecordReader(file: file)
        guard let line = try reader.next() else { throw CaptureFileError.invalid }
        let decoder = JSONDecoder()
        let header = try decoder.decode(FormatHeader.self, from: line).capture
        guard header.format == "com.hedworth.mitten.capture" else { throw CaptureFileError.invalid }
        guard header.version == version else { throw CaptureFileError.version(header.version) }
        let manifest = try decoder.decode(Manifest.self, from: line)
        guard (0...5_000).contains(manifest.count), manifest.capture.flows.isEmpty else { throw CaptureFileError.invalid }
        var capture = manifest.capture
        // Validate individual records as they arrive, and cap aggregate retained data
        // incrementally, rather than accumulating a whole malformed document first.
        var bodyBytes = 0
        var urlBytes = 0
        var metadataBytes = 0
        for _ in 0..<manifest.count {
            guard let line = try reader.next() else { throw CaptureFileError.invalid }
            let flow = try decoder.decode(LegacyTrafficFlow.self, from: line)
            var single = capture
            single.flows = [flow]
            single.flows[0].replayOf = nil // Complete relationship validation follows below.
            single.selectedID = nil
            try single.validate()
            bodyBytes += (flow.request.body?.size ?? 0) + (flow.response.body?.size ?? 0)
            urlBytes += flow.url?.utf8.count ?? 0
            metadataBytes += metadataSize(flow)
            guard bodyBytes <= 16 * 1024 * 1024 - 1536 * 1024, urlBytes <= 16 * 1024 * 1024,
                  metadataBytes <= metadataLimit else { throw CaptureFileError.invalid }
            capture.flows.append(flow)
        }
        guard try reader.next() == nil else { throw CaptureFileError.invalid }
        try capture.validate()
        return capture
    }

    func write(to url: URL, beforeCommit: () throws -> Void = {}) throws {
        guard url.isFileURL else { throw CaptureFileError.invalid }
        try validate()
        try writeCaptureFileAtomically(to: url, beforeCommit: beforeCommit) { file in
            let encoder = JSONEncoder()
            var total = 0
            func writeRecord<T: Encodable>(_ record: T) throws {
                var bytes = try encoder.encode(record)
                guard bytes.count < Self.recordLimit else { throw CaptureFileError.invalid }
                bytes.append(10)
                total += bytes.count
                guard total <= Self.maximumBytes else { throw CaptureFileError.tooLarge }
                try file.write(contentsOf: bytes)
            }
            var metadata = self
            metadata.flows = []
            try writeRecord(Manifest(capture: metadata, count: flows.count))
            for flow in flows { try writeRecord(flow) }
        }
    }

    private struct RecordReader {
        let file: FileHandle
        var buffer = Data()
        var total = 0
        var scanned = 0

        mutating func next() throws -> Data? {
            while true {
                if let newline = buffer.dropFirst(scanned).firstIndex(of: 10) {
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    scanned = 0
                    guard line.count < recordLimit else { throw CaptureFileError.invalid }
                    return line
                }
                scanned = buffer.count
                guard buffer.count < recordLimit else { throw CaptureFileError.invalid }
                let bytes = try file.read(upToCount: 64 * 1024) ?? Data()
                if bytes.isEmpty {
                    guard buffer.isEmpty else { throw CaptureFileError.invalid }
                    return nil
                }
                total += bytes.count
                guard total <= maximumBytes else { throw CaptureFileError.tooLarge }
                buffer.append(bytes)
            }
        }
    }

}
