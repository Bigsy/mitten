import Darwin
import CryptoKit
import Foundation
import NetworkExtension
import Security

struct CaptureIssue: LocalizedError, Sendable {
    /// What the issue's banner offers. `reinstall` offers Installation Help, for an incomplete copy or one outside Applications.
    enum Action { case reinstall, replacementEngine, signedBuild, installExtension, approval, administrator, retry, localProject, proxyListener }
    enum SetupFailure: Equatable, Sendable {
        case applicationsFolder, proxyConfiguration, activation(Int), damaged, policyBlocked, restartRequired
    }
    enum Component: Sendable { case engine }
    let message: String
    let action: Action
    let setupFailure: SetupFailure?
    let component: Component?
    var errorDescription: String? { message }

    init(message: String, action: Action, setupFailure: SetupFailure? = nil, component: Component? = nil) {
        self.message = message
        self.action = action
        self.setupFailure = setupFailure
        self.component = component
    }

    /// A problem with the capture engine. Reinstalling Mitten repairs its bundled engine. A replacement
    /// engine named by MITTEN_MITMDUMP is the developer's to fix or unset, and Mitten reads it at launch.
    static func engineProblem(_ executable: URL?, bundled: String, replacement: String,
                              embedded: URL = CaptureRuntime.embeddedEngine()) -> CaptureIssue {
        if let executable, CaptureRuntime.isEmbedded(executable, embedded) {
            return CaptureIssue(message: bundled + " Reinstall Mitten.", action: .reinstall, component: .engine)
        }
        return CaptureIssue(message: replacement + " Fix or unset MITTEN_MITMDUMP, then reopen Mitten.",
                            action: .replacementEngine, component: .engine)
    }
}

/// The signing identities Mitten checks: the host app, its Network Extension and their team.
/// Scripts/release_common.py holds the same values for the release scripts (HOST, EXTENSION, TEAM), and
/// Tests/test_release_common.py reads extensionID from this file.
enum CodeIdentity {
    static let hostID = "com.hedworth.Mitten"
    static let extensionID = "com.hedworth.Mitten.NetworkExtension"
    static let teamID = "HD342US4ZN"
    /// The leaf certificate is a Developer ID Application certificate.
    static let developerIDLeaf = "certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
    /// The intermediate is Apple's Developer ID certification authority.
    static let developerIDIntermediate = "certificate 1[field.1.2.840.113635.100.6.2.6] exists"

    /// Code with this identifier, signed through Apple by this team: release_common's host_requirement.
    static func requirement(for identifier: String) -> String {
        "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    static func developerIDRequirement(for identifier: String) -> String {
        requirement(for: identifier) + " and " + developerIDLeaf
    }
}

enum CaptureRuntime {
    static let redirector = Bundle.main.bundleURL
    static var extensionID: String { CodeIdentity.extensionID }
    static let certificate = "mitmproxy-ca-cert.pem"
    private static let engineVersion = "12.3.2"

    static func embeddedEngine(in bundle: Bundle = .main) -> URL {
        bundle.bundleURL.appending(path: "Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump")
    }

    static func isEmbedded(_ executable: URL, _ embedded: URL = embeddedEngine()) -> Bool {
        executable.resolvingSymlinksInPath().path == embedded.resolvingSymlinksInPath().path
    }

    // MITTEN_MITMDUMP names a prepared replacement engine, for development or a rebuilt LGPL library
    // (Engine/Runtime/README.md). Without it, capture uses the bundled engine. An explicit override
    // stays authoritative, even if broken. Never silently capture with another engine after a
    // developer selected a different one.
    static func discoverEngine(environment: [String: String] = ProcessInfo.processInfo.environment,
                               bundled: URL = embeddedEngine()) -> URL? {
        guard let selected = environment["MITTEN_MITMDUMP"], !selected.isEmpty else { return bundled }
        guard selected.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: selected)
    }

    static func supportDirectory() throws -> URL {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
            .appending(path: "Mitten", directoryHint: .isDirectory)
        return try privateDirectory(directory)
    }

    static func confdir() throws -> URL {
        try privateDirectory(supportDirectory().appending(path: "Capture", directoryHint: .isDirectory))
    }

    static func existingConfdir(in applicationSupport: URL? = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask).first) throws -> URL? {
        guard let root = applicationSupport else { return nil }
        let support = root.appending(path: "Mitten", directoryHint: .isDirectory)
        let directory = support.appending(path: "Capture", directoryHint: .isDirectory)
        // A fresh install has neither directory. lstat also sees a dangling symlink,
        // which must be rejected by the private-directory check rather than treated as absent.
        var info = stat()
        if lstat(support.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(.EACCES)
        }
        try PrivateFS.ensurePrivateDirectory(support, create: false, repairMode: false)
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(.EACCES)
        }
        try PrivateFS.ensurePrivateDirectory(directory, create: false, repairMode: false)
        return directory
    }

    private static func privateDirectory(_ directory: URL) throws -> URL {
        try PrivateFS.ensurePrivateDirectory(directory, create: true, repairMode: true)
        return directory
    }

    // Checks compatibility before executing an external engine.
    static func verifyEngine(_ executable: URL?, bundled: URL = embeddedEngine()) throws -> URL {
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine is missing.",
                                             replacement: executable == nil ? "MITTEN_MITMDUMP is not an absolute path."
                                                 : "The engine in MITTEN_MITMDUMP is missing or not executable.",
                                             embedded: bundled)
        }
        guard compatibleEngine(executable, bundled: bundled) else {
            throw CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine is damaged.",
                                             replacement: "The engine in MITTEN_MITMDUMP is not a mitmdump prepared with prepare-replacement-engine.py.",
                                             embedded: bundled)
        }
        if isEmbedded(executable, bundled) {
            try verifyEmbeddedEngineReceipt(for: bundled)
            return executable
        }

        let version = try runCheck(executable, ["--version"], bundled: bundled)
        let fields = version.split(whereSeparator: \.isWhitespace).prefix(2).map(String.init)
        guard fields == ["Mitmproxy:", engineVersion] else {
            throw CaptureIssue.engineProblem(executable, bundled: "Mitten’s capture engine is not mitmdump \(engineVersion).",
                                             replacement: "The engine in MITTEN_MITMDUMP is not mitmdump \(engineVersion).",
                                             embedded: bundled)
        }
        return executable
    }

    /// The build records the exact binary extracted from the verified runtime archive.
    private static func verifyEmbeddedEngineReceipt(for executable: URL) throws {
        struct Receipt: Decodable {
            let mitmproxy: String
            let sha256: String
        }
        let runtime = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let contents = runtime.deletingLastPathComponent().deletingLastPathComponent()
        let path = contents.appending(path: "Resources/CaptureRuntime/embedded-engine.json")
        guard let data = try? Data(contentsOf: path),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.mitmproxy == engineVersion,
              let program = try? Data(contentsOf: executable, options: .mappedIfSafe),
              receipt.sha256 == SHA256.hash(data: program).hex() else {
            throw CaptureIssue(message: "Mitten’s capture engine is damaged. Reinstall Mitten.",
                               action: .reinstall, component: .engine)
        }
    }

    static func verify(_ executable: URL?, allowExtensionInstallation: Bool) throws -> Bool {
        _ = try verifyEngine(executable)
        let state = try installedExtensionState()
        if state == .missing && !allowExtensionInstallation {
            throw CaptureIssue(message: "Install Mitten Network Extension to start capturing traffic.", action: .installExtension)
        }
        return state == .active
    }

    static func verifyInstallableExtension() throws -> URL {
        guard redirector.deletingLastPathComponent().standardizedFileURL.path == "/Applications" else {
            throw CaptureIssue(message: "Move Mitten.app to Applications, then reopen it to start capture.",
                               action: .reinstall, setupFailure: .applicationsFolder)
        }
        return try verifyEmbeddedExtension(in: redirector)
    }

    static func installedExtensionState() throws -> ExtensionState {
        let provider = try verifyInstallableExtension()
        guard let bundle = Bundle(url: provider),
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              // The listing names every extension on the Mac, so Mitten's line can come late.
              let listing = try? runCheck(URL(fileURLWithPath: "/usr/bin/systemextensionsctl"), ["list"],
                                          limit: 256 * 1024) else { return .unknown }
        return extensionState(in: listing, version: version, build: build)
    }

    /// Only start automatically if native capture has already completed its system setup.
    static func canStartAutomatically(managedOnly: Bool = false) async -> Bool {
        guard (try? installedExtensionState()) == .active,
              let managers = try? await NETransparentProxyManager.loadAllFromPreferences() else { return false }
        return managers.contains { EmbeddedRedirector.reusableProxyManager($0, managedOnly: managedOnly) }
    }

    static func verifyEmbeddedExtension(in app: URL) throws -> URL {
        let provider = app.appending(path: "Contents/Library/SystemExtensions/\(extensionID).systemextension")
        guard FileManager.default.fileExists(atPath: provider.path) else {
            throw CaptureIssue(message: "This build of Mitten is missing its Network Extension. Install the complete signed app.",
                               action: .signedBuild, setupFailure: .damaged)
        }
        guard signed(app, identifier: CodeIdentity.hostID), signed(provider, identifier: extensionID),
              supportsGuardedCapture(app), supportsGuardedCapture(provider) else {
            throw CaptureIssue(message: "Mitten could not verify its Network Extension. Install the complete signed app.",
                               action: .signedBuild, setupFailure: .damaged)
        }
        return provider
    }

    enum ExtensionState { case unknown, missing, inactive, updateRequired, active }

    static func extensionState(in listing: String, version: String, build: String) -> ExtensionState {
        let lines = listing.split(whereSeparator: \.isNewline)
        let matches = lines.filter { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            return fields.contains(Substring(CodeIdentity.teamID)) && fields.contains(Substring(extensionID))
        }
        let current = matches.filter { $0.contains("(\(version)/\(build))") }
        if current.contains(where: { $0.contains("[activated enabled]") }) { return .active }
        if !current.isEmpty { return .inactive }
        if !matches.isEmpty { return .updateRequired }
        // If the list is unavailable, let macOS resolve activation during capture startup.
        return lines.first?.hasSuffix(" extension(s)") == true ? .missing : .unknown
    }

    /// The provider flow handshake the engine's launcher module speaks: LAUNCHER_PROTOCOL in
    /// Scripts/release_common.py, recorded in the bundle's mitten-launcher.json.
    static let launcherProtocol = 2

    static func compatibleEngine(_ executable: URL, bundled: URL = embeddedEngine()) -> Bool {
        guard executable.lastPathComponent == "mitmdump",
              executable.resolvingSymlinksInPath().lastPathComponent == "mitmdump" else { return false }
        if isEmbedded(executable, bundled) { return true }
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        guard let data = try? Data(contentsOf: contents.appending(path: "Resources/mitten-launcher.json")),
              let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              record["launcher_protocol"] as? Int == launcherProtocol,
              record["extension_identifier"] as? String == extensionID,
              let module = try? Data(contentsOf: contents.appending(path: "Frameworks/mitmproxy_rs/mitmproxy_rs.abi3.so")) else { return false }
        return record["module_sha256"] as? String == SHA256.hash(data: module).hex()
    }

    private static func supportsGuardedCapture(_ url: URL) -> Bool {
        guard let value = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = Int(value) else { return false }
        return build >= 3
    }

    private static func signed(_ url: URL, identifier: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let match = CodeIdentity.developerIDRequirement(for: identifier)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(match as CFString, [], &requirement) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

    // Runs a capture engine, or a system tool whose errors the caller ignores. Keeps the first `limit` bytes of its output.
    static func runCheck(_ url: URL, _ arguments: [String], bundled: URL = embeddedEngine(),
                         timeout: Duration = .seconds(15), limit: Int = 8192) throws -> String {
        let process = Process()
        let output = Pipe()
        let exited = DispatchSemaphore(value: 0)
        process.executableURL = url
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { _ in exited.signal() }
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        try Task.checkCancellation()
        do {
            try process.run()
        } catch {
            // For example, an engine whose interpreter is missing.
            throw CaptureIssue.engineProblem(url, bundled: "Mitten’s capture engine failed to run.",
                                             replacement: "The engine in MITTEN_MITMDUMP failed to run.", embedded: bundled)
        }
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        func drainAvailable() {
            // A descendant can retain the write end after the process exits.
            for _ in 0..<16 {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { return }
                collected.append(contentsOf: buffer.prefix(min(count, limit - collected.count)))
            }
        }
        // A newly installed, notarized Python runtime can spend several seconds
        // in macOS code validation before --version starts. Cancellation still
        // interrupts the check on the next 20 ms iteration.
        let deadline = ContinuousClock.now + timeout
        while exited.wait(timeout: .now() + .milliseconds(20)) == .timedOut {
            drainAvailable()
            if Task.isCancelled || ContinuousClock.now >= deadline {
                if process.isRunning {
                    let pid = process.processIdentifier
                    kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
                }
                try Task.checkCancellation()
                // Only the bundled engine's first validation is slow. A replacement that hangs will hang again.
                if isEmbedded(url, bundled) {
                    throw CaptureIssue(message: "The capture engine check timed out. Try again.",
                                       action: .retry, component: .engine)
                }
                throw CaptureIssue.engineProblem(url, bundled: "Mitten’s capture engine check timed out.",
                                                 replacement: "The engine in MITTEN_MITMDUMP did not finish its check in time.",
                                                 embedded: bundled)
            }
        }
        drainAvailable()
        guard process.terminationStatus == 0 else {
            throw CaptureIssue.engineProblem(url, bundled: "Mitten’s capture engine failed to run.",
                                             replacement: "The engine in MITTEN_MITMDUMP failed to run.", embedded: bundled)
        }
        return String(decoding: collected, as: UTF8.self)
    }
}

final class EngineMessages: @unchecked Sendable {
    enum Kind: Sendable, Equatable {
        case approvalFailed, policyBlocked, proxyFailed, extensionDisconnected, redirectorFailed, restartRequired
        case redirectorStartup(RedirectorStartup)
        /// Activation failed because this copy is damaged or incomplete (signature, validation, entitlement, location).
        case extensionDamaged(Int)
        /// Activation failed for a reason macOS does not explain (cancelled, superseded, unknown).
        case activationFailed(Int)
    }
    /// Advisory output categories, never raw engine output or a process's numeric status.
    enum RedirectorStartup: Sendable, Equatable {
        case helperSignal, helperExit, controlTimeout, rejectedPeerTimeout
        case rejectedPeerCategoryTimeout(ControlPeerRejection)

        var isRejectedPeerTimeout: Bool {
            switch self {
            case .rejectedPeerTimeout, .rejectedPeerCategoryTimeout: true
            default: false
            }
        }
    }
    enum ControlPeerRejection: String, CaseIterable, Sendable {
        case tokenUnavailable = "token unavailable"
        case requirementInvalid = "requirement invalid"
        case lookupFailed = "lookup failed"
        case codeMissing = "code missing"
        case identityInvalidated = "identity invalidated"
        case codeChanged = "code changed"
        case signatureUnreadable = "signature unreadable"
        case unsigned
        case requirementUnmet = "requirement unmet"
        case validityFailed = "validity failed"
    }
    private enum RejectedPeerEvidence {
        case none, category(ControlPeerRejection), generic

        var timeout: RedirectorStartup {
            switch self {
            case .none: .controlTimeout
            case .category(let category): .rejectedPeerCategoryTimeout(category)
            case .generic: .rejectedPeerTimeout
            }
        }
    }
    private enum RedirectorEvidence {
        case none, failure(RedirectorStartup, SHA256.Digest), ambiguous
    }
    enum Startup: Equatable, Sendable { case extensionPending, extensionReady, proxyPending, proxyStarting }
    private let lock = NSLock()
    private var buffers = [Data(), Data()]
    private var truncated = [false, false]
    private var detected: Kind?
    private var startup: Startup?
    private var redirectorEvidence = RedirectorEvidence.none
    private var rejectedControlPeer = [RejectedPeerEvidence.none, .none]
    private var rejectedTimeoutStreams = [false, false]
    private let reader = DispatchQueue(label: "Mitten engine messages", qos: .utility)
    private var sources: [Int: DispatchSourceRead] = [:]
    /// A capped read must not turn an unread suffix into an apparently complete final line.
    private var tailEOF = [false, false]
    #if DEBUG
    var finalReadForTesting: (@Sendable (Int) -> Void)?
    #endif

    /// Output is transient: read at most one 8 KiB chunk per callback and keep only categories.
    func read(_ pipes: [Pipe]) {
        reader.async {
            for (stream, pipe) in pipes.enumerated() {
                let handle = pipe.fileHandleForReading
                let fd = handle.fileDescriptor
                guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { try? handle.close(); continue }
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.reader)
                source.setCancelHandler { try? handle.close() }
                source.setEventHandler { [weak messages = self] in messages?.drain(stream, chunks: 1) }
                self.sources[stream] = source
                self.tailEOF[stream] = false
                source.resume()
            }
        }
    }

    private func drain(_ stream: Int, chunks: Int) {
        guard let source = sources[stream] else { return }
        tailEOF[stream] = false
        var bytes = [UInt8](repeating: 0, count: 8192)
        for chunk in 0..<chunks {
            let count = Darwin.read(Int32(source.handle), &bytes, bytes.count)
            if count > 0 {
                append(Data(bytes.prefix(count)), stream: stream)
                #if DEBUG
                if chunks == 16 { finalReadForTesting?(chunk + 1) }
                #endif
            } else {
                tailEOF[stream] = count == 0
                if count == 0 || (errno != EAGAIN && errno != EINTR) {
                    source.cancel()
                    sources.removeValue(forKey: stream)
                }
                return
            }
        }
    }

    private func closeReaders() {
        for source in sources.values { source.cancel() }
        sources.removeAll()
        lock.withLock { buffers = [Data(), Data()] }
    }

    /// A descendant can hold a writer open forever. Collect only already available output,
    /// at most 128 KiB per stream, and close without waiting for EOF or blocking the main actor.
    func finishReading() async {
        await withCheckedContinuation { continuation in
            reader.async {
                for stream in Array(self.sources.keys) {
                    #if DEBUG
                    self.finalReadForTesting?(0)
                    #endif
                    self.drain(stream, chunks: 16)
                }
                // Only EOF closes an unterminated line; a descendant can retain a writer at
                // EAGAIN. Use the normal classifier so specific errors keep their priority.
                for stream in self.buffers.indices where self.tailEOF[stream] {
                    let complete = self.lock.withLock { !self.truncated[stream] }
                    if complete { self.append(Data([10]), stream: stream) }
                }
                self.closeReaders()
                continuation.resume()
            }
        }
    }

    func stopReading() { reader.async { self.closeReaders() } }

    func append(_ bytes: Data, stream: Int) {
        lock.withLock {
            var pending = buffers[stream]
            for byte in bytes {
                if byte == 10 {
                    let original = String(decoding: pending, as: UTF8.self)
                    let line = original.lowercased()
                    pending.removeAll(keepingCapacity: true)
                    if !truncated[stream] { retainRedirectorEvidence(original, stream: stream) }
                    truncated[stream] = false
                    // Consume log lines transiently and retain only startup and recovery categories.
                    if line == "mitten_startup extension-pending" { startup = .extensionPending
                    } else if line == "mitten_startup extension-ready" { startup = .extensionReady
                    } else if line == "mitten_startup proxy-pending" { startup = .proxyPending
                    } else if line == "mitten_startup proxy-starting" { startup = .proxyStarting
                    } else if line.hasPrefix("mitten_proxy_error ") { detected = .proxyFailed
                    } else if line.contains("guarded redirector activation requires a restart") {
                        detected = .restartRequired
                    } else if line == "mitten_extension_policy_blocked" {
                        detected = .policyBlocked
                    } else if line.hasPrefix("mitten_extension_damaged ") {
                        detected = .extensionDamaged(Int(line.dropFirst("mitten_extension_damaged ".count)) ?? 0)
                    } else if line.hasPrefix("mitten_extension_failed ") {
                        detected = .activationFailed(Int(line.dropFirst("mitten_extension_failed ".count)) ?? 0)
                    } else if line.contains("mitten extension approval failed") {
                        detected = .approvalFailed
                    } else if line.contains("nevpn") {
                        detected = .proxyFailed
                    } else if line.contains("macos system extension shut down") {
                        detected = .extensionDisconnected
                    } else if line.contains("macos-redirector exited") || line.contains("failed to establish connection to macos system extension") {
                        if detected == nil { detected = .redirectorFailed }
                    }
                } else if pending.count < 2048 {
                    pending.append(byte)
                } else {
                    truncated[stream] = true
                }
            }
            buffers[stream] = pending
        }
    }

    /// Strip only known engine envelopes, never an arbitrary description before a colon.
    private static func redirectorMessage(in line: String) -> (text: String, wrapped: Bool) {
        var message = line.hasSuffix("\r") ? String(line.dropLast()) : line
        if let timestamp = message.range(of: #"^\[[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}\] "#, options: .regularExpression) {
            message.removeSubrange(timestamp)
        }
        let prefix = "error starting proxy server: "
        if message.lowercased().hasPrefix(prefix) { message = String(message.dropFirst(prefix.count)) }
        for quote in ["'", "\""] {
            let opening = "runtimeerror(" + quote, closing = quote + ")"
            if message.lowercased().hasPrefix(opening), message.hasSuffix(closing) {
                return (String(message.dropFirst(opening.count).dropLast(closing.count)), true)
            }
        }
        let exception = "runtimeerror: "
        if message.lowercased().hasPrefix(exception) { message = String(message.dropFirst(exception.count)) }
        return (message, false)
    }

    /// Called under lock. A warning alone is not a failed start, nor proof of the peer's identity.
    private func retainRedirectorEvidence(_ line: String, stream: Int) {
        let parsed = Self.redirectorMessage(in: line)
        let message = parsed.text.lowercased()
        let warning = "rejected local control peer: "
        if message.hasPrefix(warning), message.count > warning.count,
           message.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) {
            // Only ordering within one pipe is known; callback/drain order across pipes is not.
            let fixedPrefix = "Rejected local control peer: "
            let category = parsed.text.hasPrefix(fixedPrefix)
                ? ControlPeerRejection(rawValue: String(parsed.text.dropFirst(fixedPrefix.count))) : nil
            switch (rejectedControlPeer[stream], category) {
            case (.none, .some(let category)): rejectedControlPeer[stream] = .category(category)
            case (.category(let previous), .some(let category)) where previous == category: break
            default: rejectedControlPeer[stream] = .generic
            }
            // A later conflicting warning on an already timed-out stream can only remove
            // precision. Warnings on other streams cannot contribute to that timeout.
            if rejectedTimeoutStreams[stream], case .generic = rejectedControlPeer[stream],
               case .failure(let previous, let digest) = redirectorEvidence, previous.isRejectedPeerTimeout {
                redirectorEvidence = .failure(.rejectedPeerTimeout, digest)
            }
            return
        }
        let failure: RedirectorStartup
        if message == "macos-redirector exited with status none" {
            failure = .helperSignal
        } else if message.range(of: #"^macos-redirector exited with status some\((?:[1-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])\)$"#, options: .regularExpression) != nil {
            failure = .helperExit
        } else if message == "failed to establish connection to macos system extension"
                    || (parsed.wrapped && message == #"failed to establish connection to macos system extension\n\ncaused by:\n    deadline has elapsed"#) {
            failure = rejectedControlPeer[stream].timeout
            rejectedTimeoutStreams[stream] = failure.isRejectedPeerTimeout
        } else { return }
        // A fingerprint distinguishes conflicting canonical statuses without keeping a raw line
        // or numeric code. It never leaves this transient classifier.
        let fingerprint = SHA256.hash(data: Data((failure == .helperExit ? message : "").utf8))
        switch redirectorEvidence {
        case .none: redirectorEvidence = .failure(failure, fingerprint)
        case .failure(let previous, _) where previous != failure && previous.isRejectedPeerTimeout && failure.isRejectedPeerTimeout:
            redirectorEvidence = .failure(.rejectedPeerTimeout, fingerprint)
        case .failure(let previous, let digest) where previous != failure || digest != fingerprint: redirectorEvidence = .ambiguous
        case .failure, .ambiguous: break
        }
        if detected == nil { detected = .redirectorFailed }
    }

    var latest: Kind? {
        lock.withLock {
            // Specific setup errors still outrank this advisory, regardless of output order.
            if detected == .redirectorFailed, case .failure(let failure, _) = redirectorEvidence {
                return .redirectorStartup(failure)
            }
            return detected
        }
    }
    var startupState: Startup? { lock.withLock { startup } }
}
