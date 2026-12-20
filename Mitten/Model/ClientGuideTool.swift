import Foundation

extension ClientSetup {
    /// Guide-only clients do not acquire permission to run through the CLI.
    enum Tool: String, CaseIterable, Identifiable {
        case curl, node, java, python, orbstack

        var id: String { rawValue }
        var title: String {
            switch self {
            case .curl: "curl"
            case .node: "Node.js"
            case .java: "Java / Clojure"
            case .python: "Python"
            case .orbstack: "OrbStack"
            }
        }

        func matches(_ query: String) -> Bool {
            let aliases = switch self {
            case .curl: "curl command line"
            case .node: "node.js nodejs fetch javascript"
            case .java: "java jdk jvm clojure repl httpclient"
            case .python: "python python3 urllib"
            case .orbstack: "orbstack docker container"
            }
            return query.isEmpty || aliases.localizedCaseInsensitiveContains(query)
        }

        func guide(origin: Origin, context: Context) -> Guide {
            if self == .node { return ClientSetup.guide(runtime: .node, origin: origin, context: context) }
            let base = ClientSetup.guide(runtime: .curl, origin: origin, context: context)
            if self == .curl { return base }
            let configuration: String
            let trust: String
            let undo: String
            var command: String?
            switch self {
            case .java:
                if base.command != nil, let peer = context.peer {
                    command = javaProbe(origin: origin, peer: peer, inspect: context.approved == true)
                }
                let manual = "For a dedicated JVM using the listener, set https.proxyHost to 127.0.0.1 and https.proxyPort to the listener port. Check http.nonProxyHosts for loopback, use a proxy-only authenticator and explicitly set SNI for localhost."
                configuration = command != nil
                    ? "Run in an interactive macOS zsh with JDK 21 on PATH. Choose a controlled service where GET / is safe. " + manual
                    : "Try All Apps first. " + manual
                trust = "Java has its own trust settings. For inspection, choose Capture → Public CA Certificate… → Reveal in Finder. "
                    + (command != nil && context.approved == true ? "The command trusts that public CA in memory for inspection. " : "")
                    + "For your own JVM, choose Java Trust Store to create a temporary copy and copy the startup flags. Keep hostname verification enabled."
                undo = command != nil
                    ? "The temporary Java source and test JVM end with the command. Stop only a listener you started. The exported public CA stays on disk."
                    : "Close the test JVM and remove its temporary trust store. Keep shared JDK defaults unchanged."
            case .python:
                configuration = "For urllib.request, use the configured terminal’s HTTPS_PROXY and check that no bypass applies. A library can supply its own proxy or SSL context."
                trust = "Create a default SSL context, add the public CA with load_verify_locations and pass the context to urlopen. Keep normal certificate verification enabled."
                undo = "Close the Python process and exit the configured shell. Leave system trust and shell profiles alone."
            case .orbstack:
                configuration = "From inside an OrbStack container, use host.docker.internal and the listener port to reach the Mac. Container localhost refers to the container. For one Compose service, see Local Project Session."
                trust = "Mount only the public CA read-only in the test container. Configure its client to trust that file. Supply proxy authentication privately."
                undo = "Remove the test container and its temporary settings. The Mac terminal’s environment is separate."
            default: return base
            }
            let live = context.state == "live" && !origin.isIP && context.mode != .project
            let route: String
            if command != nil {
                route = base.route
            } else if live, let peer = context.peer, context.mode == .listener {
                route = "Proxy Listener on the Mac · port \(peer.port). " +
                    (peer.password ? "Password required." : "No password required.")
            } else {
                route = base.route
            }
            return Guide(route: route, configuration: live ? configuration : nil, approval: base.approval,
                         trust: context.mode == .project ? base.trust : context.approved == false
                            ? "An opaque connection uses the service’s usual certificate. " + trust : trust,
                         nextStep: command == nil && live && context.approved == true
                            ? "Send a fresh request from \(title). Compare its marker and status with the service receipt."
                            : base.nextStep, command: command, undo: undo)
        }

        private func javaProbe(origin: Origin, peer: Context.Peer, inspect: Bool) -> String {
            let ca = #""$HOME/Library/Application Support/Mitten/Capture/mitmproxy-ca-cert.pem""#
            let authOption = peer.password ? " -Djdk.http.auth.tunneling.disabledSchemes=" : ""
            let caArgument = inspect ? " " + ca : ""
            var lines = [#"/usr/bin/env -i PATH="$PATH" HOME="$HOME" /bin/zsh -f -c '"#]
            if inspect { lines.append("[[ -r \(ca) ]] || { echo \"Export the public CA first\"; exit 1; }") }
            lines.append(#"""
                scratch=$(/usr/bin/mktemp -d) || exit 1
                trap "/bin/rm -rf -- \"\$scratch\"" EXIT
                trap "exit 130" INT
                trap "exit 143" TERM
                trap "exit 129" HUP
                /bin/cat > "$scratch/MittenProbe.java" <<\MITTEN_JAVA || exit 1
                import java.net.*;
                import java.net.http.*;
                import java.nio.file.*;
                import java.security.KeyStore;
                import java.security.cert.CertificateFactory;
                import java.time.Duration;
                import java.util.*;
                import java.util.concurrent.TimeUnit;
                import javax.net.ssl.*;

                class MittenProbe {
                    public static void main(String[] args) throws Exception {
                        URI origin = URI.create("\#(origin.url)/");
                        int port = \#(peer.port);
                        Duration timeout = Duration.ofSeconds(10);
                        SSLContext tls = SSLContext.getDefault();
                        if (args.length == 1) {
                            KeyStore store = KeyStore.getInstance(KeyStore.getDefaultType());
                            store.load(null, null);
                            try (var input = Files.newInputStream(Path.of(args[0]))) {
                                store.setCertificateEntry("mitten",
                                    CertificateFactory.getInstance("X.509").generateCertificate(input));
                            }
                            var managers = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
                            managers.init(store);
                            tls = SSLContext.getInstance("TLS");
                            tls.init(null, managers.getTrustManagers(), null);
                        }
                        SSLParameters parameters = tls.getDefaultSSLParameters();
                        parameters.setServerNames(List.of(new SNIHostName(origin.getHost())));
                        parameters.setEndpointIdentificationAlgorithm("HTTPS");
                        var builder = HttpClient.newBuilder()
                            .proxy(ProxySelector.of(new InetSocketAddress("127.0.0.1", port)))
                            .sslContext(tls).sslParameters(parameters)
                            .connectTimeout(timeout).followRedirects(HttpClient.Redirect.NEVER);
                        char[] password = null;
                """#)
            if peer.password {
                lines.append(#"""
                        var console = System.console();
                        if (console == null) throw new IllegalStateException("Use an interactive terminal");
                        password = console.readPassword("Proxy password: ");
                        if (password == null || password.length == 0) {
                            throw new IllegalArgumentException("Proxy password required");
                        }
                        char[] secret = password;
                        builder.authenticator(new Authenticator() {
                            @Override protected PasswordAuthentication getPasswordAuthentication() {
                                if (getRequestorType() == RequestorType.PROXY
                                    && "127.0.0.1".equals(getRequestingHost())
                                    && port == getRequestingPort()
                                    && "Basic".equalsIgnoreCase(getRequestingScheme())) {
                                    return new PasswordAuthentication("mitten", secret);
                                }
                                return null;
                            }
                        });
                """#)
            }
            lines.append(#"""
                        String marker = UUID.randomUUID().toString();
                        var request = HttpRequest.newBuilder(origin).timeout(timeout)
                            .header("X-Mitten-Probe", marker).GET().build();
                        System.out.println("X-Mitten-Probe: " + marker);
                        var client = builder.build();
                        try {
                            var response = client.sendAsync(request, HttpResponse.BodyHandlers.discarding());
                            System.out.println(response.get(10, TimeUnit.SECONDS).statusCode());
                        } finally {
                            client.shutdownNow();
                            if (password != null) Arrays.fill(password, (char) 0);
                        }
                    }
                }
                MITTEN_JAVA
                java --class-path "$scratch" --source 21 -Djdk.httpclient.disableRetryConnect=true\#(authOption) "$scratch/MittenProbe.java"\#(caArgument)
                '
                """#)
            return lines.joined(separator: "\n")
        }
    }
}
