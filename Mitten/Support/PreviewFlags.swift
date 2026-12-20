import Foundation

/// The flags a preview launch passes (`make preview` and the preview checks), read from one place.
struct PreviewFlags {
    /// This process's launch arguments.
    static let launch = PreviewFlags(ProcessInfo.processInfo.arguments)

    let arguments: [String]

    init(_ arguments: [String]) {
        self.arguments = arguments
    }

    func contains(_ flag: String) -> Bool {
        arguments.contains(flag)
    }

    /// The argument after `flag`, if the flag is there and something follows it.
    func value(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}
