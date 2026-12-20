import Foundation
import XCTest
@testable import Mitten

extension FlowStore {
    /// Parks content search when it reaches `id`: `reached` is fulfilled there, and the scan waits
    /// until the returned continuation finishes.
    func pauseContentSearch(at id: String, reached: XCTestExpectation) -> AsyncStream<Void>.Continuation {
        let (wait, release) = AsyncStream<Void>.makeStream()
        contentSearchCheckpointForTesting = { flowID in
            guard flowID == id else { return }
            reached.fulfill()
            for await _ in wait {}
        }
        return release
    }
}

@MainActor
extension XCTestCase {
    func waitForContentSearch(_ store: FlowStore, file: StaticString = #filePath, line: UInt = #line) async {
        await eventually("content search to finish", file: file, line: line) { !store.searchingContent }
    }
}
