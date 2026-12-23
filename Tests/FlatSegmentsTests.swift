import XCTest
@testable import Mitten

@MainActor
final class FlatSegmentsTests: XCTestCase {
    func testArrowKeysMoveToTheNeighbourAndStopAtEitherEnd() {
        let choices = [FlatChoice("Exact URL", 1), FlatChoice("Host", 2), FlatChoice("Pattern", 3)]
        XCTAssertEqual(FlatSegments.neighbour(of: 1, by: 1, in: choices), 2)
        XCTAssertEqual(FlatSegments.neighbour(of: 3, by: -1, in: choices), 2)
        XCTAssertNil(FlatSegments.neighbour(of: 1, by: -1, in: choices))
        XCTAssertNil(FlatSegments.neighbour(of: 3, by: 1, in: choices))
        XCTAssertNil(FlatSegments.neighbour(of: 4, by: 1, in: choices), "a value that is no longer offered")
    }
}
