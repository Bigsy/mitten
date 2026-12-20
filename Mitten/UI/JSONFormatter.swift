import Foundation

/// Pretty-prints JSON in one pass over its UTF-8 bytes, validating as it goes, and records highlight
/// tokens as UTF-16 ranges of the output. It replaces a regular expression formatter that gave up at
/// 128 KiB of output. The layout matches it: two spaces per level, a line per member and element, empty
/// containers kept as `{}` and `[]`, and lexemes copied as written, with `visibleText`'s escapes.
enum JSONFormatter {
    static let depthLimit = JSONLimits.depth

    enum Problem: Error, Equatable {
        case invalid, limit, cancelled
    }

    /// The formatted value, or nil when `text` is not exactly one JSON value (surrounding whitespace
    /// allowed), nests deeper than 64 levels, would format beyond `outputLimit` bytes, or the task is
    /// cancelled. Only the first `tokenLimit` lexemes are highlighted. For tests: the panes call `inspect`.
    static func format(_ text: String, tokenLimit: Int = FormattedPayload.tokenLimit,
                       outputLimit: Int = FormattedPayload.outputLimit) -> FormattedPayload? {
        guard let printed = try? parse(text, tokenLimit: tokenLimit, outputLimit: outputLimit).get() else { return nil }
        return FormattedPayload(string: String(decoding: printed.output, as: UTF8.self), tokens: printed.tokens)
    }

    static func find(_ name: String, in text: String, displayBreaks: [Int]) -> JSONFieldMatches? {
        try? parse(text, tokenLimit: 0, outputLimit: FormattedPayload.outputLimit,
                   name: name, displayBreaks: displayBreaks).get().matches
    }

    struct Printed {
        var output: [UInt8]
        var tokens: [FormattedPayload.Token]
        var matches: JSONFieldMatches?
    }

    static func parse(_ text: String, tokenLimit: Int, outputLimit: Int, name: String? = nil,
                                  displayBreaks: [Int] = []) -> Result<Printed, Problem> {
        var text = text
        return text.withUTF8 { bytes in
            var printer = Printer(input: bytes, tokenLimit: tokenLimit, outputLimit: outputLimit,
                                  fields: name.map { FieldCollector(name: $0) })
            let valid = printer.document()
            if Task.isCancelled { return .failure(.cancelled) }
            if printer.tooDeep || printer.output.count > outputLimit { return .failure(.limit) }
            guard valid else { return .failure(.invalid) }
            let matches = printer.fields?.matches(in: bytes, displayBreaks: displayBreaks)
            if Task.isCancelled { return .failure(.cancelled) }
            return .success(Printed(output: printer.output, tokens: printer.tokens, matches: matches))
        }
    }

    private struct FieldCollector {
        enum Segment {
            case key(Range<Int>), index(Int)
        }

        struct Match {
            let ancestors: [Segment]
            let range: NSRange
            let line: Int
        }

        let name: String
        var ancestors: [Segment] = []
        var retained: [Match] = []
        var count = 0

        mutating func record(_ lexeme: Slice<UnsafeBufferPointer<UInt8>>, escaped: Bool, range: NSRange, line: Int) {
            let matches = escaped ? Self.decode(lexeme)?.utf8.elementsEqual(name.utf8) == true
                : lexeme.dropFirst().dropLast().elementsEqual(name.utf8)
            guard matches else { return }
            count += 1
            if retained.count < JSONFieldMatches.limit {
                retained.append(Match(ancestors: ancestors, range: range, line: line))
            }
        }

        func matches(in bytes: UnsafeBufferPointer<UInt8>, displayBreaks: [Int]) -> JSONFieldMatches {
            guard count > 0 else { return JSONFieldMatches(matches: [], count: 0) }
            // The same long ancestor can belong to every match. Quote each source key once and share
            // its String storage across paths. Keep at most 256 paths of up to 64 components.
            var quotedKeys: [Range<Int>: String] = [:]
            let matchedKey = Self.quote(name)
            let cuts = displayBreaks.enumerated().map { $0.element - $0.offset }
            var before = 0
            var retainedMatches: [JSONFieldMatches.Match] = []
            for match in retained {
                guard !Task.isCancelled else { break }
                var segments = match.ancestors.map { segment in
                    switch segment {
                    case .index(let index): return "[\(index)]"
                    case .key(let range):
                        if let quoted = quotedKeys[range] { return quoted }
                        let raw = bytes[range]
                        let quoted = Self.decode(raw).map(Self.quote) ?? "[" + String(decoding: raw, as: UTF8.self) + "]"
                        quotedKeys[range] = quoted
                        return quoted
                    }
                }
                segments.append(matchedKey)
                let shifted = DisplayBreaks.shift(offset: match.range.location, length: match.range.length,
                                                  cuts: cuts, before: &before)
                retainedMatches.append(.init(segments: segments, line: match.line,
                                             range: NSRange(location: shifted.offset, length: shifted.length)))
            }
            return JSONFieldMatches(matches: retainedMatches, count: count)
        }

        private static func decode(_ lexeme: Slice<UnsafeBufferPointer<UInt8>>) -> String? {
            try? JSONDecoder().decode(String.self, from: Data(lexeme))
        }

        private static func quote(_ key: String) -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let quoted = String(decoding: try! encoder.encode(key), as: UTF8.self)
            return "[" + FormattedPayload.visibleText(quoted)
                .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
                .replacingOccurrences(of: "\u{2029}", with: "\\u2029") + "]"
        }
    }

    private struct Printer {
        let input: UnsafeBufferPointer<UInt8>
        let tokenLimit: Int
        let outputLimit: Int
        var position = 0
        var output: [UInt8] = []
        var utf16 = 0
        var tokens: [FormattedPayload.Token] = []
        var fields: FieldCollector?
        var depth = 0
        var line = 1
        var tooDeep = false
        var nextCancellationCheck = 1 << 16

        init(input: UnsafeBufferPointer<UInt8>, tokenLimit: Int, outputLimit: Int, fields: FieldCollector?) {
            self.input = input
            self.tokenLimit = tokenLimit
            self.outputLimit = outputLimit
            self.fields = fields
            output.reserveCapacity(min(outputLimit, input.count + input.count / 2 + 64))
        }

        mutating func document() -> Bool {
            guard !Task.isCancelled else { return false }
            skipSpace()
            // A leading UTF-8 byte order mark, which RFC 8259 lets a parser ignore, stays in the text as the
            // regular expression formatter kept it.
            if position + 3 <= input.count, input[position] == 0xEF, input[position + 1] == 0xBB, input[position + 2] == 0xBF {
                position += 3
                lexeme(position - 3, .literal)
                skipSpace()
            }
            guard value() else { return false }
            skipSpace()
            return position == input.count
        }

        private mutating func value() -> Bool {
            guard position < input.count, output.count <= outputLimit, checkCancellation() else { return false }
            switch input[position] {
            case 123: return container(close: 125)
            case 91: return container(close: 93)
            case 34: return string(.string)
            case 116: return literal("true")
            case 102: return literal("false")
            case 110: return literal("null")
            default: return number()
            }
        }

        @inline(__always)
        private mutating func checkCancellation() -> Bool {
            if position >= nextCancellationCheck {
                if Task.isCancelled { return false }
                nextCancellationCheck = position + (1 << 16)
            }
            return true
        }

        private mutating func container(close: UInt8) -> Bool {
            // Every opening bracket counts toward the limit, an empty container's too.
            guard depth < JSONFormatter.depthLimit else {
                tooDeep = true
                return false
            }
            emit(input[position])
            position += 1
            skipSpace()
            if position < input.count, input[position] == close {
                emit(close)
                position += 1
                return true
            }
            depth += 1
            var index = 0
            while true {
                newline()
                var segment = FieldCollector.Segment.index(index)
                if close == 125 {
                    let start = position
                    guard position < input.count, input[position] == 34, string(.key) else { return false }
                    segment = .key(start..<position)
                    skipSpace()
                    guard position < input.count, input[position] == 58 else { return false }
                    position += 1
                    emit(58)
                    emit(32)
                    skipSpace()
                }
                fields?.ancestors.append(segment)
                guard value() else { return false }
                fields?.ancestors.removeLast()
                skipSpace()
                guard position < input.count else { return false }
                if input[position] == 44 {
                    emit(44)
                    position += 1
                    index += 1
                    skipSpace()
                    continue
                }
                guard input[position] == close else { return false }
                position += 1
                depth -= 1
                newline()
                emit(close)
                return true
            }
        }

        /// A string lexeme, copied as written. Raw control characters are invalid, escapes must be
        /// JSON's, and a `\u` surrogate must be one half of a pair.
        private mutating func string(_ kind: FormattedPayload.Highlight) -> Bool {
            let start = position
            position += 1
            var expectLow = false
            var escapedKey = false
            while position < input.count {
                guard checkCancellation() else { return false }
                let byte = input[position]
                if byte == 34 {
                    guard !expectLow else { return false }
                    position += 1
                    let offset = utf16
                    lexeme(start, kind)
                    if kind == .key {
                        fields?.record(input[start..<position], escaped: escapedKey,
                                       range: NSRange(location: offset, length: utf16 - offset), line: line)
                    }
                    return true
                }
                if byte < 0x20 { return false }
                if byte == 92 {
                    escapedKey = true
                    guard position + 1 < input.count else { return false }
                    let escaped = input[position + 1]
                    if escaped == 117 {
                        guard let unit = hex4(position + 2) else { return false }
                        if expectLow {
                            guard (0xDC00...0xDFFF).contains(unit) else { return false }
                            expectLow = false
                        } else if (0xD800...0xDBFF).contains(unit) {
                            expectLow = true
                        } else if (0xDC00...0xDFFF).contains(unit) {
                            return false
                        }
                        position += 6
                        continue
                    }
                    guard !expectLow, [34, 92, 47, 98, 102, 110, 114, 116].contains(escaped) else { return false }
                    position += 2
                    continue
                }
                guard !expectLow else { return false }
                position += 1
            }
            return false
        }

        private func hex4(_ at: Int) -> Int? {
            guard at + 4 <= input.count else { return nil }
            var value = 0
            for index in at..<(at + 4) {
                guard let digit = JSONBytes.hexDigit(input[index]) else { return nil }
                value = value << 4 | Int(digit)
            }
            return value
        }

        private mutating func number() -> Bool {
            let start = position
            if position < input.count, input[position] == 45 { position += 1 }
            guard position < input.count else { return false }
            if input[position] == 48 {
                position += 1
            } else if (49...57).contains(input[position]) {
                guard digits() else { return false }
            } else {
                return false
            }
            if position < input.count, input[position] == 46 {
                position += 1
                guard digits() else { return false }
            }
            if position < input.count, input[position] == 101 || input[position] == 69 {
                position += 1
                if position < input.count, input[position] == 43 || input[position] == 45 { position += 1 }
                guard digits() else { return false }
            }
            lexeme(start, .literal)
            return true
        }

        private mutating func digits() -> Bool {
            let start = position
            while position < input.count, (48...57).contains(input[position]) {
                guard checkCancellation() else { return false }
                position += 1
            }
            return position > start
        }

        private mutating func literal(_ word: StaticString) -> Bool {
            let count = word.utf8CodeUnitCount
            guard position + count <= input.count else { return false }
            let expected = UnsafeBufferPointer(start: word.utf8Start, count: count)
            for index in 0..<count where input[position + index] != expected[index] { return false }
            let start = position
            position += count
            lexeme(start, .literal)
            return true
        }

        private mutating func lexeme(_ start: Int, _ kind: FormattedPayload.Highlight) {
            let offset = utf16
            VisibleBytes.append(input[start..<position], multiline: false, to: &output, utf16: &utf16)
            if tokens.count < tokenLimit {
                tokens.append(.init(kind: kind, offset: offset, length: utf16 - offset))
            }
        }

        private mutating func skipSpace() {
            while position < input.count {
                guard checkCancellation() else { return }
                guard JSONBytes.isWhitespace(input[position]) else { return }
                position += 1
            }
        }

        private mutating func newline() {
            line += 1
            output.append(10)
            output.append(contentsOf: repeatElement(32, count: depth * 2))
            utf16 += 1 + depth * 2
        }

        private mutating func emit(_ byte: UInt8) {
            output.append(byte)
            utf16 += 1
        }
    }
}

struct JSONFieldMatches: Equatable, Sendable {
    static let limit = 256

    struct Match: Equatable, Sendable {
        fileprivate let segments: [String]
        let line: Int
        let range: NSRange

        var path: String { "$" + segments.joined() }
    }

    let matches: [Match]
    let count: Int
}
