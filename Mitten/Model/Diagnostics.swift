import Foundation
import os

/// Logs the parts that fail open, where the interface falls back without saying why. Read them in Console or
/// with `log show --predicate 'subsystem == "com.hedworth.Mitten"'`.
enum Diagnostics {
    static let log = Logger(subsystem: "com.hedworth.Mitten", category: "fail-open")

    /// The value, or nil after logging why the part is unavailable.
    static func failOpen<T>(_ part: String, _ make: () throws -> T) -> T? {
        do {
            return try make()
        } catch {
            log.error("\(part, privacy: .public) unavailable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}
