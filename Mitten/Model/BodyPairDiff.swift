import Foundation

struct BodyPair: Sendable, Equatable {
    static let byteLimit = 256 * 1024
    static let lineLimit = 600
    static let lineByteLimit = FormattedPayload.displayLineLimit
    static let sizeMessage = "Body exceeds the \(BodyText.size(byteLimit)) comparison limit"

    let original: BodySource
    let replay: BodySource

    enum Result: Equatable, Sendable {
        case identical(empty: Bool)
        case changed([Change])
        case detailLimit
        case unavailable(original: String, replay: String)
    }

    struct Change: Equatable, Sendable {
        var original: LineChange?
        var replay: LineChange?
    }

    struct LineChange: Equatable, Sendable {
        let number: Int
        let prefix: String
        let changed: String
        let suffix: String
        let note: String?
    }

    func compare() async throws -> Result {
        // A detached worker can start before its caller's cancellation handler is installed.
        try Task.checkCancellation()
        return try await offMain { try compareBodies(original.load(), replay.load()) }
    }

    // Small JSON documents can share the text pass's decoded bytes. Larger
    // documents stay on demand so parsing cannot hold up the initial diff.
    func compareForDisplay() async throws -> (text: Result, json: SemanticJSONDiff?) {
        try Task.checkCancellation()
        return try await offMain {
            let a = try original.load()
            let b = try replay.load()
            let text = try compareBodies(a, b)
            guard case .text(let before) = a, case .text(let after) = b,
                  before.utf8.count + after.utf8.count <= 8192,
                  let first = before.utf8.first(where: { ![9, 10, 13, 32].contains($0) }),
                  first == 123 || first == 91 else { return (text, nil) }
            return (text, try Self.compareJSON(a, b, excluding: []))
        }
    }

    private func compareBodies(_ a: BodySource.Loaded, _ b: BodySource.Loaded) throws -> Result {
        guard case .text(let before) = a, case .text(let after) = b else {
            return .unavailable(original: a.label, replay: b.label)
        }
        if before.utf8.elementsEqual(after.utf8) { return .identical(empty: before.isEmpty) }
        guard let old = try Self.lines(before), let new = try Self.lines(after) else { return .detailLimit }
        return .changed(try Self.diff(old, new))
    }

    private struct Line {
        let bytes: Data
        let text: String
        let ending: String
    }

    /// Compare literal lines, including their endings. JSON keeps its source whitespace, key order,
    /// duplicate keys, numeric spelling and string escapes.
    private static func lines(_ value: String) throws -> [Line]? {
        let bytes = Array(value.utf8)
        var lines: [Line] = []
        var start = 0
        while start < bytes.count {
            try Task.checkCancellation()
            guard lines.count < lineLimit else { return nil }
            var end = start
            while end < bytes.count, bytes[end] != 10, bytes[end] != 13 {
                end += 1
                if end - start > lineByteLimit { return nil }
            }
            var next = end
            let ending: String
            if end == bytes.count { ending = "No line ending" }
            else if bytes[end] == 10 { next += 1; ending = "LF" }
            else if end + 1 < bytes.count, bytes[end + 1] == 10 { next += 2; ending = "CRLF" }
            else { next += 1; ending = "CR" }
            lines.append(Line(bytes: Data(bytes[start..<next]), text: String(decoding: bytes[start..<end], as: UTF8.self),
                              ending: ending))
            start = next
        }
        return lines
    }

    private static func diff(_ old: [Line], _ new: [Line]) throws -> [Change] {
        // Intern exact bytes once so the bounded longest-common-subsequence table compares integers,
        // even when the same long line occurs hundreds of times.
        var keys: [Data: Int] = [:]
        func intern(_ line: Line) -> Int {
            if let key = keys[line.bytes] { return key }
            let key = keys.count
            keys[line.bytes] = key
            return key
        }
        let a = old.map(intern)
        let b = new.map(intern)
        let stride = b.count + 1
        var matches = [UInt16](repeating: 0, count: (a.count + 1) * stride)
        for i in a.indices.reversed() {
            try Task.checkCancellation()
            for j in b.indices.reversed() {
                let index = i * stride + j
                matches[index] = a[i] == b[j]
                    ? 1 + matches[index + stride + 1]
                    : max(matches[index + stride], matches[index + 1])
            }
        }

        var result: [Change] = []
        var startA = 0, startB = 0
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] {
                try appendChanges(startA..<i, startB..<j)
                i += 1
                j += 1
                startA = i
                startB = j
            } else if i < a.count, j == b.count || matches[(i + 1) * stride + j] >= matches[i * stride + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        try appendChanges(startA..<i, startB..<j)
        return result

        func appendChanges(_ a: Range<Int>, _ b: Range<Int>) throws {
            for offset in 0..<max(a.count, b.count) {
                try Task.checkCancellation()
                let i = a.lowerBound + offset, j = b.lowerBound + offset
                result.append(change(i < a.upperBound ? old[i] : nil, j < b.upperBound ? new[j] : nil, i + 1, j + 1))
            }
        }
    }

    private static func change(_ a: Line?, _ b: Line?, _ i: Int, _ j: Int) -> Change {
        let before = Array(a?.text ?? "")
        let after = Array(b?.text ?? "")
        let length = min(before.count, after.count)
        var prefix = 0, suffix = 0
        while prefix < length, before[prefix].utf8.elementsEqual(after[prefix].utf8) { prefix += 1 }
        while prefix + suffix < length, before[before.count - 1 - suffix].utf8.elementsEqual(after[after.count - 1 - suffix].utf8) {
            suffix += 1
        }
        let changedEnding = a?.ending != b?.ending
        let sameGlyphs = a?.text == b?.text && prefix < length

        func describe(_ line: Line, _ chars: [Character], _ number: Int) -> LineChange {
            let changed = String(chars.dropFirst(prefix).dropLast(suffix))
            var notes: [String] = []
            if sameGlyphs {
                notes.append(changed.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " "))
            }
            if changedEnding { notes.append(line.ending) }
            let visible: String
            if !changed.isEmpty, changed.allSatisfy({ $0 == " " }) {
                visible = changed
                notes.append(changed.count == 1 ? "1 space" : "\(changed.count) spaces")
            } else {
                // In a changed span, make format characters such as a BOM or zero-width space visible.
                visible = FormattedPayload.visibleText(changed).unicodeScalars.map {
                    switch $0.properties.generalCategory {
                    case .format, .lineSeparator, .paragraphSeparator:
                        "\\u{" + String($0.value, radix: 16, uppercase: true) + "}"
                    default:
                        String($0)
                    }
                }.joined()
            }
            return LineChange(number: number, prefix: FormattedPayload.visibleText(String(chars.prefix(prefix))),
                              changed: visible, suffix: FormattedPayload.visibleText(String(chars.suffix(suffix))),
                              note: notes.isEmpty ? nil : notes.joined(separator: " · "))
        }

        return Change(original: a.map { describe($0, before, i) }, replay: b.map { describe($0, after, j) })
    }
}
