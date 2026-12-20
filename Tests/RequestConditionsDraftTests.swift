import XCTest
@testable import Mitten

final class RequestConditionsDraftTests: XCTestCase {
    func testDraftChangesAreLocalUntilAcceptedAndCanClearAllConditions() throws {
        let original = RuleConditions(mode: .any, items: [
            .init(source: .json, name: "$.operationName", comparison: .equals, value: "ShipOrder"),
            .init(source: .header, name: "Authorization", comparison: .missing, value: nil)
        ])
        var draft = RequestConditionsDraft(original)
        XCTAssertEqual(try draft.validated(allowsJSON: true), original)
        XCTAssertThrowsError(try draft.validated(allowsJSON: false))
        draft.mode = .all
        draft.rows[0].comparison = .exists
        let revised = try XCTUnwrap(draft.validated(allowsJSON: true))
        XCTAssertEqual(revised.mode, .all)
        XCTAssertNil(revised.items[0].value)
        XCTAssertEqual(original.items[0].value, "ShipOrder")
        draft.rows[0].comparison = .equals
        XCTAssertEqual(try draft.validated(allowsJSON: true)?.items[0].value, "ShipOrder")
        draft.rows.removeFirst()
        XCTAssertEqual(try draft.validated(allowsJSON: false)?.countLabel, "1 condition")
        draft.rows.removeAll()
        XCTAssertNil(try draft.validated(allowsJSON: true))
    }

    func testInvalidInputDoesNotSilentlyTurnIntoAnUnconditionalRule() throws {
        var draft = RequestConditionsDraft(nil)
        XCTAssertThrowsError(try draft.validated(allowsJSON: true))
        draft.rows[0].name = "X-Test"
        draft.rows[0].comparison = .contains
        XCTAssertThrowsError(try draft.validated(allowsJSON: true))
        draft.rows[0].comparison = .equals
        XCTAssertEqual(try draft.validated(allowsJSON: true)?.items[0].value, "")
        draft.rows[0].comparison = .greaterThan
        draft.rows[0].value = "private-sentinel"
        XCTAssertThrowsError(try draft.validated(allowsJSON: true)) {
            XCTAssertFalse($0.localizedDescription.contains("private-sentinel"))
        }
    }

    func testExamplesReplaceOneBlankOrAppendWithoutOverwritingOtherEdits() throws {
        var draft = RequestConditionsDraft(nil)
        draft.addExample(.init(source: .query, name: "region", value: "eu"))
        XCTAssertEqual(draft.rows.count, 1)
        let first = draft.rows[0].id
        for i in 1...10 { draft.addExample(.init(source: .header, name: "X-Test-\(i)", comparison: .exists)) }
        XCTAssertEqual(draft.rows.count, RuleConditions.maximumItems)
        XCTAssertEqual(draft.rows[0].id, first)
        let result = try XCTUnwrap(draft.validated(allowsJSON: true))
        XCTAssertEqual(result.items.first?.value, "eu")
        XCTAssertEqual(result.countLabel, "All 8 conditions")
        XCTAssertNil(result.items.last?.value)
        draft.rows.append(.init(source: .query, name: "extra"))
        XCTAssertThrowsError(try draft.validated(allowsJSON: true))
    }
}
