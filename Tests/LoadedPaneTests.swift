import XCTest
@testable import Mitten

/// Mitten/Support/LoadedPane.swift: one load at a time, stale results dropped.
@MainActor
final class LoadedPaneTests: XCTestCase {
    private struct Failure: LocalizedError { var errorDescription: String? { "It broke" } }

    private func spool() throws -> BodySpool {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try BodySpool(root: root, id: UUID().uuidString)
    }

    private func request(_ flowID: String) -> BodyRequest {
        BodyRequest(flowID: flowID, side: .response, stored: StoredBody(bytes: 1, complete: true))
    }

    func testALoadEndsLoadedAndTheSameRequestKeepsIt() async throws {
        let spool = try spool()
        let pane = LoadedPane<String> { request, _ in request.flowID.uppercased() }
        pane.show(request("a"), in: spool)
        XCTAssertEqual(pane.state, .loading)
        await pane.settle()
        XCTAssertEqual(pane.state, .loaded("A"))
        XCTAssertEqual(pane.value, "A")
        let revision = pane.revision
        pane.show(request("a"), in: spool)
        XCTAssertEqual(pane.revision, revision)
        XCTAssertTrue(pane.isShowing(request("a"), in: spool.id))
    }

    func testAFailureShowsItsDescriptionAndNothingShowsIdle() async throws {
        let spool = try spool()
        let pane = LoadedPane<String> { _, _ in throw Failure() }
        pane.show(request("a"), in: spool)
        await pane.settle()
        XCTAssertEqual(pane.state, .failed("It broke"))
        pane.show(request("a"), in: nil)
        XCTAssertEqual(pane.state, .idle)
        XCTAssertNil(pane.request)
    }

    func testAStaleResultIsDropped() async throws {
        let spool = try spool()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let pane = LoadedPane<String> { request, _ in
            if request.flowID == "slow" { for await _ in stream { break } }
            return request.flowID
        }
        pane.show(request("slow"), in: spool)
        pane.show(request("fast"), in: spool)
        await pane.settle()
        XCTAssertEqual(pane.state, .loaded("fast"))
        continuation.yield()
        continuation.finish()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(pane.state, .loaded("fast"))
    }
}
