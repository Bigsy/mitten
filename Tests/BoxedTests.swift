import XCTest
@testable import Mitten

final class BoxedTests: XCTestCase {
    private struct Plain: Codable, Equatable {
        var id: String
        var numbers: [Int]? = nil
        var note: String? = nil
    }

    private struct Holder: Codable, Equatable {
        var id: String
        @Boxed var numbers: [Int]? = nil
        @Boxed var note: String? = nil
    }

    func testCopiesStayIndependent() {
        var first = Holder(id: "order", numbers: [1])
        let second = first
        XCTAssertEqual(first, second)
        first.numbers?.append(2)
        XCTAssertEqual(first.numbers, [1, 2])
        XCTAssertEqual(second.numbers, [1], "a change reached the copy")
        XCTAssertNotEqual(first, second)

        var third = first
        third.numbers = nil
        XCTAssertNil(third.numbers)
        XCTAssertEqual(first.numbers, [1, 2])
        third.numbers = [1, 2]
        XCTAssertEqual(first, third, "equal values in separate storage are equal")
        third.numbers?.removeAll()
        XCTAssertEqual(third.numbers, [])
        XCTAssertEqual(first.numbers, [1, 2])
    }

    /// Long histories are appended to in place. Copying one for each message would undo what boxing saves.
    func testAnUnsharedValueIsChangedInPlace() {
        func address(_ holder: Holder) -> UnsafePointer<Int>? {
            holder.numbers?.withUnsafeBufferPointer { $0.baseAddress }
        }
        var holder = Holder(id: "order", numbers: [])
        holder.numbers?.reserveCapacity(64)
        let start = address(holder)
        XCTAssertNotNil(start)
        for number in 0..<64 { holder.numbers?.append(number) }
        XCTAssertEqual(address(holder), start, "appending copied the array")
        XCTAssertEqual(holder.numbers?.count, 64)
    }

    func testCodingMatchesAPlainOptional() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let decoder = JSONDecoder()
        for (plain, boxed) in [(Plain(id: "empty"), Holder(id: "empty")),
                               (Plain(id: "full", numbers: [4, 8], note: "packed"), Holder(id: "full", numbers: [4, 8], note: "packed"))] {
            let data = try encoder.encode(plain)
            XCTAssertEqual(String(decoding: try encoder.encode(boxed), as: UTF8.self), String(decoding: data, as: UTF8.self))
            XCTAssertEqual(try decoder.decode(Holder.self, from: data), boxed)
        }
        XCTAssertEqual(try decoder.decode(Holder.self, from: Data(#"{"id":"null","numbers":null}"#.utf8)), Holder(id: "null"))
        XCTAssertThrowsError(try decoder.decode(Holder.self, from: Data(#"{"id":"bad","numbers":"four"}"#.utf8)))
    }

    /// Native recordings hold encoded flows, so boxing a field must not change what is written.
    func testFlowsEncodeTheSameKeysWithAndWithoutTheirRareFields() throws {
        func keys(_ value: some Encodable) throws -> Set<String> {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
            return Set(try XCTUnwrap(object as? [String: Any]).keys)
        }
        var flow = TrafficFlow(id: "order", method: "GET", url: "https://api.parcel.test/v1/orders")
        flow.request.headers = [Header("Accept", "*/*")]
        XCTAssertEqual(try keys(flow), ["id", "method", "methodTruncated", "url", "urlTruncated", "interrupted",
                                        "request", "response", "isLocallySent"])
        XCTAssertEqual(try keys(flow.request), ["headers"])

        flow.tunnel = FlowTunnel(key: "api.parcel.test", port: 443)
        flow.timing = RequestTiming(requestEnd: 1, responseStart: 2)
        flow.webSocket = WebSocketHistory(opened: WebSocketEvent(kind: .open, sequence: 0, timestamp: 1))
        flow.response.stored = StoredBody(bytes: 12, complete: true)
        flow.response.streamPreview = BodyPreview(kind: .text, text: "{}")
        // Live evidence stays out of a recording.
        flow.ruleExecutable = .init(session: "live", path: "/Applications/Parcel.app/Contents/MacOS/Parcel")
        XCTAssertTrue(try keys(flow).isSuperset(of: ["tunnel", "timing", "webSocket"]))
        XCTAssertFalse(try keys(flow).contains("ruleExecutable"))
        XCTAssertEqual(try keys(flow.response), ["stored", "streamPreview"])

        let restored = try JSONDecoder().decode(TrafficFlow.self, from: JSONEncoder().encode(flow))
        XCTAssertNil(restored.ruleExecutable)
        flow.ruleExecutable = nil
        XCTAssertEqual(restored, flow)
    }
}
