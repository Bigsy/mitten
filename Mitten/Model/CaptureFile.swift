import CryptoKit
import Darwin
import Foundation

/// Native retained snapshots. Array order is the displayed row order.
struct CaptureFile: Codable, Sendable {
    static let previewVersion = 1
    static let bodyVersion = 2
    // A multiple of both three (base64) and the encrypted spool's chunk size.
    static let bodyChunkSize = 3 * BodyFormat.chunkSize
    // Escaped JSON can expand text sixfold. These bounds cover the retained 312.5 MiB
    // of headers, body/URL budgets, 128 MiB of other metadata, up to 2 KiB of notes per row,
    // and bounded WebSocket previews.
    static let maximumBytes = 4 * 1024 * 1024 * 1024
    static let recordLimit = 8 * 1024 * 1024
    static let metadataLimit = 128 * 1024 * 1024
    static let rowLimit = 5_000
    static let previewLimit = 16 * 1024 * 1024 - 1536 * 1024
    static let urlLimit = 16 * 1024 * 1024
    static let headerCountLimit = MessageLimits.headerCount
    static let headerBytesLimit = MessageLimits.headerBytes
    static let formatName = "com.hedworth.mitten.capture"
    static let filterLimit = 64 * 1024
    static let fieldLimit = 64 * 1024
    var format = Self.formatName
    var version = Self.previewVersion
    var target: TargetLabel?
    /// A capture with no target names what it captured ("All Apps"). Version 1 readers ignore it.
    var title: String? = nil
    var flows: [TrafficFlow]
    var selectedID: String?
    var filter: String
    var scope: TrafficScope
    var evicted: Int
    var released: Int

    func validate(rowLimit: Int = Self.rowLimit, previewLimit: Int = Self.previewLimit,
                  urlLimit: Int = Self.urlLimit,
                  streamPreviewLimit: Int = FlowStore.defaultStreamPreviewLimit) throws {
        guard format == Self.formatName else { throw CaptureFileError.invalid }
        guard version == Self.previewVersion || version == Self.bodyVersion else { throw CaptureFileError.version(version) }
        guard flows.count <= rowLimit, filter.utf8.count <= Self.filterLimit,
              evicted >= 0, released >= 0, valid(target), valid(scope),
              (title?.utf8.count ?? 0) <= 4096 else { throw CaptureFileError.invalid }
        var ids = Set<String>()
        var retention = Retention()
        for flow in flows {
            guard !flow.id.isEmpty, flow.id.utf8.count <= MessageLimits.flowID, ids.insert(flow.id).inserted,
                  valid(flow.origin), flow.appScope.map({ valid($0) && $0.kind == .app }) ?? true,
                  flow.tunnel.map(Self.valid) ?? true,
                  (flow.started?.isFinite ?? true), (flow.ended?.isFinite ?? true),
                  flow.status.map({ (100...999).contains($0) }) ?? true,
                  (flow.url?.utf8.count ?? 0) <= FrameReader.limit,
                  flow.ruleDecisions.map({ $0.isValid && $0.request?.action != .simulation
                      && flow.tunnel == nil && !flow.isLocallySent
                      && flow.replayOf == nil && !flow.importedFromHAR }) ?? true,
                  flow.note.map({ !flow.importedFromHAR && $0.utf8.count <= TrafficFlow.noteByteLimit }) ?? true,
                  flow.webSocket == nil || flow.canAttachWebSocketHistory,
                  [flow.method, flow.statusReason, flow.error].allSatisfy({ ($0?.utf8.count ?? 0) <= Self.fieldLimit })
            else { throw CaptureFileError.invalid }
            for message in [flow.request, flow.response] {
                guard (message.replayUnsupported?.utf8.count ?? 0) <= Self.fieldLimit,
                      message.harWireBytes.map({ message.harBody != nil && $0 >= 0 }) ?? true,
                      message.harBody == nil || (message.stored?.encoding == nil && message.body?.replayUTF8 != true)
                else { throw CaptureFileError.invalid }
                for fields in [message.headers, message.trailers].compactMap({ $0 }) {
                    guard fields.count <= Self.headerCountLimit,
                          fields.reduce(0, { $0 + $1.name.utf8.count + $1.value.utf8.count }) <= Self.headerBytesLimit
                    else { throw CaptureFileError.invalid }
                }
                if let body = message.body {
                    guard Self.valid(body) else { throw CaptureFileError.invalid }
                }
                if version == Self.bodyVersion, let stream = message.streamPreview {
                    guard Self.valid(stream), stream.truncated == true, stream.replayUTF8 == nil, flow.tunnel == nil,
                          [.text, .binary, .unavailable].contains(stream.kind),
                          !flow.isLocallySent, flow.replayOf == nil else { throw CaptureFileError.invalid }
                }
            }
            try retention.add(flow, includingBodies: version == Self.bodyVersion,
                              previewLimit: previewLimit, urlLimit: urlLimit, streamPreviewLimit: streamPreviewLimit)
        }
        guard selectedID.map({ ids.contains($0) }) ?? true else { throw CaptureFileError.invalid }
        let roots = Set(flows.filter { $0.replayOf == nil }.map(\.id))
        for flow in flows {
            if let root = flow.replayOf, !roots.contains(root) || root == flow.id { throw CaptureFileError.invalid }
        }
    }

    /// Shared retained-data accounting, also run incrementally while a file is being read.
    struct Retention {
        private(set) var previewBytes = 0
        private var streamBytes = 0
        private var urlBytes = 0
        private var metadataBytes = 0
        private var webSocketBytes = 0
        private var webSocketMessages = 0

        mutating func add(_ flow: TrafficFlow, includingBodies: Bool, headerMetadata: Int = 0,
                          previewLimit: Int = CaptureFile.previewLimit, urlLimit: Int = CaptureFile.urlLimit,
                          streamPreviewLimit: Int = FlowStore.defaultStreamPreviewLimit) throws {
            previewBytes += (flow.request.body?.size ?? 0) + (flow.response.body?.size ?? 0)
            if includingBodies { streamBytes += flow.streamPreviewSize }
            urlBytes += flow.url?.utf8.count ?? 0
            metadataBytes += CaptureFile.metadataSize(flow, includingBodies: includingBodies) + headerMetadata
            webSocketBytes += flow.webSocket?.payloadBytes ?? 0
            webSocketMessages += flow.webSocket?.messages.count ?? 0
            guard previewBytes <= previewLimit, streamBytes <= streamPreviewLimit,
                  urlBytes <= urlLimit, metadataBytes <= CaptureFile.metadataLimit,
                  webSocketBytes <= WebSocketHistory.sessionByteLimit,
                  webSocketMessages <= WebSocketHistory.sessionMessageLimit else { throw CaptureFileError.invalid }
        }
    }

    private static func valid(_ body: BodyPreview) -> Bool {
        guard body.size <= BodyPreview.limit, (body.kind == .text) == (body.text != nil),
              (body.byteCount ?? 0) >= 0, (body.mime?.utf8.count ?? 0) <= fieldLimit,
              (body.contentType?.utf8.count ?? 0) <= fieldLimit else { return false }
        if body.kind == .empty { return (body.byteCount ?? 0) == 0 }
        if body.kind == .text, body.replayUTF8 == true, body.truncated != true, let count = body.byteCount {
            return count == body.size
        }
        return true
    }

    /// A tunnel row's connection: its key, counters and state, within the frame limits the engine applies.
    private static func valid(_ tunnel: FlowTunnel) -> Bool {
        FlowTunnel.states.contains(tunnel.state) && tunnel.sent >= 0 && tunnel.received >= 0
            && tunnel.key.utf8.count <= 1024 && (tunnel.sni?.utf8.count ?? 0) <= 1024
            && (tunnel.port.map { (0...65535).contains($0) } ?? true)
            && (tunnel.alpn ?? []).count <= 16 && (tunnel.alpn ?? []).allSatisfy { $0.utf8.count <= 256 }
            && [tunnel.destination, tunnel.upstreamLocal, tunnel.upstreamRemote].allSatisfy { ($0?.utf8.count ?? 0) <= 1024 }
    }

    private static func metadataSize(_ flow: TrafficFlow, includingBodies: Bool) -> Int {
        let fields = [flow.id, flow.method, flow.statusReason, flow.error, flow.replayOf,
                      flow.origin?.name, flow.origin?.appIdentity, flow.origin?.path, flow.tunnel?.key, flow.tunnel?.sni,
                      flow.tunnel?.destination, flow.tunnel?.upstreamLocal, flow.tunnel?.upstreamRemote,
                      flow.appScope?.key, flow.appScope?.title,
                      flow.domainScope?.key, flow.domainScope?.title, flow.request.replayUnsupported,
                      flow.response.replayUnsupported]
        let textBytes = fields.reduce(0) { $0 + ($1?.utf8.count ?? 0) }
        let alpnBytes = (flow.tunnel?.alpn ?? []).reduce(0) { $0 + $1.utf8.count }
        let ruleBytes = flow.ruleDecisions?.retainedBytes ?? 0
        let timingBytes = flow.timing?.retainedBytes ?? 0
        return [flow.request, flow.response].reduce(textBytes + alpnBytes + ruleBytes + timingBytes) { total, message in
            var fields = [message.body?.mime, message.body?.contentType]
            if includingBodies {
                fields += [message.streamPreview?.mime, message.streamPreview?.contentType,
                           message.stored?.encoding, message.stored?.contentType]
            }
            return fields.reduce(total) { $0 + ($1?.utf8.count ?? 0) }
        }
    }

    private func valid(_ target: TargetLabel?) -> Bool {
        guard let target else { return true }
        return target.name.utf8.count <= 4096 && (target.appIdentity?.utf8.count ?? 0) <= 16 * 1024
            && (target.path?.utf8.count ?? 0) <= 16 * 1024
    }

    private func valid(_ scope: TrafficScope) -> Bool {
        scope.key.utf8.count <= 16 * 1024 && scope.title.utf8.count <= 4096
            && (scope.kind != .all || (scope.key.isEmpty && scope.title == TrafficScope.all.title))
    }

    /// A manifest line followed by exactly `count` flow lines. A missing final
    /// record/newline is an interrupted write, never a silently partial capture.
    private struct Manifest: Codable {
        var capture: CaptureFile
        let count: Int
    }
    private struct FormatHeader: Decodable {
        struct Capture: Decodable { let format: String; let version: Int }
        let capture: Capture
    }

    /// V2 flow lines declare the body metadata. For each on-disk body, emit its chunks in
    /// flow order, request first, then response. The declared byte count fixes the length
    /// and the position of the final record, which carries the body digest.
    private struct BodyChunk: Codable {
        let flow: Int
        let side: StoredRecord.Side
        let index: Int
        let sha256: String?
        let base64: String

        static let recordLimit = encodedLength(bodyChunkSize) + 192

        static func encodedLength(_ bytes: Int) -> Int { (bytes + 2) / 3 * 4 }
    }

    struct Imported: Sendable {
        enum Source: Sendable { case unspecified, native, har }

        let capture: CaptureFile
        let spool: BodySpool?
        let storedBytes: Int
        /// Parser provenance for this import only; never written to the native format.
        let source: Source

        init(capture: CaptureFile, spool: BodySpool? = nil, storedBytes: Int = 0, source: Source = .unspecified) {
            self.capture = capture
            self.spool = spool
            self.storedBytes = storedBytes
            self.source = source
        }
    }

    struct Snapshot: Sendable {
        let capture: CaptureFile
        var readers: [String: BodySpool.ExportSnapshot] = [:]

        func stage(to url: URL) throws -> StagedFile {
            try capture.stage(to: url) { name in
                guard let reader = try readers[name]?.open(name) else { throw BodyReader.Failure.truncated }
                return reader
            }
        }
    }

    static func read(from url: URL, spoolRoot: URL = BodySpoolPolicy.root,
                     storedLimit: Int = BodySpoolPolicy.current.sessionLimit) throws -> Imported {
        try Task.checkCancellation()
        guard url.isFileURL else { throw CaptureFileError.invalid }
        let file: RegularFile
        do { file = try RegularFile.open(url, limit: maximumBytes) }
        catch RegularFile.Failure.unopenable(let error) { throw error }
        catch RegularFile.Failure.tooLarge { throw CaptureFileError.tooLarge }
        catch { throw CaptureFileError.invalid }
        defer { file.close() }
        var reader = RecordReader(file: file.handle)
        guard let line = try reader.next() else { throw CaptureFileError.invalid }
        let decoder = JSONDecoder()
        let header = try decoder.decode(FormatHeader.self, from: line).capture
        guard header.format == formatName else { throw CaptureFileError.invalid }
        guard header.version == previewVersion || header.version == bodyVersion else {
            throw CaptureFileError.version(header.version)
        }
        let manifest = try decoder.decode(Manifest.self, from: line)
        guard (0...rowLimit).contains(manifest.count), manifest.capture.flows.isEmpty else { throw CaptureFileError.invalid }
        var capture = manifest.capture
        // Validate individual records as they arrive, and cap aggregate retained data
        // incrementally, rather than accumulating a whole malformed document first.
        var retention = Retention()
        for _ in 0..<manifest.count {
            try autoreleasepool {
                guard let line = try reader.next() else { throw CaptureFileError.invalid }
                var flow = try decoder.decode(TrafficFlow.self, from: line)
                flow.webSocket?.end()
                if capture.version == previewVersion { flow.dropBodyEvidence() }
                var single = capture
                single.flows = [flow]
                single.flows[0].replayOf = nil // Complete relationship validation follows below.
                single.selectedID = nil
                try single.validate()
                try retention.add(flow, includingBodies: capture.version == bodyVersion)
                capture.flows.append(flow)
            }
        }
        try capture.validate()
        let storedBytes = try capture.validateBodies(storedLimit: storedLimit)
        let spool = storedBytes > 0 ? try BodySpool(root: spoolRoot, id: UUID().uuidString) : nil
        do {
            if let spool {
                guard spool.hasSpaceForReplay(storedBytes) else { throw POSIXError(.ENOSPC) }
                for (index, flow) in capture.flows.enumerated() {
                    for side in StoredRecord.Side.allCases {
                        guard let body = BodyRequest(flow: flow, side: side) else { continue }
                        let writer = try spool.startWrite(body.name)
                        var digest = SHA256()
                        for (sequence, offset) in stride(from: 0, to: body.stored.bytes, by: bodyChunkSize).enumerated() {
                            // Foundation's file and data bridges can autorelease intermediate buffers.
                            // Drain them per chunk, even when opening on a long-lived worker task.
                            try autoreleasepool {
                                let bytes = min(bodyChunkSize, body.stored.bytes - offset)
                                guard let line = try reader.next(limit: BodyChunk.recordLimit) else { throw CaptureFileError.invalid }
                                let chunk = try decoder.decode(BodyChunk.self, from: line)
                                guard chunk.flow == index, chunk.side == side, chunk.index == sequence,
                                      chunk.base64.utf8.count == BodyChunk.encodedLength(bytes),
                                      let data = Data(base64Encoded: chunk.base64), data.count == bytes,
                                      data.base64EncodedString() == chunk.base64 else { throw CaptureFileError.invalid }
                                digest.update(data: data)
                                let final = offset + bytes == body.stored.bytes ? Data(digest.finalize()).base64EncodedString() : nil
                                guard chunk.sha256 == final else { throw CaptureFileError.invalid }
                                try writer.append(data)
                            }
                        }
                        guard try writer.finish() == body.stored.diskBytes else { throw CaptureFileError.invalid }
                    }
                }
            }
            guard try reader.next() == nil else { throw CaptureFileError.invalid }
            return Imported(capture: capture, spool: spool, storedBytes: storedBytes, source: .native)
        } catch {
            spool?.discardNow()
            throw error
        }
    }

    func write(to url: URL, beforeCommit: () throws -> Void = {},
               bodyReader: (String) throws -> BodyReader = { _ in throw CaptureFileError.invalid }) throws {
        let file = try stage(to: url, bodyReader: bodyReader)
        try beforeCommit()
        try Task.checkCancellation()
        try file.commit()
    }

    private func stage(to url: URL, bodyReader: (String) throws -> BodyReader) throws -> StagedFile {
        try Task.checkCancellation()
        guard url.isFileURL else { throw CaptureFileError.invalid }
        try validate()
        _ = try validateBodies(storedLimit: BodySpoolPolicy.current.sessionLimit)
        return try StagedFile(to: url) { file in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            var total = 0
            func writeRecord<T: Encodable>(_ record: T) throws {
                try Task.checkCancellation()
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
            for var flow in flows {
                flow.webSocket?.end()
                try autoreleasepool { try writeRecord(flow) }
            }
            if version == Self.bodyVersion {
                for (index, flow) in flows.enumerated() {
                    for side in StoredRecord.Side.allCases {
                        guard let body = BodyRequest(flow: flow, side: side) else { continue }
                        try Task.checkCancellation()
                        let reader = try bodyReader(body.name)
                        guard reader.length == body.stored.bytes else { throw BodyReader.Failure.corrupt }
                        var digest = SHA256()
                        for (sequence, offset) in stride(from: 0, to: reader.length, by: Self.bodyChunkSize).enumerated() {
                            try autoreleasepool {
                                try Task.checkCancellation()
                                let end = min(offset + Self.bodyChunkSize, reader.length)
                                let data = try reader.read(offset..<end)
                                digest.update(data: data)
                                let final = end == reader.length ? Data(digest.finalize()).base64EncodedString() : nil
                                try writeRecord(BodyChunk(flow: index, side: side, index: sequence, sha256: final,
                                                          base64: data.base64EncodedString()))
                            }
                        }
                    }
                }
            }
        }
    }

    private func validateBodies(storedLimit: Int) throws -> Int {
        var bytes = 0
        let limit = min(storedLimit, BodySpoolPolicy.current.sessionLimit)
        let bodyLimit = BodyFormat.plaintextLimit(BodySpoolPolicy.current.bodyLimit)
        for flow in flows {
            for body in [flow.request.stored, flow.response.stored].compactMap({ $0 }) {
                guard version == Self.bodyVersion, flow.tunnel == nil,
                      BodySpool.isFlowID(flow.id), (0...bodyLimit).contains(body.bytes),
                      body.complete == (body.reason == nil), body.released != true || body.bytes > 0,
                      body.encoding.map(StoredRecord.isCodingList) ?? true,
                      (body.contentType?.utf8.count ?? 0) <= 32 * 1024 else { throw CaptureFileError.invalid }
                if body.onDisk {
                    guard body.diskBytes <= limit - bytes else { throw CaptureFileError.invalid }
                    bytes += body.diskBytes
                }
            }
        }
        return bytes
    }

    /// Estimate the JSON metadata and the incremental cost of carrying retained wire bytes.
    var estimatedSize: Int {
        flows.reduce(1024 + filter.utf8.count + (title?.utf8.count ?? 0)) { total, flow in
            let messages = [flow.request, flow.response]
            let headers = messages.flatMap { $0.headers ?? [] }.reduce(0) {
                $0 + $1.name.utf8.count + $1.value.utf8.count + 24
            }
            let bodies = messages.reduce(0) { total, message in
                guard version == Self.bodyVersion, let body = message.stored else { return total }
                guard body.onDisk else { return total + 96 }
                let chunks = (body.bytes + Self.bodyChunkSize - 1) / Self.bodyChunkSize
                return total + 96 + BodyChunk.encodedLength(body.bytes) + 80 * chunks + 56
            }
            let stream = version == Self.bodyVersion ? flow.streamPreviewSize : 0
            let metadata = Self.metadataSize(flow, includingBodies: version == Self.bodyVersion)
            let webSocket = flow.webSocket?.estimatedSize ?? 0
            return total + 512 + metadata + (flow.url?.utf8.count ?? 0) + headers + bodies + stream + webSocket
                + (flow.note?.utf8.count ?? 0)
                + (flow.request.body?.size ?? 0) + (flow.response.body?.size ?? 0)
        }
    }

    private struct RecordReader {
        let file: FileHandle
        var buffer = Data()
        var total = 0
        var scanned = 0

        mutating func next(limit: Int = recordLimit) throws -> Data? {
            try Task.checkCancellation()
            while true {
                if let newline = buffer.dropFirst(scanned).firstIndex(of: 10) {
                    guard buffer.distance(from: buffer.startIndex, to: newline) < limit else { throw CaptureFileError.invalid }
                    let line = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    scanned = 0
                    return line
                }
                scanned = buffer.count
                guard buffer.count < limit else { throw CaptureFileError.invalid }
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

enum CaptureFileError: LocalizedError {
    case invalid, tooLarge, version(Int), changed, empty, bodyBudget
    var errorDescription: String? {
        switch self {
        case .empty: "There are no retained requests to save."
        case .invalid: "This is not a valid Mitten capture, or it exceeds the retention limits."
        case .bodyBudget: "There is not enough room to import these bodies. Close the current capture or let pending body operations finish, then try again."
        case .tooLarge: "Mitten captures must be no larger than \(ByteSize.text(CaptureFile.maximumBytes))."
        case .version(let number): "Capture version \(number) is not supported by this version of Mitten."
        case .changed: "The current capture changed. Try the file operation again."
        }
    }
}
