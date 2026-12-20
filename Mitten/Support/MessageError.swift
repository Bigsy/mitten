import Foundation

/// An error that is only its message, shown as written.
struct MessageError: LocalizedError, Equatable, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    init(message: String) { self.message = message }
    var errorDescription: String? { message }
}
