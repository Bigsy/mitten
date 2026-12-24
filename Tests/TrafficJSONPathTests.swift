import Foundation
import XCTest
@testable import Mitten

@MainActor
final class TrafficJSONPathTests: XCTestCase {
    private func value(_ path: String, in text: String) throws -> TrafficHeaderCellValue {
        try XCTUnwrap(TrafficJSONPath(path)).value(in: text)
    }

    func testExactLocationSyntax() throws {
        for path in ["$", "$.data.order.id", "$.data._item1", "$[0]", "$[10].id", "$['a.b']", #"$["é"]"#,
                     #"$["\ud83d\ude80"]"#, #"$[""]"#, #"$["a\"b"]"#, #"$['a\'b']"#] {
            XCTAssertNotNil(TrafficJSONPath(path), path)
        }
        for path in ["", "data.order", " $.id", "$.", "$..id", "$.[0]", "$.1", "$.x-y", "$[*]", "$.*",
                     "$[0:1]", "$[1,2]", "$[-1]", "$[+1]", "$[01]", "$[]", "$[ 0 ]", "$[999999999999999999999999]",
                     "$[id]", "$['unterminated]", #"$["\x20"]"#, #"$["\ud800"]"#, #"$["\udc00"]"#,
                     "$[\"\n\"]", #"$["a"]more"#, "$[?(@.id)]", "$ " ] {
            XCTAssertNil(TrafficJSONPath(path), path.debugDescription)
        }
        XCTAssertNotNil(TrafficJSONPath("$" + String(repeating: "[0]", count: JSONLimits.depth)))
        XCTAssertNil(TrafficJSONPath("$" + String(repeating: "[0]", count: JSONLimits.depth + 1)))
        XCTAssertNotNil(TrafficJSONPath("$." + String(repeating: "a", count: TrafficJSONPath.pathLimit - 2)))
        XCTAssertNil(TrafficJSONPath("$." + String(repeating: "a", count: TrafficJSONPath.pathLimit - 1)))
    }

    func testNestedValuesAndExactDecodedKeys() throws {
        let body = #"{"data":{"order":{"id":"ABC"}},"data.order.id":"literal","values":[0,{"id":42}],"":3,"0":4,"é":5,"e\u0301":6,"a\"b":7,"a'b":8,"🚀":9}"#
        XCTAssertEqual(try value("$.data.order.id", in: body).text, "ABC")
        XCTAssertEqual(try value("$['data.order.id']", in: body).text, "literal")
        XCTAssertEqual(try value("$.values[1].id", in: body).text, "42")
        XCTAssertEqual(try value(#"$[""]"#, in: body).text, "3")
        XCTAssertEqual(try value(#"$["0"]"#, in: body).text, "4")
        XCTAssertEqual(try value(#"$["\u00e9"]"#, in: body).text, "5")
        XCTAssertEqual(try value(#"$["e\u0301"]"#, in: body).text, "6")
        XCTAssertEqual(try value(#"$["a\"b"]"#, in: body).text, "7")
        XCTAssertEqual(try value(#"$['a"b']"#, in: body).text, "7")
        XCTAssertEqual(try value(#"$['a\'b']"#, in: body).text, "8")
        XCTAssertEqual(try value(#"$["\ud83d\ude80"]"#, in: body).text, "9")
        for path in ["$.missing", "$.Data", "$.values[2]", "$.values.id", "$.data[0]", "$.values[0].id", "$[0]"] {
            let missing = try value(path, in: body)
            XCTAssertEqual(missing.text, "—")
            XCTAssertFalse(missing.hasMatch)
        }
    }

    func testSelectionResolvesSharedPrefixesInInputOrder() throws {
        let body = #"{"items":[{"é":1,"e\u0301":2},null],"extra":true}"#
        let locations = [#"$.items[0]["e\u0301"]"#, "$", "$.items[1]", "$.items",
                         #"$.items[0]["\u00e9"]"#, #"$["items"][0]["é"]"#,
                         "$.items[2]", "$.items[0]", "$.items.id"]
        let selection = TrafficJSONPath.Selection(try locations.map { try XCTUnwrap(TrafficJSONPath($0)) })

        let cells = try selection.values(in: body)
        XCTAssertEqual(cells.map(\.text), ["2", "Object", "null", "Array", "1", "1", "—", "Object", "—"])
        XCTAssertEqual(cells.map(\.hasMatch), [true, true, true, true, true, true, false, true, false])
        XCTAssertEqual(cells[4], cells[5])
    }

    func testSelectionReportsWholeDocumentErrorsForEveryPath() throws {
        let selection = TrafficJSONPath.Selection(try ["$.a", "$.b", "$.missing"].map {
            try XCTUnwrap(TrafficJSONPath($0))
        })
        let tooDeep = String(repeating: "[", count: JSONLimits.depth) + "1" + String(repeating: "]", count: JSONLimits.depth)
        let cases = [(#"{"a":1,"b":2} trailing"#, "Invalid JSON"),
                     (#"{"a":1,"b":2,"other":[true,]}"#, "Invalid JSON"),
                     (#"{"a":1,"b":2,"other":{"x":1,"\u0078":2}}"#, "Ambiguous"),
                     ("{\"a\":1,\"b\":2,\"other\":\(tooDeep)}", "Limit"),
                     (#"{"a":1,"b":2}"# + String(repeating: " ", count: BodyPair.byteLimit), "Limit")]
        for (body, expected) in cases {
            let cells = try selection.values(in: body)
            XCTAssertEqual(cells.map(\.text), Array(repeating: expected, count: 3))
            XCTAssertFalse(cells.contains(where: \.hasMatch))
        }
    }

    func testCancelledSelectionThrows() async throws {
        let selection = TrafficJSONPath.Selection(try ["$.a", "$.b"].map {
            try XCTUnwrap(TrafficJSONPath($0))
        })
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try selection.values(in: #"{"a":1,"b":2}"#)
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }
    }

    func testRootScalarsAndContainers() throws {
        for (body, expected) in [("null", "null"), ("true", "true"), ("false", "false"), (#""""#, "Empty"),
                                 (#""a\u0062c""#, "abc"), ("{}", "Object"), ("[]", "Array"),
                                 ("9007199254740993", "9007199254740993"), ("-0.00e+90000", "-0.00e+90000"),
                                 ("\u{feff} 42\r\n", "42")] {
            let cell = try value("$", in: body)
            XCTAssertEqual(cell.text, expected)
            XCTAssertTrue(cell.hasMatch)
            XCTAssertEqual(cell.repeats, 0)
            XCTAssertFalse(cell.partial)
        }
        XCTAssertNotEqual(try value("$", in: "null").spokenValue, try value("$", in: #""null""#).spokenValue)
        XCTAssertNotEqual(try value("$", in: "false").spokenValue, try value("$", in: #""false""#).spokenValue)
        XCTAssertEqual(try value("$[0]", in: #"["x",1]"#).text, "x")
        XCTAssertEqual(try value("$.object", in: #"{"object":{"secret":"value"}}"#).text, "Object")
    }

    func testRejectsMalformedDocumentsAndDuplicatesOutsideTheSelection() throws {
        for body in ["", " ", #"{"id":42} trailing-secret"#, #"{"id":42,"secret":01}"#,
                     #"{"id":42,"secret":[null,]}"#, #"{"id":42,"secret":"\ud800"}"#,
                     #"{"id":42,"secret":1e}"#, #"{"id":42,}"#] {
            let cell = try value("$.id", in: body)
            XCTAssertEqual(cell.text, "Invalid JSON", body)
            XCTAssertFalse(cell.hasMatch)
            XCTAssertFalse(cell.spokenValue.contains("secret"))
        }
        for body in [#"{"id":42,"id":43}"#, #"{"id":42,"\u0069d":43}"#,
                     #"{"id":42,"secret":{"other":1,"other":2}}"#] {
            let cell = try value("$.id", in: body)
            XCTAssertEqual(cell.text, "Ambiguous")
            XCTAssertFalse(cell.hasMatch)
            XCTAssertFalse(cell.spokenValue.contains("secret"))
        }
    }

    func testScalarPreviewAndResourceBounds() throws {
        let prefix = "\n\u{202e}" + String(repeating: "📦", count: 254)
        let cell = try value("$", in: "\"\\n\\u202e" + String(repeating: "📦", count: 254) + "suffix\"")
        XCTAssertEqual(cell.text, FormattedPayload.visibleText(prefix) + "…")
        XCTAssertEqual(cell.spokenValue, "JSON string preview: " + cell.text)
        XCTAssertTrue(cell.hasMatch)
        XCTAssertFalse(cell.partial)

        let digits = String(repeating: "9", count: 300)
        XCTAssertEqual(try value("$.n", in: "{\"other\":\"é\",\"n\":\(digits)}").text, String(digits.prefix(256)) + "…")

        let depth = JSONLimits.depth
        let nested = String(repeating: "[", count: depth) + "1" + String(repeating: "]", count: depth)
        XCTAssertEqual(try value("$" + String(repeating: "[0]", count: depth), in: nested).text, "1")
        XCTAssertEqual(try value("$", in: "[" + nested + "]").text, "Limit")
        let maximum = "1" + String(repeating: " ", count: BodyPair.byteLimit - 1)
        XCTAssertEqual(try value("$", in: maximum).text, "1")
        XCTAssertEqual(try value("$", in: maximum + " ").text, "Limit")
    }
}
