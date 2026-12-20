import Foundation
import XCTest

/// Tests/Vectors: the rules, limits and fixtures the app shares with the engine and the extension.
/// Python reads the same files: Tests/test_vectors.py the identity, limit and exact rule URL vectors, and the
/// suites for each feature the rest (test_capture_everything.py, engine_test_capture.py, test_saved_rules.py).
extension XCTestCase {
    func vectorURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Vectors/\(name)")
    }

    func vectors(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: vectorURL(name))) as? [String: Any])
    }
}
