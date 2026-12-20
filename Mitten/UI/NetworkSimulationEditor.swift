import SwiftUI

enum NetworkSimulationPreset: String, CaseIterable, Identifiable {
    case threeG = "3G"
    case fourG = "4G"
    case poorWiFi = "Poor Wi-Fi"
    case offline = "Offline"

    var id: Self { self }

    var simulation: NetworkSimulation {
        switch self {
        case .threeG:
            NetworkSimulation(mode: .shape, latencyMs: 200, uploadBytesPerSecond: 48 * 1_024,
                              downloadBytesPerSecond: 128 * 1_024)
        case .fourG:
            NetworkSimulation(mode: .shape, latencyMs: 50, uploadBytesPerSecond: 1_024 * 1_024,
                              downloadBytesPerSecond: 4_096 * 1_024)
        case .poorWiFi:
            NetworkSimulation(mode: .shape, latencyMs: 350, uploadBytesPerSecond: 64 * 1_024,
                              downloadBytesPerSecond: 256 * 1_024)
        case .offline:
            NetworkSimulation(mode: .offline)
        }
    }
}

struct NetworkSimulationSettingsDraft: Equatable {
    var mode: NetworkSimulation.Mode
    var latency: String
    var upload: String
    var download: String
    var timeout: String
    var attemptLimit: String

    init(_ simulation: NetworkSimulation) {
        mode = simulation.mode
        latency = simulation.latencyMs.map(String.init) ?? ""
        upload = simulation.uploadBytesPerSecond.map(String.init) ?? ""
        download = simulation.downloadBytesPerSecond.map(String.init) ?? ""
        timeout = simulation.timeoutMs.map(String.init) ?? ""
        attemptLimit = simulation.attemptLimit.map(String.init) ?? ""
    }

    func simulation() throws -> NetworkSimulation {
        let value: NetworkSimulation
        let limit = try (mode == .shape ? nil : Self.number(attemptLimit, in: NetworkSimulation.attemptLimitRange,
                                                            label: "Matching requests"))
        switch mode {
        case .shape:
            let latency = try Self.number(latency, in: NetworkSimulation.millisecondsRange, label: "Latency")
            let upload = try Self.number(upload, in: NetworkSimulation.bytesPerSecondRange, label: "Upload cap")
            let download = try Self.number(download, in: NetworkSimulation.bytesPerSecondRange, label: "Download cap")
            guard latency != nil || upload != nil || download != nil else {
                throw ReplayProblem(message: "Enter latency or at least one bandwidth cap.")
            }
            value = NetworkSimulation(mode: .shape, latencyMs: latency, uploadBytesPerSecond: upload,
                                      downloadBytesPerSecond: download)
        case .timeout:
            guard let delay = try Self.number(timeout, in: NetworkSimulation.millisecondsRange, label: "Timeout") else {
                throw ReplayProblem(message: "Enter how long to wait before timing out.")
            }
            value = NetworkSimulation(mode: .timeout, timeoutMs: delay, attemptLimit: limit)
        case .offline, .drop:
            value = NetworkSimulation(mode: mode, attemptLimit: limit)
        }
        try value.validate()
        return value
    }

    private static func number(_ text: String, in range: ClosedRange<Int>, label: String) throws -> Int? {
        guard !text.isEmpty else { return nil }
        guard text.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(text),
              range.contains(number) else {
            throw ReplayProblem(message: "\(label) must be a whole number from \(range.lowerBound) to \(range.upperBound).")
        }
        return number
    }
}

struct NetworkSimulationDraft: Identifiable {
    enum MatchKind: String, CaseIterable, Identifiable {
        case exact = "Exact URL"
        case host = "Host"
        case pattern = "Pattern"

        var id: Self { self }
    }

    let id: UUID
    let isNew: Bool
    private(set) var matchKind: MatchKind
    var exactTarget: RuleMatchDraft
    var patternTarget: RuleMatchDraft {
        didSet { canSeedPattern = false }
    }
    private var canSeedPattern: Bool
    var forExecutable: Bool
    var executablePath: String
    var settings: NetworkSimulationSettingsDraft
    var conditions: RuleConditions?
    var enabled: Bool

    var allowsJSONConditions: Bool { settings.mode != .shape || settings.upload.isEmpty }
    var hasUnsupportedJSONConditions: Bool {
        !allowsJSONConditions && conditions?.items.contains(where: { $0.source == .json }) == true
    }

    init() {
        self.init(match: .pattern(host: "", path: "/*"))
    }

    init?(flow: TrafficFlow, session: String?) {
        guard flow.canSeedSimulation(in: session), let method = flow.method, let url = flow.copyableURL else { return nil }
        let match = SavedRule.Match.exact(method: method, url: url)
        guard (try? RuleMatchDraft(match).savedMatch()) != nil else { return nil }
        self.init(match: match, executablePath: flow.ruleExecutablePath(in: session))
    }

    init?(rule: SavedRule) {
        guard rule.isWebScoped, let simulation = rule.action.simulation else { return nil }
        self.init(id: rule.id, isNew: false, match: rule.match, executablePath: rule.executablePath,
                  simulation: simulation, enabled: rule.enabled, conditions: rule.conditions)
    }

    private init(id: UUID = UUID(), isNew: Bool = true, match: SavedRule.Match, executablePath: String? = nil,
                 simulation: NetworkSimulation = NetworkSimulationPreset.poorWiFi.simulation, enabled: Bool = false,
                 conditions: RuleConditions? = nil) {
        self.id = id
        self.isNew = isNew
        self.executablePath = executablePath ?? ""
        forExecutable = executablePath != nil
        settings = NetworkSimulationSettingsDraft(simulation)
        self.enabled = enabled
        self.conditions = conditions
        switch match {
        case .exact:
            matchKind = .exact
            exactTarget = RuleMatchDraft(match)
            patternTarget = RuleMatchDraft(.pattern(host: "", path: "/*"))
            canSeedPattern = true
        case .pattern(let method, _, let host, _, let path):
            matchKind = method == nil && path == "/*" && !host.hasPrefix("*.") ? .host : .pattern
            exactTarget = RuleMatchDraft(.exact(method: "GET", url: ""))
            patternTarget = RuleMatchDraft(match)
            canSeedPattern = isNew && host.isEmpty
        }
    }

    mutating func selectMatch(_ kind: MatchKind) {
        // Use the exact URL as entered when first moving to a broader match.
        if kind != .exact, matchKind == .exact, canSeedPattern,
           let match = try? exactTarget.savedMatch() {
            var target = RuleMatchDraft(match)
            target.isPattern = true
            patternTarget = target
        }
        matchKind = kind
    }

    func savedRule() throws -> SavedRule {
        var target = matchKind == .exact ? exactTarget : patternTarget
        if matchKind == .host {
            guard !target.host.hasPrefix("*.") else {
                throw ReplayProblem(message: "Use Pattern for a wildcard host.")
            }
            target.method = ""
            target.path = "/*"
        }
        let match = try target.savedMatch()
        let action = SavedRule.Action.simulation(try settings.simulation())
        var rule: SavedRule
        if forExecutable {
            guard SavedRule.validExecutablePath(executablePath) else {
                throw ReplayProblem(message: "Enter the executable’s absolute path.")
            }
            rule = SavedRule(id: id, executablePath: executablePath, match: match, action: action)
        } else {
            rule = SavedRule(id: id, anyAppMatch: match, action: action)
        }
        rule.conditions = conditions
        rule.enabled = enabled
        try rule.validateConditions()
        return rule
    }
}

struct NetworkSimulationEditor: View {
    private enum Profile: Hashable {
        case preset(NetworkSimulationPreset), saved(UUID), custom
    }

    let capture: CaptureSession
    let previewOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: NetworkSimulationDraft
    @State private var profile: Profile
    @State private var profileName = ""
    @State private var profileProblem: String?
    @State private var saving = false
    @State private var saveProblem: String?
    @State private var showsValidation = false
    @State private var snapshot: SavedMockBodyStore.Snapshot?

    init(draft: NetworkSimulationDraft, capture: CaptureSession, previewOnly: Bool = false) {
        self.capture = capture
        self.previewOnly = previewOnly
        _draft = State(initialValue: draft)
        _snapshot = State(initialValue: capture.savedRuleSnapshot)
        let preset = NetworkSimulationPreset.allCases.first {
            NetworkSimulationSettingsDraft($0.simulation) == draft.settings
        }
        _profile = State(initialValue: preset.map(Profile.preset) ?? .custom)
    }

    var body: some View {
        let result = Result { try draft.savedRule() }
        let rule = try? result.get()
        let disablePending = capture.simulationDisablePending(draft.id)
        let canEnable = previewOnly || rule.map(capture.canEnableRule) == true
        SheetScaffold(title: draft.isNew ? "New Network Simulation" : "Edit Network Simulation") {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    matchFields
                    scopeFields
                    SheetRule()
                    profileFields
                    settingsFields
                    if draft.matchKind == .exact {
                        SheetNote("Exact rules save the URL including its query. Avoid entering secrets.", systemImage: "lock.shield")
                    }
                    if let saveProblem { SheetNote.problem(saveProblem) }
                    if showsValidation, !draft.hasUnsupportedJSONConditions, case .failure(let error) = result {
                        SheetNote.problem(error.localizedDescription)
                    }
                    if disablePending {
                        SheetNote("Wait for the engine to confirm this rule is disabled before enabling it again.")
                    } else if draft.enabled && rule != nil && !canEnable {
                        SheetNote("Start eligible live capture to enable this rule.")
                    }
                }
                .padding(.trailing, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
        } footer: {
            Toggle("Enable after saving", isOn: $draft.enabled)
                .disabled(!draft.enabled && !canEnable)
                .help("Simulation applies during eligible live capture. Saved rules reopen disabled.")
                .accessibilityIdentifier("simulation-enabled")
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
            Button(draft.isNew ? "Save Rule" : "Save Changes") {
                guard let rule else { showsValidation = true; return }
                save(rule)
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(FlatButtonStyle(kind: .solid(Theme.purple), height: 28))
            .disabled(previewOnly || (draft.enabled && rule != nil && !canEnable))
        }
        .frame(width: 610, height: draft.settings.mode == .shape ? 480 : 560)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
    }

    private var matchFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                FieldLabel("Request")
                Spacer()
                RequestConditionsButton(conditions: $draft.conditions, allowsJSON: draft.allowsJSONConditions)
                Picker("Request match", selection: Binding(get: { draft.matchKind }, set: { draft.selectMatch($0) })) {
                    ForEach(NetworkSimulationDraft.MatchKind.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("simulation-match")
            }
            if draft.matchKind == .exact {
                RuleMatchFields(target: $draft.exactTarget, showsPicker: false)
            } else {
                RuleMatchFields(target: $draft.patternTarget, showsPicker: false, hostOnly: draft.matchKind == .host)
            }
            if draft.hasUnsupportedJSONConditions {
                SheetNote.problem("Remove the upload cap or the JSON request conditions.")
            }
        }
    }

    private var scopeFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                FieldLabel("Applies to")
                Spacer()
                Picker("Application scope", selection: $draft.forExecutable) {
                    Text("Any App").tag(false)
                    Text("Executable").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("simulation-scope")
            }
            if draft.forExecutable {
                TextField("Executable path", text: $draft.executablePath).lineField()
                    .accessibilityIdentifier("simulation-executable")
            }
        }
    }

    private var profileFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                FieldLabel("Profile")
                Spacer()
                Picker("Profile", selection: Binding(get: { profile }, set: chooseProfile)) {
                    ForEach(NetworkSimulationPreset.allCases) { Text($0.rawValue).tag(Profile.preset($0)) }
                    if !capture.simulationProfiles.isEmpty {
                        Divider()
                        ForEach(capture.simulationProfiles) { Text(verbatim: $0.name).tag(Profile.saved($0.id)) }
                    }
                    Divider()
                    Text("Custom").tag(Profile.custom)
                }
                .labelsHidden()
                .accessibilityIdentifier("simulation-profile")
            }
            if case .custom = profile {
                HStack(spacing: 8) {
                    TextField("Profile name", text: $profileName).lineField(mono: false)
                    Button("Save Profile") { saveProfile() }
                        .buttonStyle(FlatButtonStyle(height: 26))
                        .disabled(previewOnly || profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("Reuse these settings in another rule.")
                }
            } else if case .saved(let id) = profile {
                Button("Remove Profile") {
                    capture.removeSimulationProfile(id)
                    profile = .custom
                }
                .buttonStyle(FlatButtonStyle(kind: .danger, height: 24))
                .disabled(previewOnly)
            }
            if let profileProblem { SheetNote.problem(profileProblem) }
        }
    }

    private var settingsFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                FieldLabel("Effect")
                Spacer()
                Picker("Network effect", selection: setting(\.mode)) {
                    Text("Shape Traffic").tag(NetworkSimulation.Mode.shape)
                    Text("Timeout").tag(NetworkSimulation.Mode.timeout)
                    Text("Offline").tag(NetworkSimulation.Mode.offline)
                    Text("Drop Connection").tag(NetworkSimulation.Mode.drop)
                }
                .labelsHidden()
                .accessibilityIdentifier("simulation-effect")
            }
            switch draft.settings.mode {
            case .shape:
                HStack(spacing: 8) {
                    numberField("Latency", unit: "ms", key: \.latency, prompt: "None")
                    numberField("Upload cap", unit: "B/s", key: \.upload, prompt: "Unlimited")
                    numberField("Download cap", unit: "B/s", key: \.download, prompt: "Unlimited")
                }
                SheetNote("Latency delays the request before it goes upstream. Caps apply independently to each matching exchange.")
            case .timeout:
                numberField("Timeout", unit: "ms", key: \.timeout, prompt: "Required")
                    .frame(maxWidth: 190, alignment: .leading)
                SheetNote("Wait for this duration, then close the HTTP/1 connection or reset the HTTP/2 stream.")
            case .offline:
                SheetNote("Immediately return HTTP 503 from Mitten.")
            case .drop:
                SheetNote("Immediately close the HTTP/1 connection or reset the HTTP/2 stream.")
            }
            if draft.settings.mode != .shape {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Number of requests to fail").foregroundStyle(Theme.secondary)
                    TextField("Number of requests to fail", text: setting(\.attemptLimit), prompt: Text("All matches"))
                        .lineField()
                        .frame(maxWidth: 190, alignment: .leading)
                        .accessibilityIdentifier("simulation-attempt-limit")
                }
                SheetNote("Leave blank to fail every match, or enter 1–1,000. Each request this rule handles counts once across all connections \(draft.forExecutable ? "for this executable" : "from any app"), even if the client cancels it. Later matches go to the real server.")
                SheetNote(NetworkSimulation.attemptResetNote)
            }
        }
    }

    private func numberField(_ title: String, unit: String, key: WritableKeyPath<NetworkSimulationSettingsDraft, String>,
                             prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(title) (\(unit))").foregroundStyle(Theme.secondary)
            TextField("\(title) (\(unit))", text: setting(key), prompt: Text(prompt)).lineField()
        }
    }

    private func setting<Value>(_ key: WritableKeyPath<NetworkSimulationSettingsDraft, Value>) -> Binding<Value> {
        Binding(get: { draft.settings[keyPath: key] }, set: { value in
            draft.settings[keyPath: key] = value
            profile = .custom
            profileProblem = nil
        })
    }

    private func chooseProfile(_ selection: Profile) {
        profile = selection
        profileProblem = nil
        switch selection {
        case .preset(let preset):
            draft.settings = NetworkSimulationSettingsDraft(preset.simulation)
        case .saved(let id):
            if let saved = capture.simulationProfiles.first(where: { $0.id == id }) {
                draft.settings = NetworkSimulationSettingsDraft(saved.simulation)
            }
        case .custom:
            break
        }
    }

    private func saveProfile() {
        let name = profileName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try capture.saveSimulationProfile(name: name, simulation: draft.settings.simulation())
            profileProblem = nil
            profileName = ""
            if let saved = capture.simulationProfiles.first(where: { $0.name == name }) { profile = .saved(saved.id) }
        } catch { profileProblem = error.localizedDescription }
    }

    private func save(_ rule: SavedRule) {
        saving = true
        saveProblem = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await capture.saveRule(rule, basedOn: snapshot)
                dismiss()
            } catch { saveProblem = error.localizedDescription }
        }
    }
}

struct StopSimulationButton: View {
    enum Status: String {
        case active = "Simulation Active"
        case pending = "Simulation Pending"
        case unconfirmed = "Simulation Unconfirmed"
    }

    let status: Status
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("\(status.rawValue) · Stop", systemImage: "stop.circle.fill")
        }
        .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.orange)))
        .fixedSize()
        .help("\(status.rawValue). Disable all network simulation rules.")
        .accessibilityIdentifier("stop-network-simulation")
        .accessibilityLabel("Stop Simulation")
        .accessibilityValue(status.rawValue)
    }
}

extension CaptureSession {
    var simulationStopStatus: StopSimulationButton.Status? {
        guard hasSimulationRulesToStop else { return nil }
        switch ruleStatus {
        case .unconfirmed, .refused: return .unconfirmed
        default:
            return activeRules.contains { $0.action.simulation != nil } ? .active : .pending
        }
    }
}

extension NetworkSimulation {
    static let attemptResetNote = "To reset, disable the rule, wait for confirmation and enable it again. Editing the match, conditions, scope or effect also resets the count. Pausing keeps the count until capture stops."

    var settingsTitle: String {
        let effect: String
        switch mode {
        case .shape:
            var values: [String] = []
            if let latencyMs { values.append("\(latencyMs.formatted()) ms latency") }
            if let uploadBytesPerSecond { values.append("\(uploadBytesPerSecond.formatted()) B/s up") }
            if let downloadBytesPerSecond { values.append("\(downloadBytesPerSecond.formatted()) B/s down") }
            effect = values.joined(separator: " · ")
        case .timeout: effect = "\((timeoutMs ?? 0).formatted()) ms timeout"
        case .offline: effect = "Offline"
        case .drop: effect = "Drop connection"
        }
        guard let attemptLimit else { return effect }
        return "\(effect) · Fail first \(attemptLimit.formatted()) \(attemptLimit == 1 ? "match" : "matches")"
    }

    func attemptTitle(_ attempt: Int?) -> String? {
        guard let attemptLimit, let attempt else { return nil }
        if attempt <= attemptLimit { return "Attempt \(attempt.formatted()) of \(attemptLimit.formatted())" }
        return "After \(attemptLimit.formatted()) \(attemptLimit == 1 ? "attempt" : "attempts") · simulation skipped"
    }
}
