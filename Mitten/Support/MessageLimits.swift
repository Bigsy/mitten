import Foundation

/// Limits on one captured or edited HTTP message that several readers and editors check. Messages that name a
/// limit interpolate it (sizes through `ByteSize`), so the text follows the constant.
enum MessageLimits {
    /// Headers in one message.
    static let headerCount = 128
    /// Header names and values in one message, in UTF-8 bytes.
    static let headerBytes = 32 * 1024
    /// A flow ID, in UTF-8 bytes.
    static let flowID = 256
    /// A method, in UTF-8 bytes.
    static let method = 128
    /// A URL, in UTF-8 bytes.
    static let url = 64 * 1024
}
