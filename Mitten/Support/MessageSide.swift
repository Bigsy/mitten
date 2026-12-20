import Foundation

extension BodySpool {
    /// A body file's name in a spool: the flow ID, a dot and the side.
    static func bodyName(flowID: String, side: StoredRecord.Side) -> String {
        "\(flowID).\(side.rawValue)"
    }
}

extension StoredRecord.Side {
    /// "Request" or "Response".
    var title: String { rawValue.capitalized }
}

extension TrafficFlow {
    /// The request or the response.
    func message(_ side: StoredRecord.Side) -> MessageSnapshot {
        side == .request ? request : response
    }

    /// Forgets both sides' complete-body records and streamed previews.
    mutating func dropBodyEvidence() {
        request.dropBodyEvidence()
        response.dropBodyEvidence()
    }
}

extension MessageSnapshot {
    /// Forgets the complete-body record and the streamed preview. Only a `stored` event describes a complete
    /// body on disk, and only a `preview` event a streamed body's first chunks.
    mutating func dropBodyEvidence() {
        stored = nil
        streamPreview = nil
    }
}
