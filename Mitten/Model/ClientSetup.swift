import Foundation

/// Local guidance only. No probe, command execution, trust change or client credential.
enum ClientSetup {
    enum Runtime: String, CaseIterable, Identifiable, Encodable {
        case curl, node
        var id: String { rawValue }
        var title: String { self == .curl ? "curl" : "Node.js" }

        func matches(_ search: String) -> Bool {
            let terms = self == .curl ? "curl command line" : "node.js nodejs fetch javascript"
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            return query.isEmpty || terms.localizedCaseInsensitiveContains(query)
        }
    }

    /// Accept a single unambiguous authority shared by curl, Node and Mitten.
    /// Only the reconstructed form may appear in a shell command.
    struct Origin: Equatable {
        let host: String
        let port: UInt16
        let isIP: Bool
        var url: String { "https://" + host + (port == 443 ? "" : ":\(port)") }

        init?(_ raw: String) {
            guard raw.utf8.count <= 269, raw.utf8.allSatisfy({ $0 < 128 }),
                  let parts = raw.wholeMatch(of: #/https:\/\/(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9.-]+)(?::([1-9][0-9]{0,4}))?\/?/#),
                  let port = UInt16(parts.2 ?? "443"),
                  let key = AppIdentity.domainKey(String(parts.1)), key == parts.1.lowercased(),
                  !key.split(separator: ".").contains(where: { $0.hasPrefix("-") || $0.hasSuffix("-") })
            else { return nil }
            let ipv4 = key.split(separator: ".").count == 4 && key.utf8.allSatisfy { $0 == 46 || (48...57).contains($0) }
            // A numeric final label can make URL clients interpret a DNS
            // spelling as a short, hexadecimal or octal IPv4 address.
            if !key.hasPrefix("["), let last = key.split(separator: ".").last,
               last.allSatisfy(\.isNumber) || (last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit)) {
                guard ipv4, key.split(separator: ".").allSatisfy({ UInt8($0).map(String.init) == String($0) }) else { return nil }
            }
            self.host = key
            self.port = port
            isIP = ipv4 || key.hasPrefix("[")
        }

        var ordinaryWebRoute: Bool {
            !isIP && host != "localhost" && !host.hasSuffix(".localhost") && [80, 443, 8080, 8443].contains(port)
        }
    }

    struct Context {
        enum Mode { case allApps, listener, project, offline }
        struct Peer {
            let port: Int
            let password: Bool
        }

        let mode: Mode
        let state: String
        let approved: Bool?
        var peer: Peer?
        var projectOrigins: [Origin]?

        var title: String {
            let name = switch mode {
            case .allApps: "All Apps"
            case .listener: "Proxy Listener"
            case .project: "Local Project"
            case .offline: "Parcel sample"
            }
            return "\(name) · \(state.capitalized)"
        }

        #if DEBUG
        static let preview = Context(mode: .listener, state: "live", approved: true,
                                     peer: Peer(port: 9191, password: true))
        #endif
    }

    struct Guide {
        let route: String
        let configuration: String?
        let approval: String
        let trust: String
        let nextStep: String
        let command: String?
        let undo: String
    }

    static func guide(runtime: Runtime, origin: Origin, context: Context) -> Guide {
        let live = context.state == "live"
        let project = context.mode == .project
        let listener = context.mode == .listener ||
            (context.mode == .allApps && !origin.ordinaryWebRoute && context.peer != nil)
        let peer = listener ? context.peer : nil
        let route: String
        if project {
            route = "Use Session Details for the project’s proxy, allowed origins and client file."
        } else if !live && context.state != "paused" {
            route = "Use All Apps for ordinary web ports, Proxy Listener for explicit routing or Local Project for one supported origin."
        } else if let peer {
            route = "HTTP proxy 127.0.0.1:\(peer.port). " + (peer.password
                ? "Get this run’s password from Capture → Proxy Listener → Show Client Configuration… and enter it at the hidden prompt." : "No password for this run.")
        } else if listener {
            route = "See Capture → Proxy Listener → Show Client Configuration for this run’s port and authentication."
        } else if origin.ordinaryWebRoute {
            route = "Try the current All Apps route first. An existing tunnel confirms routing for that connection."
        } else {
            route = ["localhost", "127.0.0.1", "[::1]"].contains(origin.host) || origin.host.hasSuffix(".localhost")
                ? "All Apps skips localhost until you watch the port. Choose Capture → Watch Localhost Ports… before adding a proxy."
                : "All Apps normally skips nonstandard ports. Check coverage before adding a proxy."
        }

        let approval: String
        if project {
            approval = "The project limits inspection to its configured origins."
        } else if origin.isIP {
            approval = "IP literals may omit the TLS server name. Proxy inspection requires matching names."
        } else if context.approved == true {
            approval = "Exact host approved. Reconnect with the same TLS server name."
        } else if context.approved == false {
            approval = listener ? "Exact host unapproved. App approvals do not apply to the listener."
                                : "No exact host approval. An app or service approval may still apply."
        } else {
            approval = "Exact host approval is unknown. Review HTTPS access in Mitten."
        }

        let configuration: String?
        if listener && live && !origin.isIP {
            configuration = switch runtime {
            case .curl:
                "Use --proxy for this request. Clear any matching bypass and let curl prompt for the password if required."
            case .node:
                "For built-in fetch, use HTTPS_PROXY and --use-env-proxy (Node 22.21+ on 22.x or 24.5+). Any password goes in the child environment. For other versions or libraries, check proxy support first or use curl."
            }
        } else {
            configuration = nil
        }
        let trust: String
        if project {
            trust = "Use the project’s own public CA from the client configuration."
        } else if listener && context.approved == false {
            trust = "This tunnel uses the origin’s usual trust. After approval, check the public CA for a new connection."
        } else {
            let option = runtime == .curl ? "--cacert" : "NODE_EXTRA_CA_CERTS at startup for built-in fetch"
            trust = "Client trust is unknown. For inspection, choose Capture → Public CA Certificate… → Reveal in Finder and use \(option)."
        }

        let next: String
        var command: String?
        if !live {
            switch context.state {
            case "paused": next = "Resume recording before testing a fresh connection."
            case "starting", "stopping": next = "Wait for capture to settle, then check again."
            case "ready": next = "Start the approved capture when ready, then check again."
            default: next = "Start or share a live capture for this destination."
            }
        } else if project {
            next = context.projectOrigins?.contains(origin) == true
                ? "Use this origin with the project client configuration. Keep the file private."
                : "Confirm this exact origin and port in Session Details before testing."
        } else if origin.isIP {
            next = "Use the service’s DNS name or a supported Local Project Session."
        } else if !listener && !origin.ordinaryWebRoute {
            next = "Check for a tunnel. If absent, try Proxy Listener alongside All Apps or a Local Project Session."
        } else {
            if context.approved != true {
                next = "Select a fresh TLS tunnel and review Inspect HTTPS… for this host."
            } else if peer != nil {
                next = "Look for the printed marker in the request headers. Even a decoded 422 confirms inspection."
            } else if listener {
                next = "Open Capture Setup → Client Setup to preview a fresh marked request. Match the printed marker in Mitten."
            } else {
                next = "Keep the current route and check for a fresh request in Mitten. If it stays opaque, check the TLS server name and client trust."
            }
            // Only the native guide has a confirmed peer. Never guess a port or
            // emit a runnable proxy command from a read-only CLI status.
            if let peer {
                command = probe(runtime: runtime, origin: origin, peer: peer, inspect: context.approved == true)
            }
        }
        return Guide(route: route, configuration: configuration, approval: approval, trust: trust, nextStep: next, command: command,
                     undo: command != nil
                        ? "Settings end with the command. Stop only a listener you started. The exported public CA stays on disk."
                        : "Viewing this guide changes nothing. Leave existing sessions in place.")
    }

    /// A clean, one-request macOS shell example. The printed marker is also
    /// visible to the origin. Neither client follows redirects or prints bodies.
    private static func probe(runtime: Runtime, origin: Origin, peer: Context.Peer, inspect: Bool) -> String {
        let ca = #""$HOME/Library/Application Support/Mitten/Capture/mitmproxy-ca-cert.pem""#
        let proxy = "127.0.0.1:\(peer.port)"
        var lines = [#"/usr/bin/env -i PATH="$PATH" HOME="$HOME" /bin/zsh -f -c '"#]
        if inspect { lines.append("[[ -r \(ca) ]] || { echo \"Export the public CA first\"; exit 1; }") }
        lines.append(#"marker=$(/usr/bin/uuidgen) || exit 1"#)
        lines.append(#"echo "X-Mitten-Probe: $marker""#)
        switch runtime {
        case .curl:
            let auth = peer.password ? " --proxy-user mitten" : ""
            let trust = inspect ? " --cacert \(ca)" : ""
            lines.append("""
                /usr/bin/curl -q -sS -o /dev/null --max-time 10 \\
                  --proxy http://\(proxy)\(auth)\(trust) \\
                  -H "X-Mitten-Probe: $marker" -w "%{http_code}\\n" \(origin.url)/
                """)
        case .node:
            if peer.password {
                lines.append(#"read -rs "pw?Proxy password: " </dev/tty || exit 1"#)
                lines.append(#"[[ "$pw" =~ ^[0-9a-f]{64}$ ]] || exit 1"#)
            }
            let auth = peer.password ? "mitten:$pw@" : ""
            if inspect { lines.append("export NODE_EXTRA_CA_CERTS=\(ca)") }
            lines.append("""
                export HTTPS_PROXY="http://\(auth)\(proxy)"
                node --use-env-proxy -e "
                  fetch(process.argv[1], {
                    redirect: \\"manual\\", signal: AbortSignal.timeout(10000),
                    headers: {\\"X-Mitten-Probe\\": process.argv[2]}
                  }).then(r => { console.log(r.status); r.body?.cancel() })
                    .catch(() => { console.error(\\"Request failed\\"); process.exitCode = 1 })
                " \(origin.url)/ "$marker"
                """)
        }
        lines.append("'")
        return lines.joined(separator: "\n")
    }
}

extension ClientSetup.Context {
    @MainActor init(capture: CaptureSession, host: String) {
        let mode: Mode = switch capture.mode {
        case .allApps: capture.isParcelSample ? .offline : .allApps
        case .localProject: .project
        case .proxyListener: .listener
        }
        let state: String = switch capture.phase {
        case .idle: mode == .offline ? "offline" : "idle"
        case .starting: "starting"
        case .stopping: "stopping"
        case .live: capture.recoveringPolicy ? "starting" : capture.currentPolicy?.paused == true ? "paused" : "live"
        }
        self.init(mode: mode, state: state, approved: capture.liveGuideSession == nil ? nil : capture.isHTTPSInspectionActive(.domain(host)))
        if capture.listenerState == .live, !capture.listenerCommandInFlight, let listener = capture.listener {
            peer = Peer(port: listener.port, password: listener.requiresPassword)
        }
        projectOrigins = capture.localProjectDetails?.origins.compactMap(ClientSetup.Origin.init)
    }

    init(scope: CLIStatus) {
        let mode: Mode = switch scope.mode {
        case "proxyListener": .listener
        case "allApps": .allApps
        case "project": .project
        default: .offline
        }
        self.init(mode: mode, state: scope.state, approved: scope.hostInspectionActive)
        if let origin = scope.runOrigin.flatMap(ClientSetup.Origin.init) { projectOrigins = [origin] }
    }
}
