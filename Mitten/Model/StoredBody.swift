import Foundation

/// What the engine kept of one complete body, from a `stored` event.
struct StoredBody: Codable, Equatable, Sendable {
    enum Reason: String, Codable, Sendable {
        case bodyLimit, sessionLimit, diskLow, backlog, writeFailed, interrupted, streamUnavailable, unavailable
    }

    var bytes: Int
    var complete: Bool
    var reason: Reason? = nil
    var encoding: String? = nil
    /// Mitten deleted the file to stay within the session limit.
    var released: Bool? = nil
    /// The body's Content-Type as the engine saw it, for its charset when no response event carries it.
    var contentType: String? = nil
    /// Callback bytes from URLSession, which may have transformed the response's origin coding.
    var urlSessionDelivered: Bool? = nil

    var onDisk: Bool { bytes > 0 && released != true }
    /// The file's size: the plaintext and the encryption overhead. The session limit counts this.
    var diskBytes: Int { BodyFormat.diskSize(bytes) }

    func label(limits: BodySpoolPolicy = .current) -> String {
        let size = Self.size(bytes)
        if released == true { return "Complete body released to stay within \(Self.size(limits.sessionLimit))" }
        if complete {
            if urlSessionDelivered == true { return "Complete delivered body kept · \(size)" }
            let coding = encoding.map { $0 == "unrecognized" ? " · unrecognized encoding" : " · \($0)" } ?? ""
            return "Complete body kept · \(size)" + coding
        }
        let kept = bytes > 0 ? "First \(size) kept" : "Complete body not kept"
        switch reason {
        case .bodyLimit: return "\(kept): body larger than \(Self.size(limits.bodyLimit))"
        case .sessionLimit: return "\(kept): capture reached its \(Self.size(limits.sessionLimit)) limit"
        case .diskLow: return "\(kept): disk space is low"
        case .backlog: return "\(kept): too many bodies were being written"
        case .writeFailed: return "\(kept): the body could not be written"
        case .interrupted: return "\(kept): the transfer ended early"
        case .streamUnavailable, nil: return "Complete body not kept: the engine could not follow this stream"
        case .unavailable: return "Complete body unavailable when the capture was saved"
        }
    }

    var deliveryNote: String? {
        guard urlSessionDelivered == true else { return nil }
        return opaqueDelivery
            ? "Bytes delivered by URLSession · content coding undetermined"
            : "Bytes delivered by URLSession"
    }

    var opaqueDelivery: Bool { urlSessionDelivered == true && encoding == "unrecognized" }

    static func size(_ bytes: Int) -> String {
        ByteSize.text(bytes)
    }
}

/// One body record in a `stored` event.
struct StoredRecord: Codable, Equatable, Sendable {
    enum Side: String, Codable, Sendable, CaseIterable { case request, response }

    let flowID: String
    let side: Side
    /// The plaintext length, which consumers see.
    let bytes: Int
    /// The file's size on disk, which the per-body cap and the session limit count.
    let diskBytes: Int
    let complete: Bool
    var reason: StoredBody.Reason? = nil
    var encoding: String? = nil
    var contentType: String? = nil

    var name: String { BodySpool.bodyName(flowID: flowID, side: side) }

    /// The engine writes the format exactly, so its file size follows from the plaintext length.
    var isValid: Bool {
        // Bound the engine's numbers before any arithmetic on them.
        let cap = BodySpoolPolicy.current.bodyLimit
        return BodySpool.isFlowID(flowID) && (0...BodyFormat.plaintextLimit(cap)).contains(bytes)
            && (0...cap).contains(diskBytes) && diskBytes == BodyFormat.diskSize(bytes)
            && complete == (reason == nil) && (!complete || bytes > 0) && (encoding.map(Self.isCodingList) ?? true)
            && (contentType.map { (1...256).contains($0.utf8.count) && $0.utf8.allSatisfy { (32...126).contains($0) } } ?? true)
    }

    /// A Content-Encoding value as the engine reports it: lowercase RFC 9110 tokens separated by
    /// commas, at most 128 characters. The engine sends `unrecognized` for anything else.
    static func isCodingList(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...128).contains(bytes.count) else { return false }
        let token = Set("!#$%&'*+.^_`|~0123456789abcdefghijklmnopqrstuvwxyz-".utf8)
        var previous: UInt8 = 44
        for byte in bytes {
            if byte == 44 {
                guard previous != 44 else { return false }
            } else if byte == 32 || byte == 9 {
                continue
            } else {
                guard token.contains(byte) else { return false }
            }
            previous = byte
        }
        return previous != 44
    }

    var body: StoredBody { StoredBody(bytes: bytes, complete: complete, reason: reason, encoding: encoding, contentType: contentType) }
}

extension StoredRecord {
    /// A record for a file in the current format, as the engine would report it.
    init(flowID: String, side: Side, bytes: Int, complete: Bool, reason: StoredBody.Reason? = nil, encoding: String? = nil) {
        self.init(flowID: flowID, side: side, bytes: bytes, diskBytes: BodyFormat.diskSize(bytes), complete: complete,
                  reason: reason, encoding: encoding)
    }
}

/// Whether the current presentation keeps complete bodies, for the inspector's labels.
enum CompleteBodies: Equatable, Sendable {
    case none, kept, unavailable

    /// What the engine kept of a complete body, or why this capture keeps none.
    func note(for stored: StoredBody?, body: BodyPreview) -> String? {
        if let stored { return stored.label() }
        if self == .unavailable, body.kind != .empty { return "Complete bodies are unavailable for this capture" }
        return nil
    }
}
