import Foundation
import XCTest
@testable import Mitten

/// Helpers for tests that start a capture with the test as its engine.
@MainActor
extension XCTestCase {
    func write(_ socket: EventSocket, _ text: String) async -> EventSocket.WriteFailure? {
        await withCheckedContinuation { continuation in socket.write(Data(text.utf8)) { continuation.resume(returning: $0) } }
    }

    func ready(_ session: String) -> String {
        WireLine.ready(session, #","spool":2"#)
    }

    func request(_ flow: String, _ session: String, started: Double) -> String {
        #"{"v":1,"type":"request","sessionID":"\#(session)","flowID":"\#(flow)","method":"GET","url":"http://127.0.0.1:8787/\#(flow)","started":\#(started)}"#
    }
}
