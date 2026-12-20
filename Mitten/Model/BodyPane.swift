import Foundation

/// The selected pane's complete body (`LoadedPane` with the text loader).
typealias BodyPane = LoadedPane<BodyText>

extension LoadedPane where Value == BodyText {
    convenience init() {
        self.init(loader: { try await BodyLoader.loadDetached($0, $1) })
    }

    var text: BodyText? { value }

    /// What a pane reads: nothing unless its Body view is showing and the body is on disk, and nothing when
    /// the preview already holds the whole body. A `stored` record that arrives late changes the answer.
    static func request(flowID: String, side: StoredRecord.Side, message: MessageSnapshot, showingBody: Bool) -> BodyRequest? {
        guard showingBody, let request = BodyRequest(flowID: flowID, side: side, message: message) else { return nil }
        if let body = message.body, body.kind == .text, body.truncated != true { return nil }
        return request
    }
}
