import Foundation

/// Copy-on-write storage for an optional field that most values leave empty. An empty one costs a pointer
/// where the value itself would take its full size in every row, dictionary slot and copy. It behaves and
/// encodes like the optional it wraps.
@propertyWrapper
struct Boxed<Wrapped> {
    private final class Storage {
        /// Nil only while `wrappedValue` is being modified in place.
        var value: Wrapped?

        init(_ value: Wrapped) { self.value = value }
    }

    private var storage: Storage?

    init(wrappedValue: Wrapped?) { storage = wrappedValue.map(Storage.init) }

    var wrappedValue: Wrapped? {
        get { storage?.value }
        _modify {
            // Taking the value out of storage nothing else shares lets a caller change it in place, so
            // appending to a long history does not copy the history.
            let unique = isKnownUniquelyReferenced(&storage)
            var value = storage?.value
            if unique { storage?.value = nil }
            defer {
                if let value {
                    if unique { storage?.value = value } else { storage = Storage(value) }
                } else {
                    storage = nil
                }
            }
            yield &value
        }
    }
}

// Shared storage is never written: a change to a shared value makes its own storage first.
extension Boxed: @unchecked Sendable where Wrapped: Sendable {}

extension Boxed: Equatable where Wrapped: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.storage === rhs.storage || lhs.wrappedValue == rhs.wrappedValue
    }
}

extension Boxed: Encodable where Wrapped: Encodable {
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension Boxed: Decodable where Wrapped: Decodable {
    init(from decoder: Decoder) throws {
        self.init(wrappedValue: try decoder.singleValueContainer().decode(Wrapped?.self))
    }
}

// Synthesized Codable conformances use these for a boxed field: a missing key reads as nil and nil writes no
// key, as for a plain optional.
extension KeyedDecodingContainer {
    func decode<Wrapped: Decodable>(_ type: Boxed<Wrapped>.Type, forKey key: Key) throws -> Boxed<Wrapped> {
        Boxed(wrappedValue: try decodeIfPresent(Wrapped.self, forKey: key))
    }
}

extension KeyedEncodingContainer {
    mutating func encode<Wrapped: Encodable>(_ value: Boxed<Wrapped>, forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue, forKey: key)
    }
}
