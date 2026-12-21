import Foundation

enum LocalhostPort {
    /// The ports All Apps captures on other hosts, so `port:443` says nothing about localhost.
    private static let webPorts: Set<UInt16> = [80, 443, 8080, 8443]

    /// The localhost port a traffic filter asks about, such as 3000 in `localhost:3000`, `host:127.0.0.1:3000`,
    /// `http://localhost:3000/orders` or `port:3000`. Nil when it names none, or several.
    static func named(in filter: String) -> UInt16? {
        let address = #/(?:^|[\s"\/:])(?:localhost|127\.0\.0\.1|\[::1\]):([1-9][0-9]{0,4})(?![0-9])/#.ignoresCase()
        let field = #/(?:^|\s)port:([1-9][0-9]{0,4})(?=\s|$)/#.ignoresCase()
        var ports = Set(filter.matches(of: address).compactMap { UInt16($0.1) })
        ports.formUnion(filter.matches(of: field).compactMap { UInt16($0.1) }.filter { !webPorts.contains($0) })
        return ports.count == 1 ? ports.first : nil
    }
}
