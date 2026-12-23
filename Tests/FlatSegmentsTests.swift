import XCTest
@testable import Mitten

@MainActor
final class FlatSegmentsTests: XCTestCase {
    func testArrowKeysMoveTheSelectionAndStopAtEitherEnd() {
        let choices = [FlatChoice("Exact URL", 1), FlatChoice("Host", 2), FlatChoice("Pattern", 3)]
        func target(_ selection: Int, focused: Int? = nil, _ step: Int) -> Int? {
            FlatSegments.arrowTarget(from: selection, focused: focused ?? selection, by: step, in: choices)
        }
        XCTAssertEqual(target(1, 1), 2)
        XCTAssertEqual(target(3, -1), 2)
        XCTAssertNil(target(1, -1))
        XCTAssertNil(target(3, 1))
        // Tab reached the last segment while the first is selected.
        XCTAssertEqual(target(1, focused: 3, 1), 2)
        XCTAssertNil(target(1, focused: 3, -1))
    }

    func testArrowKeysSelectTheFocusedSegmentWhenNothingIsSelected() {
        let choices = [FlatChoice<Int?>("curl", 1), FlatChoice<Int?>("Node.js", 2)]
        XCTAssertEqual(FlatSegments.arrowTarget(from: nil, focused: 2, by: -1, in: choices), 2)
    }
}
