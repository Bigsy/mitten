import Foundation

/// A command for macOS zsh. Constructing it never starts a process or sends traffic.
struct CurlCommand: Sendable {
    let text: String

    init(_ input: ReplayInput, from spool: BodySpool?) throws {
        try input.validate(.curl)
        let request = try input.draft.validated()
        var body = Data(input.body.utf8)
        if input.wire != nil {
            let reader = try input.open(from: spool)
            for index in 0..<reader.chunkCount { body.append(try ReplayInput.readChunk(reader, index)) }
        }
        let headers = request.allHTTPHeaderFields ?? [:]
        // --disable must be first: a user's curlrc must not add URLs, redirects or data.
        var arguments = ["/usr/bin/curl", "--disable", "--globoff", "--path-as-is"]
        if input.method == "HEAD" { arguments.append("--head") }
        arguments += ["--request", Self.quote(input.method)]
        for name in headers.keys.sorted() {
            let value = headers[name]!
            // A bare colon removes a curl header; a semicolon sends an empty value.
            let line = value.isEmpty ? name + ";" : name + ": " + value
            arguments += ["--header", Self.headerQuote(line)]
        }
        for name in ["Accept", "User-Agent", "Content-Type"]
            where request.value(forHTTPHeaderField: name) == nil {
            arguments += ["--header", Self.quote(name + ":")]
        }
        var prefix = ""
        if !body.isEmpty {
            // stdin preserves NULs, CR/LF and trailing newlines. Base64 also keeps
            // terminal control characters and shell syntax out of the pasted body.
            prefix = "printf '%s' " + Self.quote(body.base64EncodedString())
                + " | /usr/bin/base64 --decode | "
            arguments += ["--data-binary", "'@-'"]
        } else if ["POST", "PUT", "PATCH"].contains(input.method) || input.framedEmpty {
            // --request alone does not ask curl to frame an empty upload. Rebuild
            // the length from the complete body, never from a captured number.
            arguments += ["--header", "'Content-Length: 0'"]
        }
        arguments += ["--url", Self.quote(input.url)]
        text = prefix + arguments.joined(separator: " \\\n  ")
    }

    func copy(using write: (String) -> Bool) throws {
        guard write(text) else {
            throw ReplayProblem(message: "The clipboard changed before the request could be copied. Try Copy as cURL again.")
        }
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func headerQuote(_ value: String) -> String {
        // Captured headers are decoded from Latin-1, not UTF-8. zsh's byte
        // escapes preserve high bytes and tabs without pasting control characters.
        guard value.unicodeScalars.contains(where: { $0.value < 32 || $0.value > 126 }) else {
            return quote(value)
        }
        return "$'" + value.unicodeScalars.map { scalar in
            String(format: "\\%03o", scalar.value)
        }.joined() + "'"
    }
}
