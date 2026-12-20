import XCTest
@testable import Mitten

/// BodyDecoder.isIdentity and ContentCoding.fileExtension.
final class ContentCodingTests: XCTestCase {
    func testIdentity() {
        for encoding in [nil, "", "identity", " Identity , "] as [String?] {
            XCTAssertTrue(BodyDecoder.isIdentity(encoding), String(describing: encoding))
        }
        for encoding in ["gzip", "identity, br", "x-gzip", "compress", "unrecognized", "gzip, br, zstd"] {
            XCTAssertFalse(BodyDecoder.isIdentity(encoding), encoding)
        }
    }

    func testFileExtensions() {
        XCTAssertEqual([ContentCoding.gzip, .deflate, .br, .zstd].map(\.fileExtension), ["gz", "zz", "br", "zst"])
    }
}
