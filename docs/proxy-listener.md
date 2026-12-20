# Route a development client through Mitten

Use Proxy Listener when your client accepts HTTP proxy settings and calls several services. For a single Loopback or private Compose origin with marked test runs, use a [Local Project Session](local-project-session.md).

## Start and connect

1. With capture stopped, choose **Capture → Proxy Listener → Start Standalone…**. This path works without the Network Extension. If All Apps is already live, choose **Enable Alongside All Apps…** instead. Existing All Apps routing continues.
2. Choose a free port from 1024 to 65535. The default is 9191. Leave **Require a password** on unless you want to [connect without credentials](#connect-without-credentials). Click **Start Listener**. Mitten binds to `127.0.0.1` and leaves system proxy settings alone.
3. Choose **Capture → Proxy Listener → Show Client Configuration…**. Use **Copy Proxy URL** for the HTTP proxy address for both HTTP and HTTPS. It contains only the scheme, host and port. With password protection on, enter `mitten` as the username and copy the password separately. The eye button reveals it. Keep it out of shell history, screenshots, logs and agent prompts.
4. Make a fresh request. An HTTPS connection starts as a tunnel unless the CONNECT destination and the TLS server name (SNI) both match an approved exact host. A missing or different SNI keeps the connection opaque. For decoded requests, review **Capture → HTTPS Certificate…**, approve the exact host and configure the client to trust Mitten’s public CA. Reconnect. App identity approvals do not apply to proxy clients.

For curl, set `TEST_URL` to your own controlled endpoint. This command asks for the proxy password interactively. Change the port to match Mitten. The empty no-proxy list allows a local test URL to reach the listener.

```sh
curl --proxy http://127.0.0.1:9191 --proxy-user mitten --noproxy '' "$TEST_URL"
```

For a client with its own CA store, use **Capture → Public CA Certificate…**. For example, add `--cacert "$MITTEN_PUBLIC_CA"` to curl for an approved host once you have exported the public certificate. The client needs the origin's usual trust for opaque tunnels. Mitten must also trust the upstream service.

**Java and Clojure.** With All Apps, first check whether the Network Extension already routes the JVM connection. A decoded response needs no extra proxy setup. If you see a tunnel, check exact host approval and the trust store used by that JVM or HTTP client. Routing through the extension leaves that trust store unchanged. For localhost or other traffic outside All Apps, use a dedicated listener or a [Local Project client](local-project-session.md#send-a-request-from-a-host-clojure-repl).

For a dedicated JVM test, set `http.proxyHost` and `https.proxyHost` to `127.0.0.1` and both proxy ports to the selected port. The JDK normally skips loopback. The [Clojure test](../Tests/listener_origin.py) uses an isolated JDK 21 process with an empty `http.nonProxyHosts`, a temporary trust store and a proxy-only [authenticator](../Fixtures/listener_client.clj). It permits Basic proxy authentication for CONNECT only in that test process. Avoid changing JVM-wide defaults on a shared service. JDK 21 can omit SNI for `localhost`. The fixture sets that name explicitly on the test socket and retains certificate verification.

## Client Setup

Open **Capture Setup → Client Setup**, search for **curl**, **Node.js**, **Java / Clojure**, **Python** or **OrbStack** and enter an HTTPS origin such as `https://localhost:18443`. Leave out paths, credentials and query strings. Opening the guide sends no request. A TLS tunnel already confirms routing for that connection. Keep an existing All Apps route if it works. For a running Local Project, use **Session Details** and its own client configuration.

For an explicit proxy, start the listener and wait for **Live**. The curl, Node.js and Java / Clojure guides show the current port and a **Copy Command** button for DNS hosts. Python and OrbStack have manual guides. A companion is suggested for localhost and nonstandard ports. IP literals can omit the TLS name needed for inspection.

### Test Connection

With a manually started standalone listener or a companion listener recording, enter a DNS origin such as `https://localhost:18443`. Choose **Test Connection…** and review the exact URL, local port and inspection setting. Only choose **Send GET /** if the service can safely receive a GET at its root. Cancel during review sends nothing. Active rules apply, including mocks, Map Remote and breakpoints.

Mitten uses macOS curl for this check in every guide. It starts a clean curl process with a temporary proxy and a random `X-Mitten-Probe` header. The service can see that header. Curl does not follow redirects or reuse browser cookies. It checks TLS and uses the active public capture CA for an approved host. The test makes no changes to trust or proxy settings and requires no CLI grant. Use **Copy Command** in the Node.js or Java / Clojure guide to test that runtime separately.

- **HTTPS inspected** reports the status of the matching decoded exchange. HTTP 422 can mean inspection worked and the service rejected the request. Check any mock or mapping notice before attributing the status to the origin.
- **TLS tunnel only** confirms routing. Check the exact host approval and TLS name. If curl reports a certificate error, check the certificate name, issuer and client trust.
- A **407** indicates proxy authentication failed. For **No connection observed**, confirm the listener is still live. If evidence is missing or ambiguous, use the displayed probe ID to look for the request in Mitten. A successful proxy connection alone gives no HTTP status.

Curl uses a ten-second timeout and a 1 MiB response limit. The app allows up to two more seconds for capture events. Cancel during a running test stops the local attempt and keeps the ID available. It cannot undo a request that already reached the service. Editing the destination, changing guides, dismissing Client Setup or stopping the listener clears the check.

### Launch Configured Terminal

Use this for several HTTPS calls to the same host and port. With a manually started Proxy Listener recording, approve HTTPS inspection for the exact DNS host. In **Capture Setup → Client Setup**, enter the origin, click **Launch Configured Terminal…**, review the destination and listener, then choose **Open Terminal**. No CLI grant is needed. Opening the window sends no test request.

The new Terminal window starts an interactive zsh in your home directory without your usual shell profiles. Change to your project directory. The launcher sets `HTTPS_PROXY`, an empty `NO_PROXY`, `NODE_USE_ENV_PROXY=1`, `CURL_CA_BUNDLE` and `NODE_EXTRA_CA_CERTS` for that shell. Mitten hands the temporary relay credential to a single local zsh process running as your macOS account over a private socket. Use a trusted account and trusted programs. The shell and its children can read the credential and the public CA file. The general listener password and Mitten grant stay out of the shell environment. Avoid printing the environment or logging proxy headers.

Try a safe URL on the reviewed origin in that window. Substitute your own origin and script.

```sh
ORIGIN=https://localhost:18443
curl -q "$ORIGIN/"
node --use-env-proxy ./test.mjs "$ORIGIN"
```

The relay allows up to eight concurrent CONNECTs to the chosen host and port. Other destinations through this proxy are refused. Clients that ignore proxy settings can still connect directly. Plain HTTP is outside this setup. Active capture rules still apply. Check Node’s built-in fetch support and verify a fresh exchange in the inspector.

- **Python** can use the proxy environment with `urllib.request`. Create the context with `ssl.create_default_context()`, add the public CA with `context.load_verify_locations(cafile=os.environ["CURL_CA_BUNDLE"])` and pass `context=context` to `urlopen`.
- **Java / Clojure** uses its own proxy and trust settings. Follow the [JVM instructions](#start-and-connect) for a dedicated client.
- **OrbStack** containers have their own environment. Use `host.docker.internal` and the listener port for the proxy on the Mac. Mount only the public CA read-only and pass any listener credential privately. For a private Compose service use a [Local Project Session](local-project-session.md). Avoid passing the terminal’s relay URL into a container.

Type `exit` or close the configured shell to release its relay and temporary file. **Client Setup → Disconnect** revokes the relay without closing your window or stopping the listener. The shell can still contain unusable proxy settings, so exit it. Pause, listener changes, loss of HTTPS approval, capture Stop and Quit also end access. Opening another configured terminal requires a new review.

### Test Java

Choose **Java / Clojure**, enter the HTTPS origin, then choose **Copy Command**. Run it in Terminal with JDK 21 on your PATH. It starts a temporary Java client and prompts privately if the listener requires a password. For an inspected host, the client loads Mitten’s exported public CA in memory. Your JDK trust store and running Clojure REPL stay unchanged. To configure your own JVM, follow the [Java and Clojure instructions](#start-and-connect).

### Use a temporary Java trust store

For an existing Java app or Clojure REPL, open **Capture Setup → Client Setup → Java / Clojure → Java Trust Store…**. You can do this before entering an origin. The generated Java command already handles trust for its own request.

1. Choose **JDK defaults** to include the preferred JDK’s `cacerts` roots, or **Existing trust store** to choose your project’s JKS or PKCS12 file and enter its password. Mitten needs a JDK 17 or later registered with macOS. A custom store must be a regular file up to 16 MiB with trusted certificate entries and no keys.
2. Choose **Create Temporary Trust Store**. Mitten adds its public CA to a new certificate-only PKCS12 file. It leaves the source, JDK defaults and macOS trust unchanged. The source password goes to the local JDK through a pipe and is absent from the flags.
3. Choose **Copy JVM Flags**. Save your original settings, then replace the test JVM’s existing trust store options with those flags. Leave out any old trust store password. In Terminal, put the flags after `java` and before the main class or `-jar`. For IntelliJ, use the run configuration’s VM options. Restart the JVM. A client with its own SSL context may ignore the [JSSE defaults](https://docs.oracle.com/en/java/javase/21/security/java-secure-socket-extension-jsse-reference-guide.html).
4. Configure routing and approve inspection separately. **The JVM can trust certificates Mitten issues for any host.** Use a dedicated test process. Stop it, restore its original options and choose **Remove Temporary Trust Store** in the same sheet when finished. The copy persists across Mitten restarts until removed. Recreate it when the source roots or Mitten CA change.

For manual setup, choose **Export Certificate…** and save the public PEM to a new file. This works without a JDK. Keep the private signing key in Mitten’s capture directory.

### Run a client-specific command

1. Check the origin and listener before running the example. Use a controlled service where a GET to `/` is safe. Java may retry a GET if the connection drops before a response, so use a service that can safely handle a repeat. Each command sends a request with a fresh `X-Mitten-Probe` UUID visible to the service. It prints the marker and HTTP status, discards the response body and leaves redirects unfollowed.
2. Run the command in macOS zsh. If prompted, enter this listener’s password privately. Curl prompts directly. The Node example passes the password in the child process’s proxy environment. Use a trusted Node executable and avoid tools that record the environment. Never paste the password into the command or an agent conversation.
3. Before approval, look for a new tunnel. The origin still needs its usual trust. To inspect, select the connection, choose **Inspect HTTPS…** and review the exact domain. Choose **Capture → Public CA Certificate… → Reveal in Finder**. Reopen the guide and copy the updated command. It uses this public PEM with `--cacert` for curl or [`NODE_EXTRA_CA_CERTS`](https://nodejs.org/api/cli.html#node_extra_ca_certsfile) for Node.
4. Match the printed UUID to **Request → Headers** in Mitten. A decoded 422 confirms inspection and lets you investigate the request. Check for a mock or map before attributing a response to the service. If the listener or approval changes, discard the old command.

These examples start a clean child environment with your home directory and PATH. They leave the parent shell, global proxy and existing capture alone. A project’s custom CA, proxy bypass or HTTP library may behave differently. The Node example uses built-in `fetch` with [`--use-env-proxy`](https://nodejs.org/api/cli.html#--use-env-proxy), available on Node 22 from 22.21.0 and on 24.5.0 and later. On the tested Node 26.7.0 build, `HTTPS_PROXY` alone left the request direct.

The temporary settings end with the command, including on failure or Ctrl-C. Stop only a listener you started for the test. The public export and any inspection or account trust you chose remain in place. Review **Capture → HTTPS Certificate…** to undo those approvals when finished. For read-only CLI guidance, see [Plan a client setup](cli.md#plan-a-client-setup). To keep a protected listener password out of the test process, use [client run](cli.md#run-one-local-test) in your terminal.

## Connect without credentials

For clients that cannot supply proxy credentials, turn off **Require a password** before starting. Leave **both username and password blank** in the client. For the curl command above, omit `--proxy-user mitten`.

Any app or user on this Mac can then send requests through Mitten, even while recording is paused. Existing exact host approvals and Any App rules still apply. The open lock in the toolbar identifies this mode. Stop the listener when you finish. Mitten remembers the port and resets password protection on the next start. CLI-controlled starts always require credentials.

## Inspect and stop

Listener traffic has no verified application identity. Use Any App rules and check recorded outcomes in the inspector. An Any App rule can also affect matching traffic in All Apps when both are active. Pause suspends recording while routing continues. Open a fresh proxy connection for a different destination. Mitten rejects a destination change on an existing connection.

For a standalone run, choose **Stop Capture**. Alongside All Apps, choose **Capture → Proxy Listener → Stop Proxy Listener** to close just the explicit listener. Remove the proxy settings from the test client before retrying directly. A client still configured for the stopped listener can fail to connect. Each protected run gets a new password.

If the port is occupied, choose another. For a 407 response, check the active listener’s credentials and whether the client supports authenticating HTTPS proxy connections. For a missing request, check client proxy bypass rules and connection reuse. For an opaque tunnel, check host approval and client trust separately.

If a listener change fails alongside All Apps, check the capture status before retrying. Mitten tries to restore the previous settings and may disconnect existing proxy clients. If it cannot verify that the previous setup is running, it ends capture. Remove the test client's proxy settings, restart capture and use the current credentials when reconnecting.
