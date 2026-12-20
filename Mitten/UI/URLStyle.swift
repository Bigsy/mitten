import AppKit
import SwiftUI

/// Splits a URL into coloured runs: scheme, host, port, path, ids and query pairs.
enum URLStyle {
    /// Only the start of a URL gets coloured runs. A captured URL can run to hundreds of kilobytes,
    /// and a row or the inspector header shows a few hundred characters at most.
    static let styledLimit = 1_024
    /// The most of a URL a table row lays out, in Unicode scalars, so neither a long authority nor a run of
    /// combining marks gets past it. Wider than any window, so truncation still shows.
    static let rowLimit = 2_048

    /// A row's host and path, cut to rowLimit scalars between them. The host comes first.
    static func rowInput(host: String, path: Substring) -> (host: String, path: String) {
        // A scalar takes at least one byte, so ordinary URLs skip the scalar walk.
        if host.utf8.count + path.utf8.count <= rowLimit { return (host, String(path)) }
        let hostScalars = host.unicodeScalars
        let hostEnd = hostScalars.index(hostScalars.startIndex, offsetBy: rowLimit, limitedBy: hostScalars.endIndex) ?? hostScalars.endIndex
        let boundedHost = String(hostScalars[..<hostEnd])
        let budget = rowLimit - boundedHost.unicodeScalars.count
        let pathScalars = path.unicodeScalars
        let pathEnd = pathScalars.index(pathScalars.startIndex, offsetBy: budget, limitedBy: pathScalars.endIndex) ?? pathScalars.endIndex
        return (boundedHost, String(pathScalars[..<pathEnd]))
    }

    /// Compares bytes. Swift String equality treats "café" written with é and with e and a combining accent
    /// as one key, and a row must show exactly the bytes its flow captured.
    struct RowKey: Hashable {
        let hue: Int
        let host: String
        let path: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.hue == rhs.hue && lhs.host.utf8.elementsEqual(rhs.host.utf8) && lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(hue)
            for text in [host, path] {
                var text = text
                text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
                hasher.combine(0xFF as UInt8)
            }
        }
    }

    /// Table rows ask for the same few hundred URLs again whenever the table reuses their cells. The runs
    /// name dynamic colours rather than resolved ones, so a cached value stays right in either appearance.
    /// A dense query makes about one run per character, so the store counts runs as well as rows, with hard limits.
    @MainActor
    final class RowCache {
        let entryLimit: Int
        let runLimit: Int
        private var values: [RowKey: (value: NSAttributedString, runs: Int)] = [:]
        private var order: [RowKey] = []
        private var head = 0
        private(set) var runs = 0
        var count: Int { values.count }

        init(entryLimit: Int, runLimit: Int) {
            self.entryLimit = entryLimit
            self.runLimit = runLimit
        }

        func value(for key: RowKey) -> NSAttributedString? { values[key]?.value }

        func insert(_ value: NSAttributedString, runs cost: Int, for key: RowKey) {
            guard values[key] == nil, cost <= runLimit / 8 else { return }
            values[key] = (value, cost)
            order.append(key)
            runs += cost
            while values.count > entryLimit || runs > runLimit, head < order.count {
                if let removed = values.removeValue(forKey: order[head]) { runs -= removed.runs }
                head += 1
            }
            if head >= 1_024 {
                order.removeFirst(head)
                head = 0
            }
        }
    }

    /// About 4 MB at a few hundred bytes per run.
    @MainActor static let rowCache = RowCache(entryLimit: 512, runLimit: 16_384)

    /// A table row's URL, already cut by rowInput, cached by host colour, host and path.
    @MainActor
    static func row(host: String, path: String, hueKey: String) -> NSAttributedString {
        let hue = Theme.hostHueIndex(for: hueKey)
        let key = RowKey(hue: hue, host: host, path: path)
        if let cached = rowCache.value(for: key) { return cached }
        let styled = rowText(host: host, path: path, hue: hue)
        rowCache.insert(styled.value, runs: styled.runs, for: key)
        return styled.value
    }

    /// One line that ends in an ellipsis when its cell is too narrow.
    static let rowParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }()

    /// The runs of attributed(host:path:) for a view that draws its own text, and how many there are.
    static func rowText(host: String, path: String, hue: Int) -> (value: NSAttributedString, runs: Int) {
        let styledHost = scalarPrefix(host[...], styledLimit)
        let styledPath = styledHost.endIndex < host.endIndex
            ? path.prefix(0) : scalarPrefix(path[...], styledLimit - styledHost.unicodeScalars.count)
        // One string with attribute ranges: appending a small attributed string per run is several times slower.
        var text = ""
        var runs: [(range: NSRange, color: NSColor?, heavy: Bool)] = []
        func add(_ part: Substring, _ color: NSColor?, heavy: Bool = false) {
            let length = part.utf16.count
            guard length > 0 else { return }
            runs.append((NSRange(location: text.utf16.count, length: length), color, heavy))
            text += part
        }
        parts(scheme: nil, host: styledHost, path: styledPath) { part, kind in
            switch kind {
            case .quiet: add(part, Theme.Native.tertiary)
            case .host: add(part, Theme.hostHueName(index: hue).native, heavy: true)
            case .segment: add(part, nil)
            case .identifier: add(part, Theme.Native.jsonLiteral)
            case .key: add(part, Theme.Native.jsonKey)
            case .value: add(part, Theme.Native.jsonString)
            }
        }
        add(host[styledHost.endIndex...], nil)
        add(path[styledPath.endIndex...], nil)
        let out = NSMutableAttributedString(string: text, attributes: [.foregroundColor: Theme.Native.ink, .font: Theme.Native.mono,
                                                                        .paragraphStyle: rowParagraph])
        for run in runs {
            if let color = run.color { out.addAttribute(.foregroundColor, value: color, range: run.range) }
            if run.heavy { out.addAttribute(.font, value: Theme.Native.monoSemibold, range: run.range) }
        }
        return (out, runs.count)
    }

    /// A selected row's URL in one ink: the host stays heavier than the path.
    static func plainRowText(host: String, path: String, color: NSColor) -> NSAttributedString {
        let out = NSMutableAttributedString(string: host, attributes: [.foregroundColor: color, .font: Theme.Native.monoSemibold,
                                                                        .paragraphStyle: rowParagraph])
        out.append(NSAttributedString(string: path, attributes: [.foregroundColor: color, .font: Theme.Native.mono,
                                                                 .paragraphStyle: rowParagraph]))
        return out
    }

    /// At most `limit` Unicode scalars, ending on a Character boundary at or before that point.
    private static func scalarPrefix(_ text: Substring, _ limit: Int) -> Substring {
        let scalars = text.unicodeScalars
        let end = scalars.index(scalars.startIndex, offsetBy: max(0, limit), limitedBy: scalars.endIndex) ?? scalars.endIndex
        return text[..<end]
    }

    static func attributed(scheme: String? = nil, host: String, path: String, bold: Bool = true,
                           hueKey: String? = nil, hostColor: Color? = nil) -> AttributedString {
        // Scalars, not Characters: one Character can hold hundreds of thousands of combining marks.
        let styledHost = scalarPrefix(host[...], styledLimit)
        let styledPath = styledHost.endIndex < host.endIndex
            ? path.prefix(0) : scalarPrefix(path[...], styledLimit - styledHost.unicodeScalars.count)
        var out = runs(scheme: scheme, host: styledHost, path: styledPath, bold: bold, hueKey: hueKey, hostColor: hostColor)
        let rest = String(host[styledHost.endIndex...]) + String(path[styledPath.endIndex...])
        if !rest.isEmpty {
            var run = AttributedString(rest)
            run.foregroundColor = Theme.ink
            out.append(run)
        }
        return out
    }

    private static func runs(scheme: String?, host: Substring, path: Substring, bold: Bool, hueKey: String?,
                             hostColor: Color?) -> AttributedString {
        var out = AttributedString()
        parts(scheme: scheme, host: host, path: path) { text, part in
            var run = AttributedString(String(text))
            switch part {
            case .quiet: run.foregroundColor = Theme.tertiary
            case .host:
                run.foregroundColor = hostColor ?? Theme.hue(for: hueKey ?? String(text))
                run.font = Theme.mono.weight(bold ? .semibold : .medium)
            case .segment: run.foregroundColor = Theme.ink
            case .identifier: run.foregroundColor = Theme.jsonLiteral
            case .key: run.foregroundColor = Theme.jsonKey
            case .value: run.foregroundColor = Theme.jsonString
            }
            out.append(run)
        }
        return out
    }

    /// What a run of a URL is. SwiftUI text and AppKit drawing colour each kind alike.
    enum Part { case quiet, host, segment, identifier, key, value }

    /// Calls `emit` for each non-empty run in order: scheme, host, port, path segments, query pairs and fragment.
    private static func parts(scheme: String?, host: Substring, path: Substring, _ emit: (Substring, Part) -> Void) {
        func add(_ text: Substring, _ part: Part) {
            if !text.isEmpty { emit(text, part) }
        }
        if let scheme { add(Substring(scheme + "://"), .quiet) }
        let (name, port) = splitPort(host)
        add(name, .host)
        if let port { add(port, .quiet) }

        var rest = path
        var fragment: Substring = ""
        if let hash = rest.firstIndex(of: "#") { fragment = rest[hash...]; rest = rest[..<hash] }
        var query: Substring = ""
        if let mark = rest.firstIndex(of: "?") { query = rest[mark...]; rest = rest[..<mark] }

        var segment = rest.startIndex
        while segment < rest.endIndex {
            if rest[segment] == "/" {
                add(rest[segment...segment], .quiet)
                segment = rest.index(after: segment)
                continue
            }
            let end = rest[segment...].firstIndex(of: "/") ?? rest.endIndex
            let part = rest[segment..<end]
            add(part, looksLikeID(part) ? .identifier : .segment)
            segment = end
        }

        if !query.isEmpty {
            add(query.prefix(1), .quiet)
            let pairs = query.dropFirst().split(separator: "&", omittingEmptySubsequences: false)
            for (index, pair) in pairs.enumerated() {
                if index > 0 { add("&", .quiet) }
                if let equals = pair.firstIndex(of: "=") {
                    add(pair[..<equals], .key)
                    add("=", .quiet)
                    add(pair[pair.index(after: equals)...], .value)
                } else {
                    add(pair, .key)
                }
            }
        }
        add(fragment, .quiet)
    }

    /// Full URL, as shown in the inspector.
    static func attributed(url: String, hueKey: String? = nil) -> AttributedString {
        guard let range = url.range(of: "://") else { return attributed(host: url, path: "", hueKey: hueKey) }
        let scheme = String(url[..<range.lowerBound])
        let value = url[range.upperBound...]
        let split = value.firstIndex(where: { "/?#".contains($0) }) ?? value.endIndex
        return attributed(scheme: scheme, host: String(value[..<split]), path: String(value[split...]), hueKey: hueKey)
    }

    private static func splitPort(_ host: Substring) -> (Substring, Substring?) {
        let value = host
        // Bracketed IPv6 literals keep their colons; only a trailing :digits is a port.
        guard let colon = value.lastIndex(of: ":"), value[value.index(after: colon)...].allSatisfy(\.isNumber),
              colon != value.startIndex, !(value.hasPrefix("[") && !value[..<colon].hasSuffix("]")) else { return (value, nil) }
        return (value[..<colon], value[colon...])
    }

    private static func looksLikeID(_ part: Substring) -> Bool {
        guard part.count >= 2 || part.allSatisfy(\.isNumber) else { return false }
        if part.allSatisfy(\.isNumber) { return true }
        let hasDigit = part.contains(where: \.isNumber)
        let hasLetter = part.contains(where: \.isLetter)
        // uuid, hex hashes and short codes such as 3b456, but not version tags like v1 or v2beta.
        if part.count >= 5 && hasDigit && part.allSatisfy({ $0.isHexDigit || $0 == "-" }) { return true }
        return hasDigit && hasLetter && part.count >= 5 && !part.hasPrefix("v")
    }
}
