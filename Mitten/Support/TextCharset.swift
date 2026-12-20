import Foundation

/// The two charsets Mitten reads without asking Core Foundation. Names arrive lowercased, as
/// `BodyRequest.mediaType` and the Content-Type parsers give them.
enum TextCharset: Equatable {
    case utf8, ascii

    /// UTF-8 for "utf-8" and "utf8", ASCII for "us-ascii" and "ascii"; nil for any other name.
    init?(_ name: String) {
        switch name {
        case "utf-8", "utf8": self = .utf8
        case "us-ascii", "ascii": self = .ascii
        default: return nil
        }
    }

    /// As `init(_:)`, with no declared charset read as UTF-8.
    init?(declared name: String?) {
        guard let name else {
            self = .utf8
            return
        }
        self.init(name)
    }
}
