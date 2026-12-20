import AppKit
import SwiftUI
import XCTest
@testable import Mitten

/// The formatter before complete bodies slice 3, kept to check that the byte-level formatter lays JSON out
/// exactly as it did: regular-expression lexemes validated by JSONSerialization, given up past 128 KiB.
private enum LegacyFormatter {
    static func format(_ text: String, truncated: Bool = false, raw: Bool = false) -> FormattedPayload {
        guard !raw, !truncated, let matches = JSONLexemes.validated(in: text),
              let pretty = prettyJSON(text, matches: matches) else {
            return FormattedPayload(string: visibleText(text, multiline: true))
        }
        return pretty
    }

    static func prettyJSON(_ text: String, matches: [NSTextCheckingResult]) -> FormattedPayload? {
        let source = text as NSString
        var tokens: [FormattedPayload.Token] = []
        var output = ""
        var bytes = 0
        var offset = 0
        var depth = 0
        var previous: String?
        var lineBreak = false

        func append(_ part: String) {
            output += part
            bytes += part.utf8.count
            offset += part.utf16.count
        }

        for (index, match) in matches.enumerated() {
            let lexeme = source.substring(with: match.range)
            let closes = lexeme == "}" || lexeme == "]"
            let previousOpened = previous == "{" || previous == "["
            if closes {
                depth -= 1
                guard depth >= 0 else { return nil }
                lineBreak = !previousOpened
            }
            if lineBreak { append("\n" + String(repeating: "  ", count: depth)) }
            lineBreak = false

            switch lexeme {
            case "{", "[":
                append(lexeme)
                depth += 1
                lineBreak = true
            case ",":
                append(lexeme)
                lineBreak = true
            case ":":
                append(": ")
            case "}", "]":
                append(lexeme)
            default:
                let start = offset
                append(visibleText(lexeme))
                if tokens.count < 8_192 {
                    let next = index + 1 < matches.count ? source.substring(with: matches[index + 1].range) : nil
                    let kind: FormattedPayload.Highlight = lexeme.hasPrefix("\"") ? (next == ":" ? .key : .string) : .literal
                    tokens.append(FormattedPayload.Token(kind: kind, offset: start, length: offset - start))
                }
            }
            guard bytes <= 128 * 1024 else { return nil }
            previous = lexeme
        }
        return FormattedPayload(string: output, tokens: tokens)
    }

    static func visibleText(_ value: String, multiline: Bool = false) -> String {
        var output = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 9 where multiline, 10 where multiline:
                output.append(scalar)
            case 0...31, 127...159, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069:
                output.append(contentsOf: String(format: "\\u%04X", scalar.value).unicodeScalars)
            default:
                output.append(scalar)
            }
        }
        return String(output)
    }
}

private actor JSONSearchGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false

    func suspend() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0; waiting?.resume(); waiting = nil }
    }

    func waitForEntry() async {
        if continuation == nil { await withCheckedContinuation { waiting = $0 } }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

/// A seeded generator, so a failing document can be reproduced.
private struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
}

@MainActor
final class PayloadFormattingTests: XCTestCase {
    @MainActor
    func testResponseBodyKeepsDistinctJSONColoursInBothAppearances() async throws {
        func bodyView(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.string.contains("quantity") { return text }
            for child in view.subviews {
                if let match = bodyView(in: child) { return match }
            }
            return nil
        }
        let json = #"{"quantity":12,"product":"Parcel","sent":true}"#
        var message = MessageSnapshot()
        message.body = BodyPreview(kind: .text, text: json, mime: "application/json")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 440, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: MessagePane(title: "Response", message: message, pending: false,
                                                           preferredTab: .constant(.body)))
            window.contentView = host
            guard await eventually("response body text", until: {
                host.layoutSubtreeIfNeeded()
                return bodyView(in: host) != nil
            }) else { return }
            let text = try XCTUnwrap(bodyView(in: host))
            let storage = try XCTUnwrap(text.textStorage)
            let colours = try ["{", "quantity", "Parcel", "12", "true"].map { token -> NSColor in
                let range = (storage.string as NSString).range(of: token)
                let offset = try XCTUnwrap(range.location == NSNotFound ? nil : range.location)
                let colour = storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor
                var resolved: NSColor?
                text.effectiveAppearance.performAsCurrentDrawingAppearance {
                    resolved = colour?.usingColorSpace(.sRGB)
                }
                return try XCTUnwrap(resolved)
            }
            XCTAssertEqual(Set(colours.prefix(4)).count, 4)
            XCTAssertEqual(colours[3], colours[4])
        }
    }

    /// The JSON bodies of the existing tests and fixtures, and the edges of the grammar.
    static let fixtures: [String] = [
        #"{"quantity":0}"#, #"{"error":"quantity must be positive"}"#, #"{"status":"ok"}"#, #"{"quantity":12}"#,
        #"{"ok":true,"received":{"quantity":12}}"#, "{oops}\u{1b}",
        #"{"quantity":12345678901234567890123456789012345678901234567890,"quantity":-0.00e+10,"escape":"\u0041","empty":[]}"#,
        #"{"user":"ada","password":"hunter2","token":"abc","nested":{"secret":"x","items":[1,2,3]}}"#,
        "[]", "{}", "[ ]", "{ }", "  42  ", #""text""#, "true", "false", "null", "-0.5e-3", "0", "1E+5", "-0",
        #"{"a":[1,2,{"b":null,"c":[]}],"d":{},"e":[[]],"f":[{}]}"#,
        "{\n  \"pretty\" : [ 1 , 2 ]\r\n}\t",
        "{\"unicode\":\"\u{e9}\u{2603}\u{1F600}\",\"escapes\":\"\\n\\t\\\"\\\\\\/\\u00e9\",\"bidi\":\"\u{202E}x\u{2066}\u{200F}\",\"c1\":\"\u{85}\",\"del\":\"\u{7f}\"}",
        #"{"pair":"\ud83d\ude00","null":"\u0000"}"#,
        #"{"lone":"\ud800"}"#, #"{"low":"\udc00"}"#, #"["\ud800\u0041"]"#, #"["\ud800x"]"#,
        "[01]", "[1.]", "[.5]", "[-]", #"{"a":}"#, "{'a':1}", #"{"a" 1}"#, "[1 2]", "", "   ", "[", "]", "{\"a\":1}}",
        #""unterminated"#, "nul", "truex", "[\"a\u{01}\"]", "[\"a\tb\"]", #"["\x"]"#, "nan", "[Infinity]", "\u{feff}[1]",
        "[1]\u{a0}", "{\"a\":1} {\"b\":2}", "{\"key\":\"value\"}\n",
        String(repeating: "[", count: 64) + String(repeating: "]", count: 64),
        String(repeating: "[", count: 65) + String(repeating: "]", count: 65),
        String(repeating: "{\"k\":", count: 64) + "1" + String(repeating: "}", count: 64),
    ]

    private func assertParity(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let legacy = LegacyFormatter.format(text)
        let current = FormattedPayload.format(text: text, whole: true, raw: false, tokenLimit: 8_192)
        // One line per mismatch, naming the input.
        if current.string != legacy.string {
            XCTFail("Layout differs for \(text.debugDescription.prefix(300)): \(current.string.debugDescription.prefix(200)) against \(legacy.string.debugDescription.prefix(200))", file: file, line: line)
        } else if current.tokens != legacy.tokens {
            XCTFail("Tokens differ for \(text.debugDescription.prefix(300))", file: file, line: line)
        }
    }

    func testParityWithTheRegularExpressionFormatterOnTheFixtures() {
        for text in Self.fixtures { assertParity(text) }
        // The Raw view and truncated previews are plain text in both.
        for text in Self.fixtures {
            XCTAssertEqual(FormattedPayload.format(text: text, whole: true, raw: true), LegacyFormatter.format(text, raw: true))
            XCTAssertEqual(FormattedPayload.format(BodyPreview(kind: .text, text: text, truncated: true), raw: false),
                           LegacyFormatter.format(text, truncated: true))
        }
    }

    func testJSONShapedEDNPreviewKeepsLiteralSpacing() {
        let text = "[ 1,  2 ]\n"
        let preview = BodyPreview(kind: .text, text: text, mime: "application/edn")
        let displayed = FormattedPayload.format(preview, raw: false)
        XCTAssertEqual(displayed.string, text)
        XCTAssertTrue(displayed.tokens.isEmpty)
        XCTAssertNotEqual(FormattedPayload.format(text: text, whole: true, raw: false).string, text)
    }

    func testParityOnGeneratedDocuments() {
        var random = SplitMix(state: 0x5EED)
        let pieces = ["a", "Z", " ", "\u{e9}", "\u{2603}", "\u{1F600}", "\u{202E}", "\u{2067}", "\u{200E}", "\u{85}", "\u{7f}",
                      "\\n", "\\t", "\\\"", "\\\\", "\\/", "\\u00e9", "\\uD83D\\uDE00", "\\b", "\\f", "\\r", ":", ",", "{", "]"]
        let spaces = ["", "", "", " ", "\n", "\t", "\r\n", "  "]
        func space() -> String { spaces[random.below(spaces.count)] }
        func string() -> String {
            "\"" + (0..<random.below(8)).map { _ in pieces[random.below(pieces.count)] }.joined() + "\""
        }
        func number() -> String {
            var text = random.below(3) == 0 ? "-" : ""
            text += random.below(4) == 0 ? "0" : String(1 + random.below(9)) + String(random.next() % 100_000)
            if random.below(3) == 0 { text += "." + String(random.next() % 1000) }
            if random.below(4) == 0 { text += ["e", "E"][random.below(2)] + ["", "+", "-"][random.below(3)] + String(random.below(300)) }
            return text
        }
        func value(_ depth: Int) -> String {
            switch random.below(depth > 5 ? 4 : 7) {
            case 0: return string()
            case 1: return number()
            case 2: return ["true", "false", "null"][random.below(3)]
            case 3: return "[" + space() + "]"
            case 4:
                return "[" + (0..<(1 + random.below(5))).map { _ in space() + value(depth + 1) + space() }.joined(separator: ",") + "]"
            case 5:
                return "{" + (0..<(1 + random.below(5))).map { _ in space() + string() + space() + ":" + space() + value(depth + 1) + space() }
                    .joined(separator: ",") + "}"
            default: return "{" + space() + "}"
            }
        }
        var formatted = 0
        for _ in 0..<600 {
            let text = space() + value(0) + space()
            assertParity(text)
            if FormattedPayload.format(text: text, whole: true, raw: false).string != FormattedPayload.visibleText(text, multiline: true) {
                formatted += 1
            }
        }
        // Most generated documents are valid and formatted, not passed through as plain text.
        XCTAssertGreaterThan(formatted, 400)
    }

    func testVisibleTextMatchesTheScalarVersion() {
        var random = SplitMix(state: 42)
        let scalars: [Unicode.Scalar] = ["a", "\t", "\n", "\r", "\u{0}", "\u{1b}", "\u{7f}", "\u{80}", "\u{85}", "\u{9f}", "\u{a0}",
                                         "\u{e9}", "\u{200d}", "\u{200e}", "\u{200f}", "\u{2010}", "\u{2029}", "\u{202a}", "\u{202e}",
                                         "\u{202f}", "\u{2065}", "\u{2066}", "\u{2069}", "\u{206a}", "\u{2603}", "\u{1F600}", "\u{feff}"]
        for _ in 0..<2_000 {
            var text = String.UnicodeScalarView()
            for _ in 0..<random.below(24) { text.append(scalars[random.below(scalars.count)]) }
            let value = String(text)
            for multiline in [false, true] {
                XCTAssertEqual(FormattedPayload.visibleText(value, multiline: multiline),
                               LegacyFormatter.visibleText(value, multiline: multiline), value.debugDescription)
            }
        }
    }

    func testJSONOver128KiBIsFormatted() throws {
        let items = (0..<5_000).map { "{\"id\":\($0),\"name\":\"parcel \($0)\",\"tags\":[\"a\",\"\u{e9}\"],\"ok\":true,\"none\":null}" }
        let text = "[" + items.joined(separator: ",") + "]"
        XCTAssertGreaterThan(text.utf8.count, 128 * 1024)
        // The old formatter gave up and showed one long line.
        XCTAssertFalse(LegacyFormatter.format(text).string.contains("\n"))
        let formatted = FormattedPayload.format(text: text, whole: true, raw: false)
        XCTAssertTrue(formatted.string.hasPrefix("[\n  {\n    \"id\": 0,\n    \"name\": \"parcel 0\""), String(formatted.string.prefix(80)))
        // The same document, laid out.
        let parsed = try JSONSerialization.jsonObject(with: Data(formatted.string.utf8)) as? NSArray
        XCTAssertEqual(parsed, try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSArray)
        XCTAssertEqual(formatted.tokens.count, 5_000 * 11)
        let output = formatted.string as NSString
        for token in formatted.tokens.prefix(2_000) + formatted.tokens.suffix(2_000) {
            let lexeme = output.substring(with: NSRange(location: token.offset, length: token.length))
            switch token.kind {
            case .key: XCTAssertTrue(["\"id\"", "\"name\"", "\"tags\"", "\"ok\"", "\"none\""].contains(lexeme), lexeme)
            case .string: XCTAssertTrue(lexeme.hasPrefix("\"") && lexeme.hasSuffix("\""), lexeme)
            case .literal: XCTAssertFalse(lexeme.hasPrefix("\""), lexeme)
            }
        }
    }

    func testFourMiBOfJSONIsFormattedWithItsTokensCapped() {
        let item = #"{"id":1,"name":"parcel","tags":["a","b"],"note":"\#(String(repeating: "x", count: 40))"}"#
        let text = "[" + Array(repeating: item, count: (4 << 20) / (item.utf8.count + 1)).joined(separator: ",") + "]"
        let formatted = FormattedPayload.format(text: text, whole: true, raw: false)
        XCTAssertTrue(formatted.string.hasPrefix("[\n  {\n"))
        XCTAssertEqual(formatted.tokens.count, FormattedPayload.tokenLimit)
    }

    func testTokensAreUTF16RangesOfTheOutput() {
        let text = "{\"\u{1F600}key\":\"caf\u{e9} \u{1F600} \u{202E}\",\"n\":-1.5e3}"
        let formatted = FormattedPayload.format(text: text, whole: true, raw: false)
        let output = formatted.string as NSString
        XCTAssertEqual(formatted.tokens.map { output.substring(with: NSRange(location: $0.offset, length: $0.length)) },
                       ["\"\u{1F600}key\"", "\"caf\u{e9} \u{1F600} \\u202E\"", "\"n\"", "-1.5e3"])
        XCTAssertEqual(formatted.tokens.map(\.kind), [.key, .string, .key, .literal])
    }

    func testNestingAndOutputLimits() {
        let deep = String(repeating: "[", count: 64) + "1" + String(repeating: "]", count: 64)
        XCTAssertNotNil(JSONFormatter.format(deep))
        XCTAssertNil(JSONFormatter.format("[" + deep + "]"))
        // Indentation can multiply a document's size; past the limit it stays plain text.
        let wide = String(repeating: "[", count: 60) + Array(repeating: "1", count: 2_000).joined(separator: ",")
            + String(repeating: "]", count: 60)
        XCTAssertNotNil(JSONFormatter.format(wide, outputLimit: 1 << 20))
        XCTAssertNil(JSONFormatter.format(wide, outputLimit: 64 * 1024))
        // The last lexeme and closing brackets count too.
        XCTAssertNil(JSONFormatter.format("[1]", outputLimit: 4))
        XCTAssertEqual(JSONFormatter.format("[1]", outputLimit: 7)?.string, "[\n  1\n]")
    }

    func testDeliberateDifferencesFromJSONSerialization() {
        // RFC 8259's grammar, not Foundation's number range or its tolerance of trailing commas.
        XCTAssertEqual(JSONFormatter.format("1e400")?.string, "1e400")
        XCTAssertNil(JSONFormatter.format("[1,]"))
        XCTAssertNil(JSONFormatter.format(#"{"a":1,}"#))
    }

    func testCancellationStopsFormatting() async {
        let text = "[" + Array(repeating: "1", count: 300_000).joined(separator: ",") + "]"
        let task = Task.detached { () -> FormattedPayload? in
            withUnsafeCurrentTask { $0?.cancel() }
            return JSONFormatter.format(text)
        }
        let result = await task.value
        XCTAssertNil(result)
    }

    func testLongLinesAreCutIntoParagraphsForDisplayAndCopiedWhole() {
        let items = (0..<3_000).map { "{\"id\":\($0),\"name\":\"\u{1F600} \($0)\"}" }
        let minified = "[" + items.joined(separator: ",") + "]"
        let plain = FormattedPayload.format(text: minified, whole: false, raw: false)
        let shown = plain.forDisplay()
        XCTAssertFalse(shown.breaks.isEmpty)
        let lines = shown.string.split(whereSeparator: { $0 == "\n" || $0 == "\u{2029}" })
        XCTAssertTrue(lines.allSatisfy { $0.utf16.count <= FormattedPayload.displayLineLimit + 1 })
        // Cuts fall after a comma or a space where there is one.
        XCTAssertTrue(lines.dropLast().allSatisfy { $0.hasSuffix(",") || $0.hasSuffix(" ") })
        XCTAssertEqual(shown.original(in: NSRange(location: 0, length: (shown.string as NSString).length)), plain.string)
        let middle = NSRange(location: 1_990, length: 4_100)
        XCTAssertFalse(shown.original(in: middle).contains("\u{2029}"))
        // Highlights move with the text.
        let formatted = FormattedPayload(string: minified, tokens: [.init(kind: .key, offset: 1, length: 4)]
                                         + (0..<30).map { .init(kind: .literal, offset: $0 * 1_000 + 300, length: 1_500) })
        let moved = formatted.forDisplay()
        let before = formatted.string as NSString, after = moved.string as NSString
        for (old, new) in zip(formatted.tokens, moved.tokens) {
            XCTAssertEqual(moved.original(in: NSRange(location: new.offset, length: new.length)),
                           before.substring(with: NSRange(location: old.offset, length: old.length)))
            XCTAssertLessThanOrEqual(new.offset + new.length, after.length)
        }
        // Short lines are left alone.
        let pretty = FormattedPayload.format(text: #"{"a":[1,2]}"#, whole: true, raw: false)
        XCTAssertEqual(pretty.forDisplay(), pretty)
    }

    func testRawSearchMatchesSourceTextAndMapsTheFirstMatchAcrossDisplayParagraphs() throws {
        let prefix = "😀\u{202E}\r" + String(repeating: "x", count: 1_984)
        let text = prefix + "PaRcEl-😀\nparcel-😀"
        let payload = FormattedPayload.format(text: text, whole: false, raw: true).forDisplay()
        let match = try XCTUnwrap(payload.firstRawMatch(of: "parcel-😀", in: text))
        XCTAssertEqual(match.location, 1_998)
        XCTAssertEqual(match.length, "PaRcEl-😀".utf16.count + 1)
        XCTAssertEqual(payload.original(in: match), "PaRcEl-😀")
        XCTAssertNil(payload.firstRawMatch(of: #"\u202e"#, in: text))

        let control = try XCTUnwrap(payload.firstRawMatch(of: "\u{202E}\r", in: text))
        XCTAssertEqual(payload.original(in: control), #"\u202E\u000D"#)
        XCTAssertNil(payload.firstRawMatch(of: "", in: text))
    }

    func testFindUsesDecodedLiteralKeysAndPreservesDuplicatePaths() throws {
        let text = #"[{"orders":[{"quantity":1,"\u0071uantity":"quantity","é":2,"e\u0301":3,"\u00e9":4,"items[0]":5," two words ":6,"":7,"\uD83D\uDE00":8,"\"\\\n":9}]},"quantity",{"Quantity":10}]"#
        let payload = try XCTUnwrap(JSONFormatter.format(text)).forDisplay()
        func find(_ name: String) throws -> [JSONFieldMatches.Match] {
            let found = try XCTUnwrap(JSONFormatter.find(name, in: text, displayBreaks: payload.breaks))
            XCTAssertEqual(found.count, found.matches.count)
            return found.matches
        }
        let matches = try find("quantity")
        XCTAssertEqual(matches.map(\.path), Array(repeating: #"$[0]["orders"][0]["quantity"]"#, count: 2))
        XCTAssertEqual(matches.map(\.line), [5, 6])
        XCTAssertEqual(matches.map { payload.original(in: $0.range) }, [#""quantity""#, #""\u0071uantity""#])
        XCTAssertEqual(try find("\u{e9}").count, 2)
        XCTAssertEqual(try find("e\u{301}").count, 1)
        XCTAssertEqual(try find("😀").first?.path, #"$[0]["orders"][0]["😀"]"#)
        XCTAssertEqual(try find("items[0]").first?.path, #"$[0]["orders"][0]["items[0]"]"#)
        XCTAssertEqual(try find(" two words ").count, 1)
        XCTAssertTrue(try find("two words").isEmpty)
        XCTAssertEqual(try find("").first?.path, #"$[0]["orders"][0][""]"#)
        XCTAssertEqual(try find("\"\\\n").first?.path, #"$[0]["orders"][0]["\"\\\n"]"#)
        XCTAssertEqual(try find("Quantity").first?.path, #"$[2]["Quantity"]"#)
        XCTAssertTrue(try find("missing").isEmpty)
        XCTAssertEqual(JSONFormatter.find("quantity", in: #""quantity""#, displayBreaks: [])?.count, 0)
        XCTAssertNil(JSONFormatter.find("quantity", in: #"{"quantity":1} garbage"#, displayBreaks: []))
    }

    func testMatchLimitAndRangesAfterTheColorCapAndDisplayParagraphs() throws {
        let name = String(repeating: "😀x", count: 1_500)
        let text = "[\(Array(repeating: "0,", count: FormattedPayload.tokenLimit).joined())"
            + Array(repeating: "{\"\(name)\":null}", count: 260).joined(separator: ",") + "]"
        let payload = try XCTUnwrap(JSONFormatter.format(text)).forDisplay()
        let found = try XCTUnwrap(JSONFormatter.find(name, in: text, displayBreaks: payload.breaks))
        XCTAssertEqual(payload.tokens.count, FormattedPayload.tokenLimit)
        XCTAssertFalse(payload.breaks.isEmpty)
        XCTAssertEqual(found.count, 260)
        XCTAssertEqual(found.matches.count, 256)
        let first = try XCTUnwrap(found.matches.first), last = try XCTUnwrap(found.matches.last)
        XCTAssertEqual(first.path, "$[65536][\"\(name)\"]")
        XCTAssertEqual(last.path, "$[65791][\"\(name)\"]")
        XCTAssertEqual(payload.original(in: first.range), "\"\(name)\"")
        XCTAssertEqual(payload.original(in: last.range), "\"\(name)\"")
        XCTAssertGreaterThan(first.range.length, name.utf16.count + 2)
    }

    func testInspectorDistinguishesInvalidJSONFromFormatterLimits() {
        func problem(_ text: String) -> JSONFormatter.Problem? {
            FormattedPayload.inspect(text: text, whole: true, raw: false, mime: "application/json").jsonProblem
        }
        XCTAssertEqual(problem(#"{"quantity":1,}"#), .invalid)
        XCTAssertEqual(problem(String(repeating: "[", count: 65) + "1" + String(repeating: "]", count: 65)), .limit)
        let overOutputLimit = String(repeating: "[", count: 64) + String(repeating: "0,", count: 140_000)
            + "0" + String(repeating: "]", count: 64)
        XCTAssertLessThan(overOutputLimit.utf8.count, BodyLoader.textLimit)
        XCTAssertEqual(problem(overOutputLimit), .limit)
        XCTAssertNil(problem("null"))
    }

    func testOnlyCurrentJobsPublishAndNavigationReusesMatches() async throws {
        let old = #"{"quantity":"old","quantity":2}"#
        let new = #"{"new":[{"quantity":3},{"quantity":4}]}"#
        let job = JSONFieldSearch.Job(flow: "order", presentation: "parcel", revision: UUID(), name: .init(value: "quantity"))
        let replacements: [JSONFieldSearch.Job?] = [
            .init(flow: "other", presentation: job.presentation, revision: job.revision, name: job.name),
            .init(flow: job.flow, presentation: "imported", revision: job.revision, name: job.name),
            .init(flow: job.flow, presentation: job.presentation, revision: UUID(), name: job.name),
            .init(flow: job.flow, presentation: job.presentation, revision: job.revision, name: .init(value: "new")),
            nil, // The inspector's search job disappears on eviction, a hidden selection or another tab.
        ]
        let oldResult = try XCTUnwrap(JSONFormatter.find(job.name.value, in: old, displayBreaks: []))
        for replacement in replacements {
            let gate = JSONSearchGate()
            let search = JSONFieldSearch { name, text, breaks in
                if text == old {
                    await gate.suspend()
                    return oldResult
                }
                return JSONFormatter.find(name, in: text, displayBreaks: breaks)
            }
            let pending = try XCTUnwrap(search.show(job, text: old))
            await gate.waitForEntry()
            await search.show(replacement, text: new)?.value
            await gate.release()
            await pending.value
            XCTAssertTrue(pending.isCancelled)
            XCTAssertNil(search.selection(for: job))
            if let replacement {
                let first = try XCTUnwrap(search.selection(for: replacement)?.match)
                if replacement.name == job.name {
                    XCTAssertEqual(first.path, #"$["new"][0]["quantity"]"#)
                    search.step(1, for: replacement)
                    XCTAssertEqual(search.selection(for: replacement)?.match?.path, #"$["new"][1]["quantity"]"#)
                    XCTAssertNil(search.show(replacement, text: new))
                    search.step(-1, for: replacement)
                    XCTAssertEqual(search.selection(for: replacement)?.match, first)
                    search.step(-1, for: replacement)
                    XCTAssertEqual(search.selection(for: replacement)?.index, 1)
                } else {
                    XCTAssertEqual(first.path, #"$["new"]"#)
                }
            } else {
                XCTAssertNil(search.selection(for: nil))
            }
        }
        XCTAssertNotEqual(JSONFieldSearch.Name(value: "é"), JSONFieldSearch.Name(value: "e\u{301}"))
    }

    func testPublicationRechecksTheVisibleStoreBeforeTheViewUpdates() async throws {
        let store = FlowStore(rowLimit: 1)
        let body = BodyPreview(kind: .text, text: #"{"quantity":1}"#, mime: "application/json")
        func apply(_ id: String, in session: String) {
            store.apply([.event(FlowEvent(sessionID: session, type: .request, flowID: id, method: "GET", url: "http://localhost/orders", started: 1)),
                         .event(FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: 200, response: .init(body: body)))],
                        from: session)
        }
        for change in ["eviction", "presentation", "filter", "header", "body"] {
            let session = "initial"
            store.begin(session)
            apply("order", in: session)
            store.selectedID = "order"
            let response = try XCTUnwrap(store.selected?.response)
            let job = JSONFieldSearch.Job(flow: "order", presentation: session, revision: UUID(), name: .init(value: "quantity"))
            let gate = JSONSearchGate()
            let search = JSONFieldSearch { name, text, breaks in
                await gate.suspend()
                return JSONFormatter.find(name, in: text, displayBreaks: breaks)
            }
            let isCurrent = {
                guard let selected = store.selected, selected.id == job.flow, store.presentationID == job.presentation else { return false }
                return JSONFieldAvailability.sameRepresentation(response, selected.response)
            }
            let pending = try XCTUnwrap(search.show(job, text: body.text, isCurrent: isCurrent))
            await gate.waitForEntry()
            switch change {
            case "eviction":
                // The store protects the selected row from the row cap.
                store.selectedID = nil
                apply("replacement", in: session)
                XCTAssertEqual(store.evicted, 1)
            case "presentation":
                store.begin("replacement")
                apply("order", in: "replacement")
                store.selectedID = "order"
                XCTAssertEqual(store.selected?.id, "order")
            case "filter": store.setFilter("status:404")
            default:
                let update = change == "header"
                    ? MessageSnapshot(headers: [.init("Content-Type", "application/json; charset=UTF-8")])
                    : MessageSnapshot(body: .init(kind: .text, text: #"{"quantity":2}"#, mime: "application/json"))
                store.apply([.event(FlowEvent(sessionID: session, type: .response, flowID: "order", ended: 2, status: 200,
                                              response: update))], from: session)
            }
            await gate.release()
            await pending.value
            XCTAssertFalse(pending.isCancelled)
            if change == "header" {
                XCTAssertEqual(search.selection(for: job)?.match?.path, #"$["quantity"]"#)
            } else {
                XCTAssertNil(search.selection(for: job), change)
                XCTAssertTrue(search.wasRejected(job), change)
                if change == "filter" {
                    store.setFilter("")
                    await search.show(job, text: body.text, isCurrent: isCurrent)?.value
                    XCTAssertEqual(search.selection(for: job)?.match?.path, #"$["quantity"]"#)
                }
            }
        }
    }

    func testRedactionStillUsesTheLexemesItDid() throws {
        let text = #"{"password":"hunter2","list":[1,{"token":"x"}]}"#
        let lexemes = try XCTUnwrap(JSONLexemes.validated(in: text)).map { (text as NSString).substring(with: $0.range) }
        XCTAssertEqual(lexemes, ["{", "\"password\"", ":", "\"hunter2\"", ",", "\"list\"", ":", "[", "1", ",", "{", "\"token\"", ":",
                                 "\"x\"", "}", "]", "}"])
    }
}
