import XCTest
@testable import Mitten

/// Mitten/Support/ModalQueue.swift and the window's sheets: one shows at a time, later ones wait their turn.
@MainActor
final class ModalQueueTests: XCTestCase {
    func testOneItemShowsAndLaterOnesWaitInOrder() {
        var queue = ModalQueue<String>()
        XCTAssertTrue(queue.isEmpty)
        queue.present("first")
        queue.present("second")
        queue.present("third")
        XCTAssertEqual(queue.current, "first", "A later item never replaces the one on screen")
        XCTAssertTrue(queue.contains { $0 == "third" })
        queue.dismiss()
        XCTAssertNil(queue.current, "The next item waits until the closing one has finished")
        XCTAssertFalse(queue.isEmpty)
        queue.advance()
        XCTAssertEqual(queue.current, "second")
        queue.advance()
        XCTAssertEqual(queue.current, "second", "Advancing never replaces the item on screen")
        queue.dismiss()
        queue.dismiss()
        queue.advance()
        XCTAssertEqual(queue.current, "third")
        queue.dismiss()
        queue.advance()
        XCTAssertNil(queue.current)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertFalse(queue.contains { _ in true })
    }

    func testAnItemAskedForWhileOneClosesWaitsBehindTheEarlierOnes() {
        var queue = ModalQueue<Int>()
        queue.present(1)
        queue.present(2)
        queue.dismiss()
        queue.present(3)
        XCTAssertNil(queue.current)
        queue.advance()
        XCTAssertEqual(queue.current, 2)
        queue.dismiss()
        queue.advance()
        XCTAssertEqual(queue.current, 3)
    }

    /// SwiftUI tells sheets apart by their ID: each kind of sheet keeps its own, even when the value inside
    /// has the same ID as another kind's.
    func testEveryWindowSheetHasItsOwnIdentity() throws {
        let id = UUID()
        let mockRule = SavedRule(id: id, app: "bundle:com.example.Parcel",
                                 match: .exact(method: "GET", url: "https://parcel.test/"),
                                 action: .mock(reply: .init(status: 200, headers: [], body: "")))
        let details = LocalProjectDetails(id: "project-session", name: "Parcel", proxyHost: "127.0.0.1", port: 9091,
                                          origins: [], file: URL(fileURLWithPath: "/tmp/client.properties"))
        let sheets: [TrafficWindow.WindowSheet] = [
            .certificate(.setup), .certificate(.publicOnly), .certificate(.guidedPicker(id, "session")),
            .project(.details(details)), .project(.setup(window: UUID(), instance: id)),
            .replay(ReplayDraft()), .mock(try SavedMockDraft(rule: mockRule, appTitle: "Parcel")),
            .mapRemote(MapRemoteDraft(app: try XCTUnwrap(mockRule.app), appTitle: "Parcel", port: 8787, match: mockRule.match)),
            .breakpointRule(mockRule), .rules, .customColumn(nil), .customColumn(TrafficCustomColumn(id: id, source: .query, name: "page")), .cliAccess(.manage), .pausedTraffic,
        ]
        XCTAssertEqual(Set(sheets.map(\.id)).count, sheets.count)
        XCTAssertEqual(sheets[2].certificate?.id, id.uuidString)
        XCTAssertEqual(sheets[4].project?.id, id.uuidString)
        XCTAssertNil(sheets[5].certificate)
        XCTAssertNil(sheets[0].project)
    }
}
