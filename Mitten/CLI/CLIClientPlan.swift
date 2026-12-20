import Darwin
import Foundation

/// Ordinary planning sends only status or a grant-local show request to Mitten.
/// The setup command sends the origin and runtime to its separately approved endpoint.
/// Never execute a PATH candidate to discover its version.
struct CLIClientPlan {
    let runtime: ClientSetup.Runtime
    let origin: ClientSetup.Origin
    let version: String?
    private let projectDirectory: String?

    init?(runtime: String?, origin: String?, version: String?, project: String? = nil) {
        guard let runtime = runtime.flatMap(ClientSetup.Runtime.init(rawValue:)),
              let origin = origin.flatMap(ClientSetup.Origin.init) else { return nil }
        self.runtime = runtime
        self.origin = origin
        if let project {
            guard runtime == .node, !project.isEmpty, !project.utf8.contains(0) else { return nil }
        }
        projectDirectory = project
        if let version {
            guard let exact = Self.exactVersion(version) else { return nil }
            self.version = exact
        } else {
            self.version = nil
        }
    }

    private static func exactVersion(_ value: String) -> String? {
        guard value.utf8.count <= 18,
              value.wholeMatch(of: #/v?(?:0|[1-9][0-9]{0,4})(?:\.(?:0|[1-9][0-9]{0,4})){2}/#) != nil else { return nil }
        return value.hasPrefix("v") ? String(value.dropFirst()) : value
    }

    enum ProxyFlag: String, Encodable {
        case documented, unsupported, unknown, notApplicable
    }

    var proxyFlag: ProxyFlag {
        guard runtime == .node else { return .notApplicable }
        guard let parts = version?.split(separator: ".").compactMap({ Int($0) }), parts.count == 3 else { return .unknown }
        // Node --use-env-proxy, distinct from NODE_USE_ENV_PROXY.
        return parts[0] > 24 || (parts[0] == 24 && parts[1] >= 5) || (parts[0] == 22 && parts[1] >= 21)
            ? .documented : .unsupported
    }

    struct Output: Encodable {
        let runtime: ClientSetup.Runtime
        let runtimeVersion: String?
        let executableOnPath: Bool
        let nodeProxyFlag: ProxyFlag
        let origin: String
        let routeEvidence: String
        let clientTrust = "unknown"
        let route: String
        let configuration: String?
        let approval: String
        let trust: String
        let nextStep: String
        let undo: String
        let project: ProjectEvidence?
    }

    struct ProjectEvidence: Encodable {
        enum VersionEvidence: String, Encodable {
            case exact, same, unknown, conflicting
        }

        enum Library: String, CaseIterable, Encodable {
            case axios, got, nodeFetch = "node-fetch", superagent, undici
        }

        let versionEvidence: VersionEvidence
        let nodeVersion: String?
        let clientLibraries: [Library]

        fileprivate init(directory: String, callerVersion: String?) {
            // The directory is opened once. A rename or replacement cannot switch subsequent reads to another directory.
            let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else {
                versionEvidence = .unknown
                nodeVersion = nil
                clientLibraries = []
                return
            }
            defer { close(descriptor) }

            let package = Self.read("package.json", in: descriptor, limit: 64 * 1024).flatMap {
                (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
            }
            var declarations = [".node-version", ".nvmrc"].compactMap { name in
                Self.read(name, in: descriptor, limit: 256).flatMap { String(data: $0, encoding: .utf8) }?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            for section in ["volta", "engines"] {
                if let node = (package?[section] as? [String: Any])?["node"] as? String {
                    declarations.append(node)
                }
            }
            let versions = Set(declarations.compactMap(CLIClientPlan.exactVersion))
            if versions.count > 1 {
                nodeVersion = nil
                versionEvidence = .conflicting
            } else if let declared = versions.first {
                nodeVersion = declared
                versionEvidence = callerVersion.map { $0 == declared ? .same : .conflicting } ?? .exact
            } else {
                nodeVersion = nil
                versionEvidence = .unknown
            }

            let dependencies = ["dependencies", "devDependencies", "optionalDependencies", "peerDependencies"]
                .compactMap { package?[$0] as? [String: Any] }
            clientLibraries = Library.allCases.filter { library in
                dependencies.contains { $0[library.rawValue] is String }
            }
        }

        private static func read(_ name: String, in directory: Int32, limit: Int) -> Data? {
            let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
                  let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
            return data
        }
    }

    struct SetupOutput: Encodable {
        let version = 1
        let scope: CLIStatus
        let rows: [CLIRow] = []
        let truncated = false
        let clientPlan: Output
        let clientSetup: CLISetupReceipt
    }

    func matches(_ scope: CLIStatus) -> Bool {
        guard scope.host == origin.host else { return false }
        if let marked = scope.runOrigin { return ClientSetup.Origin(marked) == origin }
        return true
    }

    func output(scope: CLIStatus, receipt: CLISetupReceipt,
                path: String? = ProcessInfo.processInfo.environment["PATH"]) -> SetupOutput {
        SetupOutput(scope: scope, clientPlan: output(scope: scope, row: nil, path: path, setup: receipt),
                    clientSetup: receipt)
    }

    func output(scope: CLIStatus, row: CLIRow?, path: String? = ProcessInfo.processInfo.environment["PATH"]) -> Output {
        output(scope: scope, row: row, path: path, setup: nil)
    }

    private func output(scope: CLIStatus, row: CLIRow?, path: String?, setup: CLISetupReceipt?) -> Output {
        let found = path?.split(separator: ":").contains { directory in
            guard directory.hasPrefix("/") else { return false }
            let candidate = String(directory) + "/" + runtime.rawValue
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory)
                && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: candidate)
        } == true
        let project = projectDirectory.map { ProjectEvidence(directory: $0, callerVersion: version) }
        let guide = ClientSetup.guide(runtime: runtime, origin: origin, context: .init(scope: scope))
        let observed = row != nil && scope.mode != "parcel"
        let route: String
        if let setup {
            route = "Use the confirmed loopback HTTP proxy for this origin. " + (setup.requiresPassword
                ? "Find this run’s password privately in Capture → Proxy Listener → Show Client Configuration…"
                : "This listener accepts password-free local connections.")
        } else if observed {
            route = "This shared row confirms routing for its connection. Its client and port are unknown. Keep that route if it is yours."
        } else {
            route = guide.route
        }
        let configuration: String?
        let trust: String
        if project != nil {
            configuration = guide.configuration != nil && !observed && scope.hostInspectionActive == true
                ? "Confirm the selected test’s HTTP client and proxy support before configuring this listener. Check its proxy address, authentication and bypass settings privately."
                : nil
            if scope.mode == "project" || (scope.mode == "proxyListener" && scope.hostInspectionActive == false) {
                trust = guide.trust
            } else if scope.hostInspectionActive == true {
                trust = "Client trust is unknown. Check which trust settings the selected HTTP client uses. Use the public CA for this capture if the client needs it."
            } else {
                trust = "Client trust is unknown. Review HTTPS access in Mitten before configuring trust for inspection."
            }
        } else {
            configuration = guide.configuration
            trust = guide.trust
        }
        let next: String
        if !found {
            next = "Check \(runtime.rawValue) on PATH in the shell that will run the test."
        } else if scope.state != "live" {
            next = guide.nextStep
        } else if row?.state == "decoded" {
            next = "Inspection worked for this exchange. Correlate the row with your test before changing settings."
        } else if row?.state == "pending" {
            next = "Use mitten flows wait ID --timeout 10s with this ID before drawing a conclusion."
        } else if row?.state == "failed" {
            next = "Check the client’s reported failure and the selected exchange in Mitten before retrying."
        } else if row?.method == "TLS" && scope.hostInspectionActive == true {
            next = "Keep this route. Check the TLS server name and client trust, then use a fresh connection."
        } else if let project {
            if scope.mode == "project" || origin.isIP || scope.hostInspectionActive != true ||
                (scope.mode == "allApps" && !origin.ordinaryWebRoute && !observed) {
                next = guide.nextStep
            } else if project.versionEvidence == .conflicting {
                next = setup == nil
                    ? "Resolve the conflicting Node.js versions for the selected test before choosing proxy settings. Keep any working route."
                    : "Resolve the conflicting Node.js versions for the selected test and confirm its HTTP client. Match the public CA fingerprint before testing."
            } else if setup != nil {
                next = "Confirm the test’s Node.js version and HTTP client. Match the public CA fingerprint before testing on a fresh connection."
            } else {
                next = "Confirm the selected test’s Node.js version and HTTP client. Keep any working route and check a fresh connection."
            }
        } else if scope.mode == "proxyListener" && runtime == .node && proxyFlag != .documented {
            next = setup == nil
                ? "Check node --version and --use-env-proxy support for built-in fetch. Other libraries may route differently."
                : "Check the selected Node.js version and built-in fetch proxy support. Other libraries may route differently."
        } else if setup != nil {
            next = "Match the public CA fingerprint to the certificate you use, then check a fresh connection from the configured client."
        } else {
            next = guide.nextStep
        }
        return Output(runtime: runtime, runtimeVersion: version, executableOnPath: found, nodeProxyFlag: proxyFlag,
                      origin: origin.url, routeEvidence: observed ? "sharedHost" : "unknown",
                      route: route, configuration: configuration, approval: guide.approval,
                      trust: trust, nextStep: next, undo: guide.undo, project: project)
    }
}
