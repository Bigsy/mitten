import Foundation

struct FormattedPayload: Equatable, Sendable {
    enum Highlight: Sendable { case key, string, literal }
    struct Token: Equatable, Sendable {
        let kind: Highlight
        let offset: Int
        let length: Int
    }
    let string: String
    var tokens: [Token] = []
    /// UTF-16 offsets of the paragraph separators `forDisplay` inserted. Copying leaves them out.
    var breaks: [Int] = []

    /// TextKit lays out and draws a paragraph as a unit, so one line of megabytes (minified JSON, a long
    /// string value) stalls the main thread. For display, longer lines are cut into paragraphs of at most
    /// this many UTF-16 units.
    static let displayLineLimit = 2_000

    /// Highlighted lexemes in one pane. Each becomes an attribute run in the text view.
    static let tokenLimit = 65_536
    /// Indentation can make deeply nested JSON much longer than its source. Beyond this, plain text.
    static let outputLimit = 16 * 1024 * 1024

    /// For tests: the panes call `inspect`.
    static func format(_ body: BodyPreview, raw: Bool, mime: String? = nil) -> Self {
        format(text: body.text ?? "", whole: body.truncated != true, raw: raw, mime: mime ?? body.mime)
    }

    /// Format a whole JSON value unless the Raw view is on or the media type declares EDN.
    /// Plain display escapes invisible and direction-changing characters. For tests: the panes call `inspect`.
    static func format(text: String, whole: Bool, raw: Bool, mime: String? = nil,
                       tokenLimit: Int = FormattedPayload.tokenLimit) -> Self {
        inspect(text: text, whole: whole, raw: raw, mime: mime, tokenLimit: tokenLimit).payload
    }

    static func inspect(text: String, whole: Bool, raw: Bool, mime: String?, tokenLimit: Int = FormattedPayload.tokenLimit)
        -> (payload: Self, jsonProblem: JSONFormatter.Problem?) {
        guard !Task.isCancelled else { return (Self(string: ""), .cancelled) }
        var problem = JSONFormatter.Problem.invalid
        if !raw, whole, mime != "application/edn" {
            switch JSONFormatter.parse(text, tokenLimit: tokenLimit, outputLimit: outputLimit) {
            case .success(let pretty):
                return (Self(string: String(decoding: pretty.output, as: UTF8.self), tokens: pretty.tokens), nil)
            case .failure(let failure): problem = failure
            }
        }
        return (Self(string: visibleText(text, multiline: true)), problem)
    }

    /// The payload with every line longer than `limit` cut into paragraphs by inserting U+2029, at a comma or
    /// space in the last tenth of the line where there is one. Tokens move with the text; `breaks` records
    /// where the separators went, so a copy can leave them out.
    func forDisplay(limit: Int = displayLineLimit) -> Self {
        let units = Array(string.utf16)
        var lineStart = 0
        var cuts: [Int] = []
        var index = 0
        while index < units.count {
            if units[index] == 10 {
                lineStart = index + 1
            } else if index - lineStart >= limit {
                var cut = index
                for candidate in stride(from: index, to: max(lineStart + 1, index - limit / 10), by: -1)
                where units[candidate - 1] == 44 || units[candidate - 1] == 32 {
                    cut = candidate
                    break
                }
                // Never between the halves of a surrogate pair.
                if (0xDC00...0xDFFF).contains(units[cut]) { cut -= 1 }
                cuts.append(cut)
                lineStart = cut
            }
            index += 1
            if index & 0xFFFF == 0, Task.isCancelled { return self }
        }
        guard !cuts.isEmpty else { return self }
        var output: [UInt16] = []
        output.reserveCapacity(units.count + cuts.count)
        var breaks: [Int] = []
        var previous = 0
        for cut in cuts {
            output.append(contentsOf: units[previous..<cut])
            breaks.append(output.count)
            output.append(0x2029)
            previous = cut
        }
        output.append(contentsOf: units[previous...])
        var moved: [Token] = []
        moved.reserveCapacity(tokens.count)
        var before = 0
        for token in tokens {
            let shifted = DisplayBreaks.shift(offset: token.offset, length: token.length, cuts: cuts, before: &before)
            moved.append(Token(kind: token.kind, offset: shifted.offset, length: shifted.length))
        }
        return Self(string: String(decoding: output, as: UTF16.self), tokens: moved, breaks: breaks)
    }

    /// The text in `range` of the displayed string without the separators `forDisplay` inserted.
    func original(in range: NSRange) -> String {
        let text = string as NSString
        guard !breaks.isEmpty else { return text.substring(with: range) }
        var result = ""
        var start = range.location
        let end = NSMaxRange(range)
        var index = breaks.firstIndex { $0 >= range.location } ?? breaks.count
        while index < breaks.count && breaks[index] < end {
            result += text.substring(with: NSRange(location: start, length: breaks[index] - start))
            start = breaks[index] + 1
            index += 1
        }
        return result + text.substring(with: NSRange(location: start, length: end - start))
    }

    /// Finds the first case-insensitive match in the raw source and maps it into the displayed text.
    func firstRawMatch(of term: String, in text: String) -> NSRange? {
        guard !term.isEmpty, !Task.isCancelled else { return nil }
        let source = text as NSString
        let match = source.range(of: term, options: .caseInsensitive)
        guard match.location != NSNotFound, !Task.isCancelled else { return nil }
        let offset: Int
        let length: Int
        if string.utf16.count - breaks.count == source.length {
            offset = match.location
            length = match.length
        } else {
            // Search the source so a literal backslash escape never matches an escaped control character.
            offset = Self.visibleText(source.substring(to: match.location), multiline: true).utf16.count
            length = Self.visibleText(source.substring(with: match), multiline: true).utf16.count
        }
        let cuts = breaks.enumerated().map { $0.element - $0.offset }
        var before = 0
        let shifted = DisplayBreaks.shift(offset: offset, length: length, cuts: cuts, before: &before)
        return NSRange(location: shifted.offset, length: shifted.length)
    }
}

/// Validated JSON lexemes as UTF-16 ranges of the source text, for HAR redaction
/// (Mitten/Model/HARExport.swift). The inspector formats with `JSONFormatter`.
enum JSONLexemes {
    static func validated(in text: String) -> [NSTextCheckingResult]? {
        guard likelySafeNesting(text),
              (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) != nil else { return nil }
        let source = text as NSString
        let matches = jsonLexemes.matches(in: text, range: NSRange(location: 0, length: source.length))
        var offset = 0
        for match in matches {
            let gap = NSRange(location: offset, length: match.range.location - offset)
            if gap.length > 0, !source.substring(with: gap).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
            offset = NSMaxRange(match.range)
        }
        guard source.substring(from: offset).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return matches
    }

    private static let jsonLexemes = try! NSRegularExpression(
        pattern: #"("(?:[^"\\]|\\.)*")|[{}\[\],:]|[^{}\[\],:"\x20\t\r\n]+"#
    )

    private static func likelySafeNesting(_ value: String) -> Bool {
        var inString = false
        var escaped = false
        var depth = 0
        for byte in value.utf8 {
            if escaped {
                escaped = false
            } else if inString && byte == 92 {
                escaped = true
            } else if byte == 34 {
                inString.toggle()
            } else if !inString {
                if byte == 123 || byte == 91 { depth += 1 }
                if byte == 125 || byte == 93 { depth -= 1 }
                if depth > JSONLimits.depth { return false }
            }
        }
        return true
    }
}

/// Display line breaks cut long lines into paragraphs. A range in the source text moves by the cuts before it
/// and grows by one for each cut inside it.
enum DisplayBreaks {
    /// `cuts` are sorted source offsets. `before` is a cursor into them that only moves forward, so ranges must
    /// come in order of their start.
    static func shift(offset: Int, length: Int, cuts: [Int], before: inout Int) -> (offset: Int, length: Int) {
        while before < cuts.count && cuts[before] <= offset { before += 1 }
        var end = before
        while end < cuts.count && cuts[end] < offset + length { end += 1 }
        return (offset + before, length + end - before)
    }
}
