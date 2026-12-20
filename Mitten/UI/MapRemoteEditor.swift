import SwiftUI

struct MapRemoteDraft: Identifiable {
    let id: UUID
    let app: String?
    let appTitle: String
    let port: UInt16?
    let executablePath: String?
    var target: RuleMatchDraft { didSet { reviewedForwarding = nil } }
    var destination: String { didSet { reviewedForwarding = nil } }
    var destinationPath: String { didSet { reviewedForwarding = nil } }
    var enabled: Bool { didSet { if !enabled { reviewedForwarding = nil } } }
    private var reviewedForwarding: SavedRule?

    /// The consent is tied to the validated rule the user saw, including its scope, match, origin and optional path.
    var forwardingReviewed: Bool {
        get {
            guard let reviewedForwarding, var candidate = try? configuredRule() else { return false }
            candidate.enabled = true
            return SavedRuleConfirmation(saved: candidate, active: reviewedForwarding).isCurrent
        }
        set {
            reviewedForwarding = newValue && target.isPattern ? (try? configuredRule()) : nil
        }
    }

    init(id: UUID = UUID(), app: String?, appTitle: String, port: UInt16?, match: SavedRule.Match,
         destination: String = "", destinationPath: String = "", enabled: Bool = false,
         executablePath: String? = nil) {
        self.id = id
        self.app = app
        self.appTitle = appTitle
        self.port = port
        self.executablePath = executablePath
        var target = RuleMatchDraft(match)
        // A localhost pattern must name the port of its existing capture grant, even if it is a default port.
        if !target.isPattern, let port { target.port = String(port) }
        self.target = target
        self.destination = destination
        self.destinationPath = destinationPath
        self.enabled = enabled
    }

    func configuredRule() throws -> SavedRule {
        let match = target.isPattern ? try target.savedMatch() : SavedRule.Match.exact(method: target.method, url: target.url)
        guard let destination = destinationOrigin else {
            throw ReplayProblem(message: "Enter an HTTP or HTTPS origin with an optional port.")
        }
        let path = MapRemotePath(destinationPath)
        guard destinationPath.isEmpty || path != nil else {
            throw ReplayProblem(message: "Enter a valid escaped destination path or leave it blank.")
        }
        try MapRemoteOrigin.validate(match: match, port: port, destination: destination)
        return makeRule(match: match, destination: destination, path: path)
    }

    var requiresForwardingReview: Bool { target.isPattern && enabled && !forwardingReviewed }

    func savedRule() throws -> SavedRule {
        var rule = try configuredRule()
        guard !requiresForwardingReview else {
            throw ReplayProblem(message: "Review the forwarding scope and destination before enabling this pattern.")
        }
        rule.enabled = enabled
        return rule
    }

    private func makeRule(match: SavedRule.Match, destination: MapRemoteOrigin, path: MapRemotePath?) -> SavedRule {
        let action = SavedRule.Action.mapRemote(origin: destination, destinationPath: path)
        if let executablePath {
            return SavedRule(id: id, executablePath: executablePath, match: match, action: action)
        } else if let app {
            return SavedRule(id: id, app: app, localhostPort: port, match: match, action: action)
        } else {
            return SavedRule(id: id, anyAppMatch: match, action: action)
        }
    }

    var destinationOrigin: MapRemoteOrigin? {
        MapRemoteOrigin(destination.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var originalQuerySuffix: String {
        let bytes = target.url.utf8
        guard !target.isPattern, let delimiter = bytes.firstIndex(of: 0x3F) else { return "" }
        return String(decoding: bytes[delimiter...], as: UTF8.self)
    }

    var originalPathAndQuery: String {
        guard !target.isPattern, let scheme = target.url.range(of: "://"),
              let path = target.url[scheme.upperBound...].firstIndex(of: "/") else { return "" }
        return String(target.url[path...])
    }

    var mayMatchHTTPS: Bool {
        if target.isPattern { return target.scheme.isEmpty || target.scheme == "https" }
        return target.url.hasPrefix("https://")
    }

    /// Approval must distinguish a real control character from the literal text of its escape.
    /// Preserve the original bytes for matching; only the human-readable review changes.
    static func reviewText(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            let properties = scalar.properties
            if scalar == "\\" {
                result += "\\\\"
            } else if properties.isDefaultIgnorableCodePoint ||
                        [.control, .format, .lineSeparator, .paragraphSeparator].contains(properties.generalCategory) {
                result += String(format: scalar.value <= 0xffff ? "\\u%04X" : "\\U%08X", scalar.value)
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    var scopeDescription: String {
        if let executablePath { return MapRemoteDraft.reviewText(executablePath) }
        if let port { return "\(MapRemoteDraft.reviewText(appTitle)) · Approved localhost port \(port)" }
        return MapRemoteDraft.reviewText(appTitle)
    }
}

struct MapRemoteEditor: View {
    static let sourceRequirement = "Use a dedicated HTTP(S) port. Connections on this port that wait for a server greeting will stall while the rule is enabled."

    @State var draft: MapRemoteDraft
    let capture: CaptureSession
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: SavedMockBodyStore.Snapshot?
    @State private var problem: String?
    @State private var saving = false

    init(draft: MapRemoteDraft, capture: CaptureSession) {
        _draft = State(initialValue: draft)
        self.capture = capture
        _snapshot = State(initialValue: capture.savedRuleSnapshot)
    }

    var body: some View {
        let result = Result { try draft.configuredRule() }
        let rule = try? result.get()
        let destination = draft.destinationOrigin
        let path = MapRemotePath(draft.destinationPath)
        let validPath = draft.destinationPath.isEmpty || path != nil
        let canEnable = rule.map(capture.canEnableRule) == true
        SheetScaffold(title: "Map Remote", subtitle: draft.scopeDescription) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    RuleMatchFields(target: $draft.target)
                    if draft.target.isPattern {
                        SheetNote("A blank method matches any method. A blank port uses the scheme’s default. All query strings match.")
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        FieldLabel("Destination origin")
                        TextField("Destination origin", text: $draft.destination, prompt: Text("https://dev.example.com:8443"))
                            .lineField()
                            .accessibilityIdentifier("map-remote-destination")
                        if let destination, destination.url != draft.destination {
                            SheetNote("Saved as \(destination.url)", systemImage: "arrow.turn.down.right")
                        } else if destination == nil, !draft.destination.isEmpty {
                            SheetNote.problem("Enter an HTTP or HTTPS origin with an optional port.")
                        }
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        FieldLabel("Destination path", hint: "optional")
                        TextField("Destination path", text: $draft.destinationPath, prompt: Text("/dev/a%2Fb"))
                            .lineField()
                            .accessibilityIdentifier("map-remote-destination-path")
                        if validPath {
                            SheetNote("Leave blank to preserve the original escaped path, or enter / for the root. The original query is forwarded byte for byte.")
                        } else {
                            SheetNote.problem("Enter an escaped path starting with one /. Use escapes such as %20 for spaces and %C3%A9 for Unicode. Maximum \(MapRemotePath.byteLimit) bytes.")
                        }
                    }
                    if let destination, validPath, let rule {
                        forwardingDetails(rule: rule, destination: destination, path: path)
                    } else if destination != nil, validPath, case .failure(let error) = result {
                        SheetNote.problem(error.localizedDescription)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        if !draft.target.isPattern, destination?.scheme == .http, draft.mayMatchHTTPS {
                            downgradeWarning
                        }
                        SheetNote("The destination receives the original request method, body, custom headers and raw query, which may contain sensitive data. Mitten removes authorization, cookies and the referrer.",
                                  systemImage: "lock.shield")
                        if draft.port != nil {
                            SheetNote(Self.sourceRequirement, systemImage: "exclamationmark.circle")
                        } else {
                            SheetNote("HTTPS sources require an active inspection approval.", systemImage: "info.circle")
                        }
                        SheetNote("Pausing recording leaves enabled mappings active.")
                        if let problem { SheetNote.problem(problem) }
                    }
                }
                .padding(.trailing, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if draft.target.isPattern {
                    if destination?.scheme == .http, draft.mayMatchHTTPS { downgradeWarning }
                    Toggle("I reviewed the scope and destination and approve forwarding all matching requests, including their bodies, custom headers and raw queries.",
                           isOn: $draft.forwardingReviewed)
                        .toggleStyle(.checkbox)
                        .fixedSize(horizontal: false, vertical: true)
                        .disabled(rule == nil)
                        .accessibilityIdentifier("map-remote-forwarding-consent")
                    SheetRule()
                }
                HStack(spacing: 8) {
                    Toggle("Enable after saving", isOn: $draft.enabled)
                        .disabled(!draft.enabled && !canEnable)
                        .accessibilityIdentifier("map-remote-enabled")
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        .buttonStyle(FlatButtonStyle(height: 28))
                    Button("Save Rule") {
                        saving = true
                        Task {
                            defer { saving = false }
                            do { try await capture.saveRule(draft.savedRule(), basedOn: snapshot); dismiss() }
                            catch { problem = error.localizedDescription }
                        }
                    }.keyboardShortcut(.defaultAction)
                        .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
                        .disabled(rule == nil || draft.requiresForwardingReview || (draft.enabled && !canEnable))
                }
            }
        }
        .frame(width: 620, height: 510)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
    }

    private var downgradeWarning: SheetNote {
        SheetNote("Matching HTTPS requests will travel to the destination over cleartext HTTP.",
                  systemImage: "exclamationmark.triangle.fill", tint: Theme.failure)
    }

    private func forwardingDetails(rule: SavedRule, destination: MapRemoteOrigin, path: MapRemotePath?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if draft.target.isPattern {
                FieldLabel("Forwarding scope")
                Text(verbatim: draft.scopeDescription).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(verbatim: MapRemoteDraft.reviewText(rule.match.displayTitle)).font(Theme.mono).foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            FieldLabel("Sends to")
            Group {
                if draft.target.isPattern {
                    Text(verbatim: "\(destination.url)\(path?.escaped ?? " + original escaped path") + original query")
                        .font(Theme.mono).foregroundStyle(Theme.ink)
                } else {
                    let target = path.map { $0.escaped + draft.originalQuerySuffix } ?? draft.originalPathAndQuery
                    Text(URLStyle.attributed(url: destination.url + target)).font(Theme.mono).foregroundStyle(Theme.ink)
                }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.controlFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}
