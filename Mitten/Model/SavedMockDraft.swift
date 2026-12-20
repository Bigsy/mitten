import Foundation

struct RuleMatchDraft: Sendable {
    var isPattern: Bool
    var method: String
    var url: String
    var scheme: String
    var host: String
    var port: String
    var path: String

    init(_ match: SavedRule.Match) {
        switch match {
        case .exact(let method, let url):
            isPattern = false
            self.method = method
            self.url = url
            let parsed = URLComponents(string: url)
            scheme = parsed?.scheme ?? ""
            host = parsed?.encodedHost ?? ""
            port = parsed?.port.map(String.init) ?? ""
            let requestPath = parsed?.percentEncodedPath ?? ""
            path = requestPath.isEmpty ? "/" : requestPath
        case .pattern(let method, let scheme, let host, let port, let path):
            isPattern = true
            self.method = method ?? ""
            url = ""
            self.scheme = scheme?.rawValue ?? ""
            self.host = host
            self.port = port.map(String.init) ?? ""
            self.path = path
        }
    }

    func savedMatch() throws -> SavedRule.Match {
        if isPattern {
            let parsedScheme = SavedRule.Scheme(rawValue: scheme)
            let parsedPort = Int(port)
            guard (scheme.isEmpty || parsedScheme != nil),
                  port.isEmpty || parsedPort.map({ (1...65535).contains($0) }) == true,
                  let key = SavedRule.Match.canonicalRuleHost(host),
                  SavedRule.Match.validPatternPath(path), path.utf8.count <= MessageLimits.url,
                  method.isEmpty || ReplayDraft.token(method), method.utf8.count <= MessageLimits.method else {
                throw ReplayProblem(message: "Enter a host or a wildcard such as *.example.test, and a path with an optional final *.")
            }
            return .pattern(method: method.isEmpty ? nil : method, scheme: parsedScheme,
                            host: key, port: parsedPort, path: path)
        }
        guard ReplayDraft.token(method), method.utf8.count <= MessageLimits.method,
              url.utf8.count <= MessageLimits.url, SavedRule.Match.validExactURL(url),
              let parsed = URLComponents(string: url),
              let scheme = parsed.scheme, SavedRule.Scheme(rawValue: scheme) != nil,
              let host = parsed.encodedHost, !host.isEmpty, parsed.user == nil, parsed.password == nil,
              parsed.fragment == nil else {
            throw ReplayProblem(message: "Enter a method and a complete HTTP or HTTPS URL.")
        }
        return .exact(method: method, url: url)
    }
}

struct SavedMockDraft: Identifiable, Sendable {
    var id: UUID { rule.id }
    let appTitle: String
    /// The rule as opened. Editing keeps its scope, app and localhost port, which decide whether it can be enabled.
    let rule: SavedRule
    var target: RuleMatchDraft
    var conditions: RuleConditions?
    var status: String
    var delay: String
    var headers: String
    var body: String
    var enabled: Bool
    let revision: SavedMockBodyStore.Snapshot.Revision?
    let staged: SavedMockBodyStore.Draft?

    var bodyFile: SavedMockBodyStore.Reference? { rule.action.mockReply?.bodyFile }
    var isReadOnly: Bool { bodyFile?.mode == .readOnly }
    var isWebScoped: Bool { rule.isWebScoped }

    init(flow: TrafficFlow, app: String?, appTitle: String) throws {
        let seed = try ResponseMock.response(from: flow)
        let text = try ResponseMock.previewText(from: flow)
        try self.init(flow: flow, app: app, appTitle: appTitle, reply: seed, text: text)
    }

    init(flow: TrafficFlow, app: String?, appTitle: String, executablePath: String? = nil,
         reply: ResponseMock.Reply,
         text: String, revision: SavedMockBodyStore.Snapshot.Revision? = nil, staged: SavedMockBodyStore.Draft? = nil) throws {
        guard let method = flow.method, let url = flow.copyableURL else {
            throw ReplayProblem(message: "The response’s request target is unavailable.")
        }
        let match = SavedRule.Match.exact(method: method, url: url)
        var rule: SavedRule
        if let executablePath {
            rule = SavedRule(executablePath: executablePath, match: match, action: .mock(reply: reply))
        } else if let app {
            rule = SavedRule(app: app, localhostPort: SavedRule.localhostPort(for: flow.destination),
                             match: match, action: .mock(reply: reply))
        } else {
            rule = SavedRule(anyAppMatch: match, action: .mock(reply: reply))
        }
        if let destination = flow.destination { rule.rememberDestination(destination) }
        rule.enabled = true
        try self.init(rule: rule, appTitle: appTitle, text: text, revision: revision, staged: staged)
    }

    init(rule: SavedRule, appTitle: String, text: String? = nil, revision: SavedMockBodyStore.Snapshot.Revision? = nil,
         staged: SavedMockBodyStore.Draft? = nil) throws {
        guard case .mock(let reply) = rule.action else { throw ReplayProblem(message: "This rule is not a response mock.") }
        self.revision = revision
        self.staged = staged
        self.rule = rule
        self.appTitle = appTitle
        enabled = rule.enabled
        status = String(reply.status)
        delay = reply.delayMs.map(String.init) ?? ""
        headers = Header.lines(reply.headers)
        body = text ?? reply.body ?? ""
        target = RuleMatchDraft(rule.match)
        conditions = rule.conditions
    }

    func savedRule() throws -> SavedRule {
        var next = rule
        next.match = try target.savedMatch()
        if rule.match.route != next.match.route { next.clearDestinations() }
        let reply = try ResponseMock.reply(status: status, headers: headers, body: body, method: target.method, delay: delay,
                                           readOnlyFile: isReadOnly ? bodyFile : nil)
        if isReadOnly {
            let original = rule.action.mockReply?.headers ?? []
            let contentTypes = original.filter { $0.name.lowercased() == "content-type" }
            let enteredTypes = reply.headers.filter { $0.name.lowercased() == "content-type" }
            let whitespace = CharacterSet(charactersIn: " \t")
            guard contentTypes.map({ $0.value.trimmingCharacters(in: whitespace) }) == enteredTypes.map(\.value) else {
                throw ReplayProblem(message: "Keep the captured Content-Type for an unedited body.")
            }
            var captured = contentTypes.makeIterator()
            let headers = reply.headers.map { $0.name.lowercased() == "content-type" ? captured.next() ?? $0 : $0 }
            next.action = .mock(reply: .init(status: reply.status, headers: headers, body: nil,
                                            bodyFile: reply.bodyFile, delayMs: reply.delayMs))
        } else {
            next.action = .mock(reply: reply)
        }
        next.conditions = conditions
        next.enabled = enabled
        try next.validateConditions()
        return next
    }
}
