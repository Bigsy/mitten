import Foundation
import XCTest

extension XCTestCase {
    /// A new empty directory in the temporary directory, removed when the test ends.
    func makeTemporaryDirectory(mode: Int? = nil) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: mode.map { [.posixPermissions: $0] })
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A defaults suite of its own, removed when the test ends.
    func scratchDefaults() -> UserDefaults {
        let suite = "MittenTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }
}
