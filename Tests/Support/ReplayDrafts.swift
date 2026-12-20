import Foundation
import XCTest
@testable import Mitten

extension ReplayDraft {
    init(_ flow: TrafficFlow) throws {
        self = try ReplayInput(flow, hasSpool: false).draft
    }
}

extension TrafficFlow {
    var replayUnavailable: String? {
        do { _ = try ReplayInput(self, hasSpool: false); return nil }
        catch { return error.localizedDescription }
    }
}
