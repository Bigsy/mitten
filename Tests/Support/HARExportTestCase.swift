import Foundation
import XCTest
@testable import Mitten

/// The HAR parsing and message helpers shared by the HAR export test classes. It holds no tests of its own.
@MainActor
class HARExportTestCase: XCTestCase {
    typealias Object = [String: Any]

    func entries(_ data: Data) throws -> [Object] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        let log = try XCTUnwrap(root["log"] as? Object)
        XCTAssertEqual(log["version"] as? String, "1.2")
        return try XCTUnwrap(log["entries"] as? [Object])
    }

    func complete(_ wire: Data, type: String, encoding: String? = nil,
                  preview: BodyPreview? = nil) -> MessageSnapshot {
        var headers = [Header("Content-Type", type)]
        if let encoding { headers.append(Header("Content-Encoding", encoding)) }
        return .init(headers: headers, body: preview,
                     stored: StoredBody(bytes: wire.count, complete: true, encoding: encoding, contentType: type))
    }

    func responseContent(_ entry: Object) throws -> (Object, Object) {
        let response = try XCTUnwrap(entry["response"] as? Object)
        return (response, try XCTUnwrap(response["content"] as? Object))
    }
}
