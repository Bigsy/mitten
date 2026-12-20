import Foundation

/// Header text as the editors and validators read it. Each caller keeps its own error messages.
extension Header {
    /// An RFC 9110 token: what a header name or a method must be.
    static func isToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                || "!#$%&'*+-.^_`|~".utf8.contains($0)
        }
    }

    /// A value that fits on one header line: tab, visible ASCII and Latin-1, no other control characters.
    static func isValidValue(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { $0.value == 9 || (32...126).contains($0.value) || (128...255).contains($0.value) }
    }

    /// One "Name: Value" line: the name as written up to the first colon, the value without surrounding
    /// spaces and tabs. Nil without a colon. Nothing is checked.
    init?(line: some StringProtocol) {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        self.init(String(line[..<colon]), String(line[line.index(after: colon)...]).trimmingCharacters(in: .init(charactersIn: " \t")))
    }

    /// One "Name: Value" line per header, for an editor.
    static func lines(_ headers: [Header]) -> String {
        headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
    }
}

extension Array where Element == Header {
    /// The first header with this name, compared lowercased.
    func first(named name: String) -> Header? {
        let name = name.lowercased()
        return first { $0.name.lowercased() == name }
    }

    /// The last header with this name, compared lowercased.
    func last(named name: String) -> Header? {
        let name = name.lowercased()
        return last { $0.name.lowercased() == name }
    }

    /// The lowercased names that Connection headers nominate as hop-by-hop.
    var connectionNominated: [String] {
        filter { $0.name.lowercased() == "connection" }
            .flatMap { $0.value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
    }
}
