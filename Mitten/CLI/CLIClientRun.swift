import Darwin
import Foundation

/// A local invocation only. Never encode the command or accept one from the grant socket.
struct CLIClientRun {
    typealias Failure = CLIClient.Failure
    let plan: CLIClientPlan
    let ca: String
    let timeout: Int
    private let command: [String]
    private let observe: Bool

    init?(plan: CLIClientPlan, ca: String, timeout: Int, command: [String], observe: Bool = false) {
        guard (2...64).contains(command.count), command.joined().utf8.count <= 4096,
              command.allSatisfy(Self.printable), (1...60).contains(timeout),
              !ca.isEmpty, !ca.utf8.contains(0), !plan.origin.isIP else { return nil }
        let tool = command[0]
        guard tool == plan.runtime.rawValue ||
                (tool.hasPrefix("/") && tool.hasSuffix("/" + plan.runtime.rawValue)) else { return nil }
        switch plan.runtime {
        case .node:
            guard !command[1].hasPrefix("-"), ["js", "cjs", "mjs"].contains((command[1] as NSString).pathExtension)
            else { return nil }
        case .curl:
            guard Self.validCurl(command.dropFirst(), origin: plan.origin) else { return nil }
        }
        self.plan = plan
        self.ca = ca
        self.timeout = timeout
        self.command = command
        self.observe = observe
    }

    // Only a single literal URL. No configuration files, redirects, proxy or
    // trust overrides, extra transfers, credential flags, uploads or file reads.
    private static func validCurl(_ arguments: ArraySlice<String>, origin: ClientSetup.Origin) -> Bool {
        guard let url = arguments.last, url == origin.url || url.hasPrefix(origin.url + "/"),
              !url.contains(" "), !url.contains("\\") else { return false }
        var options = arguments.dropLast()
        while let option = options.popFirst() {
            switch option {
            case "--silent", "-s", "--show-error", "-S", "--fail", "-f", "--fail-with-body",
                 "--http1.1", "--http2", "--head", "-I": break
            case "--header", "-H":
                guard let header = options.popFirst(), let colon = header.firstIndex(of: ":"),
                      ["content-type", "accept", "x-mitten-test", "x-mitten-probe"].contains(header[..<colon].lowercased())
                else { return false }
            case "--data", "-d", "--data-binary", "--data-raw", "--json":
                guard let value = options.popFirst(), !value.hasPrefix("@") else { return false }
            default: return false
            }
        }
        return true
    }

    struct Receipt: Encodable {
        let id: String
        let origin: String
        let runtime: ClientSetup.Runtime
        let state: String
        let exitCode: Int?
        let signal: Int?
        let connection: String
        let cleanedUp: Bool
        var checkRequested: Bool? = nil
    }

    struct Output: Encodable {
        let version = 1
        let scope: CLIStatus
        let rows: [CLIRow] = []
        let truncated = false
        let clientRun: Receipt
        var completed: Bool {
            clientRun.cleanedUp && ["exited", "signalled"].contains(clientRun.state)
        }
    }

    private static func printable(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }

    /// Catch edits and replacements during review. This is a local convenience
    /// check for a trusted checkout, not isolation from other local processes.
    private struct FileIdentity: Equatable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changed: Int
        let nanos: Int

        init?(_ file: String, executable: Bool) {
            let path = URL(fileURLWithPath: file).resolvingSymlinksInPath().path
            var info = stat()
            guard printable(path), lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  access(path, executable ? X_OK : R_OK) == 0 else { return nil }
            self.path = path
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            changed = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    private func resolve(path: String?) throws -> FileIdentity {
        let candidates = command[0].hasPrefix("/") ? [command[0]] :
            (path ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { String($0) + "/" + command[0] }
        guard let executable = candidates.lazy.compactMap({ FileIdentity($0, executable: true) }).first else {
            throw Failure(8, "Check the selected \(plan.runtime.rawValue) executable and absolute PATH entries.")
        }
        return executable
    }

    private static func ask(_ prompt: String) -> String? {
        // Keep review off stdin and stdout. A controlling terminal is not proof of identity.
        var buffer = [CChar](repeating: 0, count: 128)
        let count = buffer.count
        guard readpassphrase(prompt, &buffer, count, RPP_REQUIRE_TTY) != nil else { return nil }
        return String(validatingUTF8: buffer)
    }

    func execute(scope: CLIStatus, receipt: CLISetupReceipt, request: CLIRequest,
                 grant: String, grantPath: String,
                 environment: [String: String] = ProcessInfo.processInfo.environment,
                 ask: (String) -> String? = CLIClientRun.ask,
                 check: @escaping @Sendable (CLIRequest, String) throws -> CLISetupReply = {
                     // Bound cancellation latency when the app stops responding.
                     try CLITransport.callSetup($0, grant: $1, timeout: .milliseconds(250))
                 }) throws -> Output {
        let executable = try resolve(path: environment["PATH"])
        let cwd = FileManager.default.currentDirectoryPath
        let script = plan.runtime == .node ? FileIdentity(command[1], executable: false) : nil
        guard Self.printable(cwd), plan.runtime != .node || script != nil else {
            throw Failure(8, "Check the working directory and choose a readable JavaScript test file.")
        }
        let grantPaths = [grantPath, environment["MITTEN_GRANT"]].compactMap { $0 }.filter { !$0.isEmpty }
        guard !command.contains(where: { value in grantPaths.contains(where: value.contains) }) else {
            throw Failure(2, "Keep grant paths out of the test command.")
        }
        let customTrust = ["SSL_CERT_FILE", "SSL_CERT_DIR", plan.runtime == .node ? "NODE_EXTRA_CA_CERTS" : "CURL_CA_BUNDLE"]
        guard !customTrust.contains(where: { environment[$0]?.isEmpty == false }) else {
            throw Failure(8, "Custom CA settings detected. Keep your existing trust and configure this client manually.")
        }
        guard let certificate = try? CaptureCertificate.readPublic(URL(fileURLWithPath: ca)),
              certificate.fingerprint == receipt.publicCASHA256 else {
            throw Failure(5, "Choose the matching public export from Capture → Public CA Certificate… in Mitten.")
        }
        let arguments = (plan.runtime == .node ? ["--use-env-proxy"] : ["--disable", "--globoff"]) + command.dropFirst()
        let proxy = "127.0.0.1:\(receipt.port)"
        let review = """
        Review one run for \(receipt.origin) via the Mitten listener at \(proxy).
        Timeout \(timeout)s. Cancellation and timeout checks can wait 250 ms for the app.
        Public CA SHA-256 \(receipt.publicCASHA256)
        Working directory \(String(reflecting: cwd))
        Executable \(String(reflecting: executable.path))
        Arguments \(arguments.map { String(reflecting: $0) }.joined(separator: " "))
        One proxy CONNECT. The test gets a clean environment and temporary CA. Output is discarded.
        \(plan.runtime == .node ? "Use a trusted Node.js test with built-in fetch. Code can still connect directly." : "curl uses the capture CA bundle for this transfer.")
        Run a foreground test only. Cleanup covers its process group. Detached processes can survive.
        \(observe ? "Share connection state and any unique HTTP status and rule flags. This replaces the previous check." : "No exchange evidence will be shared.")
        Type RUN to approve:\u{20}
        """
        guard ask(review) == "RUN" else {
            throw Failure(5, "Run declined or no controlling terminal. Approve one run privately in your terminal.")
        }

        let id = UUID().uuidString
        let marker: UUID?
        if observe {
            var begin = request
            begin.action = "clientSetupObserve"
            begin.runID = id
            let reply: CLISetupReply
            do {
                reply = try check(begin, grant)
                try CLISetupWire.validate(reply, for: begin)
            } catch is CLISetupWire.InvalidMessage {
                throw Failure.incompatible
            } catch {
                throw Failure(4, "Could not confirm the observation. The test was not started.")
            }
            if reply.error == "denied" {
                throw Failure(5, "Allow client checks in a fresh Client Setup grant before using --observe.")
            }
            if let error = reply.error { throw Failure.setupServer(error) }
            guard reply.scope?.session == scope.session, reply.clientSetup == receipt,
                  let value = reply.clientMarker, let uuid = UUID(uuidString: value) else { throw Failure.incompatible }
            marker = uuid
        } else {
            marker = nil
        }
        // If another observed run takes over, this one loses its authority.
        let probe = observe ? CLIRequest(action: "clientCheck", runID: id) : request
        let refresh: @Sendable () -> CLIStatus? = {
            guard let reply = try? check(probe, grant),
                  (try? CLISetupWire.validate(reply, for: probe)) != nil,
                  reply.scope?.session == scope.session, reply.clientSetup == receipt else { return nil }
            return reply.scope
        }
        guard refresh() != nil else { throw Failure(5, "Setup access changed or ended during review. Check CLI Access in Mitten.") }
        var password: String?
        if receipt.requiresPassword {
            guard let input = ask("Listener password: "), input.utf8.count == 64,
                  input.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw Failure(5, "Enter the current listener password privately at the terminal prompt.")
            }
            password = input
        }
        // An unnamed file pins exactly the reviewed public certificate across
        // launch. No named export, environment file or run record needs deleting.
        guard let file = tmpfile() else { throw Failure(8, "Could not prepare the temporary public CA.") }
        defer { fclose(file) }
        let pem = certificate.pem
        guard pem.withUnsafeBytes({ fwrite($0.baseAddress, 1, $0.count, file) }) == pem.count,
              fseek(file, 0, SEEK_SET) == 0 else { throw Failure(8, "Could not prepare the temporary public CA.") }

        let deadline = ContinuousClock.now + .seconds(timeout)
        guard let relay = try? CLIClientRelay(origin: plan.origin, listenerPort: receipt.port, password: password, marker: marker,
                                             authorized: { refresh() != nil && .now < deadline }) else {
            throw Failure(8, "Could not start a temporary loopback proxy for this run.")
        }
        var child = environment.filter { ["HOME", "PATH", "TMPDIR", "LANG", "LC_ALL", "TZ"].contains($0.key) }
        child["HTTPS_PROXY"] = relay.proxyURL
        child[plan.runtime == .node ? "NODE_EXTRA_CA_CERTS" : "CURL_CA_BUNDLE"] = "/dev/fd/3"
        let result = CLIClientProcess.run(executable: executable.path, arguments: arguments, environment: child,
                                          certificateFD: fileno(file), deadline: deadline) {
            guard refresh() != nil, FileManager.default.currentDirectoryPath == cwd,
                  FileIdentity(executable.path, executable: true) == executable else { return false }
            return script == nil || FileIdentity(command[1], executable: false) == script
        }
        relay.stop()
        // A completed child can race loss of the grant. Preserve its outcome,
        // but never imply that the original lifetime remains available.
        let latest = result.state == "accessLost" ? nil : refresh()
        let ended = CLIStatus(host: scope.host, state: scope.state, session: scope.session, mode: scope.mode,
                              field: nil, expiresIn: 0, tlsFailure: nil, hostInspectionActive: true)
        let run = Receipt(id: id, origin: receipt.origin, runtime: plan.runtime, state: result.state,
                          exitCode: result.exitCode, signal: result.signal, connection: relay.evidence,
                          cleanedUp: result.cleanedUp, checkRequested: observe ? true : nil)
        return Output(scope: latest ?? ended, clientRun: run)
    }
}
