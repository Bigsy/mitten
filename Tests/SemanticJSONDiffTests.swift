import Foundation
import XCTest
@testable import Mitten

@MainActor
final class SemanticJSONDiffTests: XCTestCase {
    private typealias Change = SemanticJSONDiff.Change

    private func compare(_ original: String, _ replay: String, excluding paths: Set<String> = []) async throws -> SemanticJSONDiff {
        try await BodyPair(original: .retained(original), replay: .retained(replay)).compareJSON(excluding: paths)
    }

    func testFormattingObjectOrderAndStringEscapesAreIgnored() async throws {
        let original = #"{"second":{"x":["\u0061","\/","\ud83d\ude80"],"y":true},"first":null}"#
        let replay = #" { "first" : null, "second" : { "y" : true, "x" : ["a", "/", "🚀"] } } "#
        let result = try await compare(original, replay)
        XCTAssertEqual(result, .changes([]))
    }

    func testArraysCompareByIndexAndDistinguishMissingFromNull() async throws {
        let result = try await compare(#"{"old":null,"items":[1,2,null]}"#, #"{"new":null,"items":[2,1]}"#)
        XCTAssertEqual(result, .changes([
            Change(path: "$.items[0]", original: "1", replay: "2"),
            Change(path: "$.items[1]", original: "2", replay: "1"),
            Change(path: "$.items[2]", original: "null", replay: nil),
            Change(path: "$.new", original: nil, replay: "null"),
            Change(path: "$.old", original: "null", replay: nil),
        ]))
    }

    func testRootAndContainerTypeChangesKeepCompleteValues() async throws {
        let result = try await compare(#"{"z":[],"a":"true"}"#, "true")
        XCTAssertEqual(result, .changes([Change(path: "$", original: #"{"a":"true","z":[]}"#, replay: "true")]))
        let addition = try await compare("{}", #"{"empty":{},"values":[false,null]}"#)
        XCTAssertEqual(addition, .changes([
            Change(path: "$.empty", original: nil, replay: "{}"),
            Change(path: "$.values", original: nil, replay: "[false,null]"),
        ]))
    }

    func testPathsDisambiguateComplexKeysAndDisplayInvisibleCharacters() async throws {
        let result = try await compare(#"{"a.b":0,"a":{"b":0},"":0,"0":0,"a\"\\\u202e":"\u0000\n","items":[0]}"#,
                                       #"{"a.b":1,"a":{"b":1},"":1,"0":1,"a\"\\\u202e":"\\u0000\n","items":[1]}"#)
        XCTAssertEqual(result, .changes([
            Change(path: #"$[""]"#, original: "0", replay: "1"),
            Change(path: #"$["0"]"#, original: "0", replay: "1"),
            Change(path: "$.a.b", original: "0", replay: "1"),
            Change(path: #"$["a\"\\\u202e"]"#, original: #""\u0000\n""#, replay: #""\\u0000\n""#),
            Change(path: #"$["a.b"]"#, original: "0", replay: "1"),
            Change(path: "$.items[0]", original: "0", replay: "1"),
        ]))
    }

    func testDecodedStringsAndKeysUseExactUnicodeScalars() async throws {
        let original = #"{"e\u0301":1,"é":2,"value":"e\u0301"}"#
        let replay = #"{"\u00e9":2,"e\u0301":3,"value":"é"}"#
        let result = try await compare(original, replay)
        XCTAssertEqual(result, .changes([
            Change(path: #"$["e\u0301"]"#, original: "1", replay: "3"),
            Change(path: "$.value", original: #""e\u0301""#, replay: #""\u00e9""#),
        ]))
        let excluded = try await compare(original, replay, excluding: [#"$["e\u0301"]"#, "$.value"])
        XCTAssertEqual(excluded, .changes([]))
    }

    func testExactExclusionsCanHideSubtreesWithoutShiftingArrayIndices() async throws {
        let original = #"{"clock":{"time":1},"clocks":1,"a.b":1,"a":{"b":1},"values":[0,1,2]}"#
        let replay = #"{"clock":{"time":2},"clocks":2,"a.b":2,"a":{"b":2},"values":[10,11,12]}"#
        let result = try await compare(original, replay, excluding: ["$.clock", #"$["a.b"]"#, "$.values[1]"])
        XCTAssertEqual(result, .changes([
            Change(path: "$.a.b", original: "1", replay: "2"),
            Change(path: "$.clocks", original: "1", replay: "2"),
            Change(path: "$.values[0]", original: "0", replay: "10"),
            Change(path: "$.values[2]", original: "2", replay: "12"),
        ]))
        let allExcluded = try await compare(original, replay, excluding: ["$"])
        XCTAssertEqual(allExcluded, .changes([]))
    }

    func testReplacedContainerDisplayHonorsActiveDescendantExclusions() async throws {
        let result = try await compare(#"{"entry":{"items":[1,2],"time":"ignore me"}}"#, #"{"entry":null}"#,
                                       excluding: ["$.entry.time", "$.entry.items[0]"])
        XCTAssertEqual(result, .changes([
            Change(path: "$.entry", original: #"{"items":[<excluded>,2],"time":<excluded>}"#, replay: "null"),
        ]))
    }

    func testNumbersCompareExactlyAcrossDecimalAndExponentSpellings() async throws {
        let result = try await compare("[1.2300e+03,-0e-500000,100e-1000,-12.50,9007199254740993,1e1000000]",
                                       "[1230,0.000,1e-998,-125e-1,9007199254740993.00,10E+0999999]")
        XCTAssertEqual(result, .changes([]))
        let distinct = try await compare("[9007199254740992,1e-99999,1e400,1,-1,1234567890.12345678901]",
                                         #"[9007199254740993,2e-99999,2e400,"1",1,1234567890.12345678902]"#)
        guard case .changes(let changes) = distinct else { return XCTFail("Expected exact numeric changes") }
        XCTAssertEqual(changes.map(\.path), ["$[0]", "$[1]", "$[2]", "$[3]", "$[4]", "$[5]"])
        XCTAssertEqual(changes[0].original, "9007199254740992")
        XCTAssertEqual(changes[0].replay, "9007199254740993")
    }

    func testIdenticalMalformedDocumentsNeverCompareAsEqual() async throws {
        let malformed = ["", " ", "true false", "01", "+1", "1e+", "1.", "-.2", "[null,]", "{\"key\":1,}",
                         #""\ud800""#, #""\udc00""#, #""\ud800\u0061""#, #""\x20""#, "\"\n\"", "[]\u{a0}"]
        for input in malformed {
            let result = try await compare(input, input, excluding: ["$"])
            guard case .unavailable(let original, let replay) = result else {
                XCTFail("Accepted malformed input \(input.debugDescription)")
                continue
            }
            XCTAssertEqual(original, replay)
        }
    }

    func testDuplicateKeysInsideAnExcludedSubtreeAreStillRejected() async throws {
        let result = try await compare(#"{"volatile":{"a":1,"\u0061":2}}"#, "{}", excluding: ["$.volatile"])
        guard case .unavailable(let original, let replay) = result else { return XCTFail("Expected duplicate key error") }
        XCTAssertTrue(original.contains("Duplicate object key"))
        XCTAssertEqual(replay, "Complete JSON")
    }

    func testDepthAndNumericBoundsHaveExplicitReasons() async throws {
        let depth = JSONLimits.depth
        let maximumDepth = String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)
        let atLimit = try await compare(maximumDepth, maximumDepth)
        XCTAssertEqual(atLimit, .changes([]))
        let beyondDepth = try await compare("[" + maximumDepth + "]", "null")
        guard case .unavailable(let tooDeep, "Complete JSON") = beyondDepth else { return XCTFail("Expected depth limit") }
        XCTAssertTrue(tooDeep.contains("nesting"))

        let exponent = try await compare("0e1000001", "0", excluding: ["$"])
        guard case .unavailable(let tooLarge, "Complete JSON") = exponent else { return XCTFail("Expected exponent limit") }
        XCTAssertTrue(tooLarge.contains("exponent"))
        let spelling = try await compare("1" + String(repeating: "0", count: 128), "1e128")
        guard case .unavailable(let tooLong, "Complete JSON") = spelling else { return XCTFail("Expected numeric spelling limit") }
        XCTAssertTrue(tooLong.contains("128"))
    }

    func testRetainedAndPostTranscodingBodyLimits() async throws {
        let atLimit = "0" + String(repeating: " ", count: BodyPair.byteLimit - 1)
        let equal = try await compare(atLimit, "0")
        XCTAssertEqual(equal, .changes([]))
        let larger = try await compare(atLimit + " ", "0")
        XCTAssertEqual(larger, .unavailable(original: BodyPair.sizeMessage, replay: "Complete JSON"))

        let spool = try SpoolFixture(self).spool()
        var latin1 = Data([34])
        latin1.append(Data(repeating: 233, count: BodyPair.byteLimit / 2))
        latin1.append(34)
        let record = try spool.keep(latin1, "latin1-json")
        let request = BodyRequest(flowID: record.flowID, side: .response, stored: record.body,
                                  contentType: "application/json; charset=iso-8859-1")
        let decoded = try await BodyPair(original: .retained("null"), replay: .stored(request, spool)).compareJSON()
        XCTAssertEqual(decoded, .unavailable(original: "Complete JSON", replay: BodyPair.sizeMessage))
        XCTAssertEqual(spool.openCount, 1)
    }

    func testSemanticComparisonUsesVerifiedCompleteDecodedBody() async throws {
        let spool = try SpoolFixture(self).spool()
        // gzip of {"quantity":12} with a zero timestamp.
        let wire = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/6tWKixNzCvJLKlUsjI0qgUAkN6VMg8AAAA="))
        let record = try spool.keep(wire, "coded-json", side: .request, encoding: "gzip")
        let request = BodyRequest(flowID: record.flowID, side: .request, stored: record.body,
                                  contentType: "application/json")
        let pair = BodyPair(original: .stored(request, spool), replay: .retained(#"{"quantity":1.2e1}"#))
        let result = try await pair.compareJSON()
        XCTAssertEqual(result, .changes([]))
        XCTAssertEqual(spool.openCount, 1)

        let unavailable = try await BodyPair(original: .unavailable("Body released"), replay: .retained("")).compareJSON()
        XCTAssertEqual(unavailable, .unavailable(original: "Body released", replay: "Empty body"))
    }

    func testDetailLimitsNeverPublishPartialPathsOrValues() async throws {
        let long = String(repeating: "x", count: 2048)
        let longValue = try await compare("\"\(long)\"", #""short""#)
        guard case .detailLimit(let valueLabel) = longValue else { return XCTFail("Expected value display limit") }
        XCTAssertTrue(valueLabel.contains("path or value"))
        let longPath = try await compare("{\"\(long)\":0}", "{\"\(long)\":1}")
        XCTAssertEqual(longPath, longValue)
        let equal = try await compare("\"\(long)\"", "\"\(long)\"")
        XCTAssertEqual(equal, .changes([]))
        let excluded = try await compare("{\"\(long)\":0}", "{\"\(long)\":1}", excluding: ["$." + long])
        XCTAssertEqual(excluded, .changes([]))

        let zeroes = "[" + Array(repeating: "0", count: 513).joined(separator: ",") + "]"
        let ones = "[" + Array(repeating: "1", count: 513).joined(separator: ",") + "]"
        let rows = try await compare(zeroes, ones)
        guard case .detailLimit(let rowLabel) = rows else { return XCTFail("Expected row limit") }
        XCTAssertTrue(rowLabel.contains("512"))

        let manyA = "[" + Array(repeating: "\"" + String(repeating: "a", count: 700) + "\"", count: 100).joined(separator: ",") + "]"
        let manyB = manyA.replacingOccurrences(of: "a", with: "b")
        let total = try await compare(manyA, manyB)
        guard case .detailLimit(let totalLabel) = total else { return XCTFail("Expected combined display limit") }
        XCTAssertTrue(totalLabel.contains("JSON changes exceed"))
    }

    func testCancellationStopsBeforeOpeningStoredBody() async throws {
        let spool = try SpoolFixture(self).spool()
        let record = try spool.keep(Data("null".utf8), "cancelled-json")
        let request = BodyRequest(flowID: record.flowID, side: .response, stored: record.body,
                                  contentType: "application/json")
        let pair = BodyPair(original: .stored(request, spool), replay: .retained("null"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await pair.compareJSON()
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            XCTAssertEqual(spool.openCount, 0)
        }
    }
}
