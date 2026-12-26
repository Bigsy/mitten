# Inspect HTTPS and WebSockets with the Mitten CLI

Use the CLI to observe a reproduction without taking focus from the app you’re debugging. The running Mitten app shares a temporary, read-only view of an existing session. With separate approval, the CLI can also start, pause, resume and stop one All Apps or standalone proxy capture. The app accepts no test commands over its grant socket. With your [separate local approval](#run-one-local-test), the CLI can launch a curl or Node.js test in your terminal. Changing rules or trust, approving HTTPS inspection and installing extensions stay with you.

## Use the installed CLI

Choose **Mitten → Install Command Line Tool…** to link `~/.local/bin/mitten` to the CLI inside the running app. To install the agent instructions, choose **Mitten → Install Agent Skill…** and select the agents you use. The welcome screen’s optional **Install Both…** opens a combined review. Skip it to continue without installing anything. You can use either tool independently.

Mitten suggests agents whose configuration folders already exist. You can change the selection before installing.

| Agent | Link to the bundled skill |
| --- | --- |
| [Codex](https://developers.openai.com/codex/skills/) | `~/.agents/skills/mitten` |
| [Claude Code](https://code.claude.com/docs/en/skills) | `~/.claude/skills/mitten` |
| [Pi](https://docs.pi.dev/latest/skills) | `~/.pi/agent/skills/mitten` |
| [OpenCode](https://opencode.ai/docs/skills/) | `~/.config/opencode/skills/mitten` |

If several paths resolve to the same skills folder, Mitten creates one link for the group. Restart the agent if the skill hasn’t appeared. These links grant no access to traffic. Sharing still requires **Capture → CLI Access…**.

Run `command -v mitten` and `mitten --help` in your terminal. Mitten can see a different PATH from your shell. If your shell cannot find the link, use `export PATH="$HOME/.local/bin:$PATH"` for the current session. Mitten leaves shell profiles untouched.

Before moving or deleting the app, choose **Mitten → Manage Command Line Tool…** or **Manage Agent Skill…** and select **Uninstall…**. Only links to this copy are removed. If another file or link already occupies a destination, review it yourself before retrying. Mitten never replaces it.

You can also run the bundled CLI without installing a link. For an app in Applications, use

```sh
export PATH="/Applications/Mitten.app/Contents/Resources/CLI:$PATH"
mitten --help
```

This works without a checkout or a running capture. Installation leaves your shell settings alone. If you move the app, use the new path. The bundled command always uses its own app and rejects a conflicting `MITTEN_APP`. In a shell that still selects another build, check `command -v mitten` and use the full path to the matching command.

For local development, build with `make build` and use the Debug app’s `Contents/Resources/CLI` directory instead. You can also use `Scripts/mitten` from the checkout in place of `mitten`. Only this source wrapper uses `MITTEN_APP` to choose a build, defaulting to `/Applications` and then `~/Applications`.

```sh
MITTEN_APP="$PWD/DerivedData/Build/Products/Debug/Mitten.app" Scripts/mitten --help
```

Both wrappers check the app’s integer v1 protocol declaration before launch. Exit 7 can indicate an incompatible build, a misplaced wrapper or a conflicting override. Use the app that issued the grant. Never try an unknown executable directly with `--cli`. It can open the GUI and start normal capture.

## Try the offline sample

1. Open Mitten and choose **Help → Open Parcel Sample**.
2. Open **Capture → CLI Access…**. For the sample, tick the option to share the JSON `error` field and choose **Share for 5 Minutes**.
3. Choose **Copy Export Command** and paste it into the shell that will run the CLI. It sets `MITTEN_GRANT` to a temporary file path. You can also pass `--grant /absolute/path/to/grant` before the command. Leave Mitten running and close the sheet.
4. Find the two requests.

```sh
mitten status --json
mitten flows list --limit 5
```

Use the `id` of the 422 row for `FAILED_ID` and the 201 row for `RETRY_ID` below. The sample error is “quantity must be positive”.

```sh
mitten flows show FAILED_ID
mitten flows body FAILED_ID --field error
mitten flows diff FAILED_ID RETRY_ID
```

## WebSockets

Start All Apps capture or a standalone Proxy Listener, or open a native recording. For live `wss://` traffic, [enable HTTPS inspection](development-mocks.md#inspect-https) and reconnect the client. Local Project Sessions don’t support WebSocket upgrades.

1. Choose **Capture → CLI Access… → WebSockets**. Enter a host such as `api.parcel.test` or `api_gateway` without a port or path. This covers plain WS and inspected WSS across all clients and ports, including hidden rows and connections already open.
2. Leave the checkboxes off for metadata. Enable **Share message payloads and close reasons** to read or search content. Live sessions offer separate permissions for sending and breakpoints.
3. Choose **Share WebSockets for 5 Minutes**. Use **Copy Export Command** in your terminal. Keep the grant file private. A WebSocket grant works only with `ws` commands.

```sh
mitten ws list
mitten ws show "$id"
mitten ws messages "$id" --direction received --limit 10
mitten ws search "$id" --text 'order'
mitten ws watch "$id" --timeout 30s --jsonl
```

Set `id` to a connection’s `id` from the list. These aliases last for one grant. Check `secure`, `opened` and `state` to identify the connection. Compare with the app before sending if several connections look alike. Saved recordings support list, show, messages and search only.

**Reading results.** Each command returns JSON. Check `scope.host`, `scope.saved` and `scope.permissions`. Message rows include a per-connection sequence number, Unix timestamp in seconds, direction, kind and byte count. With permission, complete UTF-8 text appears in `text`. Binary and truncated previews use `base64`. Text search ignores case and covers retained text only. `sent` means client to server and `received` means server to client.

List, messages and search return up to 20 rows by default. Use `--limit 1` through `--limit 100`. If `more` is true, pass the returned `cursor` as `--after` on the same command. Large payloads can shorten a page. A `gap` indicates missing sequences, including [evicted messages](inspector.md#what-the-recording-keeps).

**Watching.** Wait for the first record before reproducing an issue. It reports the current cursor. Subsequent observations include new messages, breakpoint changes and closure. Choose a timeout of 1–60 seconds. The default is 30. The watch interval starts after the first record is written. Use `--jsonl` to stream records, or read the default JSON array after completion. Drain stdout and check the exit code. A detected gap, unfinished page at timeout or missed final poll returns 8. If a slow reply or output write prevents the final poll, treat the records as partial coverage.

### Send and pause WebSocket messages

On a live test connection, **Allow sending and replaying messages** permits these commands. Sending targets the server by default. Replay uses the original direction and requires a complete retained payload.

```sh
mitten ws send "$id" --text '{"subscribe":"orders"}'
mitten ws send "$id" --direction received --base64 'AAEC'
mitten ws replay "$id" --message 4
```

**Allow message breakpoints and edits** permits a one-shot pause in either direction. Check `connections[0].held.sequence` with `show` and substitute that number for `7` below.

```sh
mitten ws break "$id" --direction received
mitten ws show "$id"
mitten ws resume "$id" --message 7 --text '{"state":"packed"}'
```

Omit the replacement to resume unchanged. Use `--base64` for a binary replacement. Use `mitten ws drop "$id" --message 7` to discard the held message or `mitten ws cancel "$id"` to cancel a breakpoint before it fires. A grant can change only breakpoints it armed. A hold can delay both directions and resumes unchanged after 30 seconds or earlier under load. Revoking the grant requests cancellation or unchanged release of its pending breakpoints.

You can send or replay while a breakpoint is armed. For example, arm a breakpoint on `received`, then send a test message to the server to trigger its reply. Once a message is held, resume or drop it before sending again.

Text and decoded binary sends and edits are limited to 16 KiB. If a value starts with a hyphen, use the equals form, such as `--text=-ping` or `--text=--json`. Commands act on a real connection. Keep secrets out of shell arguments. Success confirms an engine action, not peer processing. If the outcome is unconfirmed, inspect the connection before retrying.

## Inspect an opened native capture

Use this when the failing run has ended and the developer has a `.mitten` recording. Keep the file in Mitten. The CLI only needs a temporary grant path, and never takes the path of the capture.

Opening a [redacted report](privacy.md#create-a-redacted-report) leaves any existing grant attached to the traffic behind the viewer. The CLI has no access to the `.mittenreport` through that grant. Check the underlying recording and scope before sharing.

1. In Mitten, choose **File → Open Capture…** and open the native recording. Check that it is the intended file. Finish any note or replay work first.
2. Open **Capture → CLI Access…**. Enter one exact ASCII host such as `api.parcel.test`, without a scheme, port or wildcard. An IPv4 address or bracketed IPv6 address is also valid. Review the scope and choose **Share for 5 Minutes**.
3. Choose **Copy Export Command** and run it in the agent's shell. Verify the returned host, `scope.mode` of `savedCapture`, `scope.state` of `offline` and grant-local session before using results.

```sh
mitten saved status --json
mitten saved flows list --method POST --status 4xx --limit 5 --json
mitten saved flows list --method POST --status 2xx --limit 5 --json
mitten saved flows list --state interrupted --limit 20 --json
```

Replace `FIRST_ID` and `SECOND_ID` with two IDs from this grant. `diff` shows the two recorded rows. Check that the operations belong together in the app before calling the second a retry. The CLI cannot establish that from the method and status alone.

```sh
mitten saved flows show FIRST_ID --json
mitten saved flows diff FIRST_ID SECOND_ID --json
```

The snapshot covers all ports and applications for the host, including matching rows hidden by the current filter. HTTPS matches the row's own URL authority. An opaque TLS record needs its own matching DNS server name. Plain HTTP, HAR imports, local sends and replays are excluded. Each grant gets new IDs. The list shows the newest matching rows first. If `truncated` is true, narrow the filters or raise `--limit` from its default of 20 to at most 100.

| State | What the recording supports |
| --- | --- |
| `decoded` | An HTTP status was recorded. A mock could have supplied it. |
| `failed` | An error was recorded. A status can still be present. |
| `interrupted` | The exchange was incomplete. A recorded status may come from headers alone. |
| `opaqueEnded` | The tunnel was open when the recording ended. Its later outcome is unknown. |
| `opaqueClosed`, `opaqueError` | The tunnel closed or reported an error. The HTTP outcome is unknown. |

Every row is historical. Missing `milliseconds` means no reliable duration was available. A method outside the supported vocabulary appears as `OTHER`. The [saved output schema](cli-saved-output-v1.schema.json) limits the record to scope, order, grant-local IDs, method, state, optional status and duration, and list truncation. It contains no filename, path, app, note, rule, header or body.

There is no watch, wait, offer, rule explanation or capture control for a saved grant. Use **Capture → Stop CLI Sharing** to revoke it. Closing the window, beginning a file operation or editing the recording can also end access. Save any edits you want to retain before reopening the file and sharing a fresh snapshot.

## Watch a live failure

Start All Apps capture, a standalone [Proxy Listener](proxy-listener.md) or a Local Project Session. Select an HTTPS request or TLS tunnel and open **Capture → CLI Access…**. Check the exact host or type its ASCII name. The grant covers **all clients and ports** for that host within this session. Start with metadata only. Copy the export command into the observing shell. Enabling a companion listener ends All Apps sharing. Stop the companion before sharing again.

```sh
mitten flows watch --from now --timeout 45s --jsonl
```

Wait for the first line, reproduce the issue and check the following batches. A watch begins at its first cursor. Use `flows list` for traffic already observed since sharing began. For a retry, reuse the grant and compare the two IDs. To find responses in the 400 range, use `flows list --status 4xx`. Drop the filter to include pending requests, transport failures and TLS tunnels.

- Live sharing admits new requests and tunnels after sharing starts. Earlier rows, local replays, HTTP, arbitrary saved files and HARs are outside live sharing. The built-in Parcel sample is a separate offline mode.
- Decoded traffic matches the requested host in the original HTTPS URL. A client can provide that name. It does not verify which server answered. Opaque tunnels match the TLS server name when available. A missing name, incomplete URL or a subdomain does not match.
- An opaque connection can show a tunnel without exposing an HTTP status or body. A single ID can move from `opaque` to `opaqueClosed` or `opaqueError`. If needed, approve [HTTPS inspection](development-mocks.md) separately and make a fresh connection. `hostInspectionActive` describes a host-level approval in All Apps. An app approval can also apply. `tlsFailure` is the last reported handshake side for this host during sharing. It cannot establish the cause or identify an individual request.
- Watch polls about every half second for changes, including transitions from pending to decoded and removals. The 1–60 second observation window starts when the CLI writes the readiness line. A final poll includes changes visible when the app processes it. Each exchange has a separate two-second I/O deadline. A watch that falls more than 256 scoped updates behind reports a gap and exits. Listing again recovers only retained evidence.
- Keep reading stdout and check the exit status. If an earlier exchange or output write delays the client past the final poll, it reports partial coverage on stderr and exits 8 once it can continue. Keep any valid lines as partial evidence. Even a successful watch can finish late if output blocks. Use a separate process deadline if you need one.

### Diagnose missing HTTPS traffic

Start with `mitten doctor --json`. If you already have a row ID from this grant, use `mitten doctor FLOW_ID --json` to include that row. Choose one command for the question you need answered. Each makes one read. Neither starts capture, contacts a host, changes trust nor reads a body.

The `diagnostics` array pairs stable `code` values with short explanations. Use the codes for scripts. The CLI writes the guidance locally. A flow result omits app names and replay links.

- **No rows.** Check the mode, state and exact host. An active share covers new matching traffic. Resume a paused capture before reproducing the issue. The offline Parcel sample only describes its two saved rows.
- **An opaque tunnel.** Review HTTPS inspection in Mitten. `hostApproved` refers to the exact host. It cannot confirm that this connection was inspected or that the client trusts the CA. In All Apps an app or endpoint approval can overlap a missing host approval. After any approved change, reproduce on a fresh connection.
- **Proxy Listener.** When `scope.mode` is `proxyListener`, check the client's proxy settings, current credentials and bypass list in private. An app approval cannot enable inspection. The exact domain, CONNECT destination and TLS server name (SNI) must agree. [Client setup and cleanup](proxy-listener.md)
- **A TLS signal.** `historicalClientTLS` and `historicalUpstreamTLS` identify which side last reported a handshake problem for this host during sharing. That event may concern a different connection. The cause remains unknown.
- **A decoded response.** Check its HTTP status. A 422 means an HTTP response arrived. A `failed` exchange or closed opaque tunnel alone cannot establish a rejection.
- **Mocked or mapped requests.** A real service and a mock can both return 422. Check `mocked` and `mapped` before attributing a status to the original service. With either flag set, the optional error field stays unavailable. Doctor cannot tell you which rule ran or confirm delivery to the service.
- **Streamed uploads.** When `streamed` is true, the request can bypass mocks and request breakpoints. Maps and response breakpoints may still apply.
- **A marked project test.** Run doctor without an ID. Check the origin, routing and marker, then use `flows list --run ID` after the run ends. Marked grants do not authorize ordinary flow reads.

A missing, revoked or incompatible grant produces an error on stderr. Use the [exit code](#output-and-errors) and check the issuing app. No fallback searches another grant or discovers other hosts.

### Plan a client setup

Use an existing grant for the test host. Check `mitten --help` for `client plan` first. Set `ORIGIN` to your controlled HTTPS origin, with an optional port. Use an ASCII hostname, canonical IPv4 or bracketed IPv6 and omit credentials, path, query and fragment.

```sh
ORIGIN=https://api.example.test:8443
mitten client plan --runtime curl --origin "$ORIGIN" --json
mitten client plan --runtime node --origin "$ORIGIN" --runtime-version 26.7.0 --json
```

The version is optional. Supply the selected runtime’s actual `X.Y.Z` or `vX.Y.Z` if known. The CLI checks absolute PATH entries for an executable without running it. Only an explicit `--project` reads local project declarations. For an ordinary plan, the CLI sends only a status read to Mitten. Add `--flow FLOW_ID` to use a single shared row read instead. Omit it for marked project grants, where the exact origin and port must match.

Read the [example plan](cli-examples/client-plan.json) alongside `scope` and [doctor diagnostics](#diagnose-missing-https-traffic).

- `executableOnPath` reflects the CLI shell. A shim, shell alias or project can select a different runtime. `runtimeVersion` comes from your argument. `nodeProxyFlag` describes [documented flag availability](https://nodejs.org/api/cli.html#--use-env-proxy) for built-in fetch, with `unknown` for an omitted Node version and `notApplicable` for curl. A custom library may ignore these settings.
- `routeEvidence: sharedHost` means the selected live-session row shows a connection for this host. It can belong to another client or port. Without a row, or for the offline sample, routing is `unknown`. A 422 can demonstrate successful inspection even when a test fails. `clientTrust` remains `unknown`. A current host approval and a historical TLS signal cannot establish what the next connection will trust.
- Review `route`, any `configuration`, `approval`, `trust` and `nextStep`. The plan contains no proxy password or runnable command. [Client Setup](proxy-listener.md#client-setup) in the app can preview a marked listener request. The app’s [Test Connection](proxy-listener.md#test-connection) sends a separate macOS curl probe after review. Only run a request you have authorised. Look for its marker in Mitten because the shared CLI metadata omits headers.

Exit 0 means a plan was produced, including when the runtime is missing. Invalid arguments exit 2 before reading the grant. A host or marked-origin mismatch exits 5 with no plan. Other [grant and evidence errors](#output-and-errors) follow doctor. Planning leaves capture, trust and client settings untouched. To run a supported test, see [Run one local test](#run-one-local-test).

### Check a Node.js project

From the project directory, add `--project .` to a Node.js plan. The same option works with `client plan --setup`. You can supply an explicit directory instead. Check the selected runtime and test library separately.

```sh
mitten client plan --runtime node --origin "$ORIGIN" --project . --runtime-version 26.7.0 --json
```

After the grant and origin checks pass, the CLI reads only regular files directly in that directory. It checks `.node-version` and `.nvmrc` up to 256 bytes each, and `package.json` up to 64 KiB. Missing, unreadable, oversized, malformed or symlinked files provide no evidence. It never runs scripts, searches parent directories or sends these files to Mitten.

In the [project example](cli-examples/client-project.json), `clientPlan.project.nodeVersion` is the single exact version declared by those files, `volta.node` or `engines.node`. Ranges and aliases provide no exact version. `versionEvidence` is `exact` when a single pin is available, `same` when it matches the caller’s version, `conflicting` for disagreement, or `unknown` without an exact pin. Conflicting project pins omit `nodeVersion`. Only the separately supplied `--runtime-version` drives `nodeProxyFlag`.

The `clientLibraries` list contains recognised declarations for axios, got, node-fetch, superagent or undici, including development, optional and peer dependencies. A declaration does not prove the test uses that client. An empty list does not prove built-in fetch. Keep a working route and confirm the actual test before configuring it.

### Share listener setup for one origin

Choose this grant when a tool needs the current proxy settings or a way to identify the right public certificate. For traffic evidence alone, keep [ordinary sharing](#plan-a-client-setup). A window can have only one grant at a time. CLI flags cannot expand a host or control grant.

1. Start a standalone [Proxy Listener](proxy-listener.md) in Mitten. Wait for **Live**. Confirm the exact DNS host is approved for HTTPS inspection and Mitten’s CA is trusted. A companion listener, CLI-controlled capture, sample or Local Project is ineligible.
2. Open **Capture → CLI Access…** and choose **Client Setup**. Enter an HTTPS origin such as `https://api.example.test:8443` and choose **Node.js** or **curl**. Check the normalized destination, runtime and listener port. A missing destination port means 443. IP literals are excluded.
3. Leave **Also allow CLI client checks** off for settings alone. To [check one observed run](#check-an-observed-client-run), select it before confirming. Tick **Allow this CLI Client Setup plan** and choose **Allow Setup for 5 Minutes**. Editing the origin or runtime clears the checkbox. Use **Copy Export Command** in the CLI shell. Only share the grant path.
4. Run the matching command in that shell. Substitute your actual origin and runtime. Omit `--runtime-version` if you do not know the version.

```sh
mitten client plan --setup --runtime node --origin https://api.example.test:8443 --runtime-version 26.7.0 --json
```

The [setup reply](cli-examples/client-setup.json) contains a `clientPlan` and a `clientSetup` receipt. Verify that both match your origin and runtime. The listener address is `127.0.0.1` with `clientSetup.port`. Check `requiresPassword` and compare `publicCASHA256` with the SHA-256 fingerprint shown in **Capture → Public CA Certificate…**. The fingerprint identifies the session’s public CA. It does not establish that a file was exported or that your client trusts it.

The command reads settings once. It cannot retrieve passwords, read flows, run tests, send requests, start or stop capture, change HTTPS approvals or install trust. The reply has empty `rows` and omits `diagnostics`. The default settings-only grant rejects `--flow`, ordinary planning, `status`, `doctor` and other commands. Using a different host, port or runtime exits 5 without a plan. A matching grant can be read again within its lifetime.

Choose **Capture → Revoke CLI Client Setup** to end access early. Pause, loss of CA trust, removal of exact-host approval, Stop, changing the capture or closing the window ends access. Resume requires fresh consent. Revoking or expiring setup access leaves the user’s listener running. These limits apply to reading settings. They do not restrict other clients using the listener, especially when password protection is off.

### Run one local test

Use this for a trusted foreground test that needs one HTTPS proxy connection. If All Apps already captures the test, keep that route. Otherwise [share the standalone listener settings](#share-listener-setup-for-one-origin) for the runtime you intend to use. Choose **Capture → Public CA Certificate… → Reveal in Finder**. Set `CA` to the exported public file and `ORIGIN` to the approved HTTPS origin. The CLI checks its SHA-256 fingerprint against the live session. Keep secrets out of the command, shell history and agent transcript.

Run **one** of these in your own terminal. Substitute a test you trust and a safe destination. The curl example sends a GET to the root with a fresh marker.

```sh
mitten client run --runtime node --origin "$ORIGIN" --ca "$CA" --json -- node ./test.mjs "$ORIGIN"

marker=$(uuidgen)
mitten client run --runtime curl --origin "$ORIGIN" --ca "$CA" --timeout 10s --json -- curl -H "X-Mitten-Test: $marker" "$ORIGIN/"
```

Check the resolved executable, working directory, literal arguments, listener port, destination and CA on the terminal. Type `RUN` to proceed once. If prompted, enter the current listener password from **Show Client Configuration…** at the hidden prompt. Decline if the settings differ. The CLI reads the controlling terminal separately from stdin. This review relies on a trusted local account. Software controlling a terminal can answer prompts. Never give an agent your password or ask it to answer for you.

- **Node.js** supports a direct `.js`, `.cjs` or `.mjs` script using built-in `fetch`. Check the version and library first. The CLI adds `--use-env-proxy` and supplies the extra public CA through `NODE_EXTRA_CA_CERTS`. An older Node can reject the flag. Package runners and custom clients need [manual configuration](proxy-listener.md#client-setup).
- **curl** accepts one literal URL at the approved canonical origin, last. Use `--head`, `--fail`, `--http1.1`, `--http2`, inline `--data`, `--data-raw`, `--data-binary` or `--json` as needed. Headers are limited to `Accept`, `Content-Type`, `X-Mitten-Test` and `X-Mitten-Probe`. Curl config files and URL globbing are disabled. This transfer uses the capture CA as `CURL_CA_BUNDLE`. Use the manual guide for existing custom trust settings, redirects, credentials or file uploads.
- **Isolation** applies to the launcher’s temporary configuration. Only `HOME`, `PATH`, `TMPDIR`, `LANG`, `LC_ALL` and `TZ` are inherited. The child gets an anonymous public CA file and a fresh credential for a local relay in `HTTPS_PROXY`. The relay accepts one CONNECT for the approved host and port and supplies any listener password upstream. The process receives no grant or listener password. Its standard streams go to the null device. Test code can still make direct connections, reuse a tunnel, write files or start other processes. Use a trusted checkout and runtime.
- **Cleanup** closes the relay and anonymous file and stops the original process group. The timeout is 30 seconds by default, adjustable to 1–60 seconds. Ctrl-C cancels a running child. The CLI rechecks access before launch, before proxy authentication and about every half second while running. A pending check can delay cancellation or timeout by 250 ms. Revocation ends the configured run once detected. It cannot undo a sent request. Detached processes and side effects of the test are outside cleanup. The parent shell, system trust, proxy settings and existing capture stay as they were.

A private supervisor owns the foreground process group. If the CLI is killed, the supervisor detects the closed local connection and stops that group. The operating system closes the launcher’s relay sockets and the public CA uses an anonymous descriptor. There is no saved PID or command to replay on restart. A killed launcher cannot return a receipt. Check for a prior delivery before retrying. Detached descendants and an independently terminated supervisor remain outside this guarantee.

For interactive work with more than one connection, use [Launch Configured Terminal](proxy-listener.md#launch-configured-terminal) from the app.

Read the [run receipt](cli-examples/client-run.json) even on exit 8. `clientRun.id` identifies the invocation locally. It is never sent to the origin. `scope.expiresIn` is zero if the CLI could no longer confirm access. In that case the other scope fields describe the previously approved session.

| Field | What it tells you |
| --- | --- |
| `state` | `exited` includes the child's `exitCode`. `signalled` includes its signal number. `cancelled`, `timedOut`, `accessLost` or `launchFailed` means the CLI could not complete the run normally. |
| `connection` | `connected` confirms a proxy CONNECT was accepted. `proxyAuthentication` indicates 407. `refused` indicates a rejected connection, `failed` an incomplete handshake and `unobserved` no confirmed attempt through this relay. |
| `cleanedUp` | True when the relay closed and the foreground process group was cleaned up, or no launch occurred. Check for remaining processes if false. |

CLI exit 0 means a child outcome was collected and cleanup succeeded. Check its exit code separately. A test can return zero after HTTP 422. Match a fresh marker in **Request → Headers** to the captured response and an independent origin receipt before attributing a status to this run. A CONNECT alone gives no TLS or HTTP result. For automatic matching, enable [client checks](#check-an-observed-client-run) before the run. Never repeat a request solely because a result is missing.

### Check an observed client run

In **Capture → CLI Access… → Client Setup**, select **Also allow CLI client checks** before approving the origin, runtime and five-minute grant. This option starts off. Changing the scope clears it. Client checks require a new grant if you only shared settings. Use the matching installed CLI and app, and check `mitten --help` for both `--observe` and `client check`.

Any process that can use this opt-in grant can register or replace the latest marked observation for the approved origin and runtime. The bundled launcher asks you to type `RUN` in your terminal before it registers. Registration itself authorises observation only. Sending a test still uses the listener’s normal access rules, including its password when required.

In your terminal, use the [same foreground test](#run-one-local-test) with `--observe`. The example uses a Node.js grant. Review the prompt, then use the exact `clientRun.id` from the returned JSON for `RUN_ID`.

```sh
mitten client run --observe --runtime node --origin "$ORIGIN" --ca "$CA" --json -- node ./test.mjs "$ORIGIN"
mitten client check --run "$RUN_ID" --json
```

For curl, add `--observe` to the curl invocation above with its own approved grant. Confirm `clientRun.checkRequested` is true. Check the run before starting another observed test. **A new registration replaces the previous check** and can interrupt an observed test still running. This can happen even if the new test never starts. Up to 64 distinct registrations fit in one grant. An ordinary run leaves the current check alone. A missing permission or unknown ID exits 5. There is no fallback to a broader grant.

The CLI adds a fresh marker to the proxy CONNECT. The listener consumes it before the HTTPS exchange. The test and origin receive no marker from this mechanism. Mitten compares the marked connection, origin and session, including port. It keeps only the latest observation in memory. This identifies the tunnel, without proving the identity of code using it.

Each check reads one [snapshot](cli-examples/client-check.json) and sends no traffic to the service. Verify the run ID, session, origin and runtime. Exit 0 means the snapshot was available.

| `clientCheck.state` | Interpretation |
| --- | --- |
| `decoded` | One marked HTTP exchange has a status. A 422 can confirm inspection while the input fails. Check `mocked`, `mapped` and `streamed` before attributing a result to the original service. |
| `pending` | The request or upload is still settling. Read the same ID again. |
| `unobserved` | No matching exchange has arrived. Check the run’s connection result, the client library and delivery in Mitten. |
| `opaque` | The marked connection carried a TLS tunnel. Check the TLS name and inspection approval. |
| `failed` | A matching exchange failed without a usable HTTP result. Review the error privately in Mitten. |
| `ambiguous` | More than one matching exchange appeared. The check withholds the status. |
| `incomplete` | Missing, inconsistent or evicted evidence prevents attribution. |

Delivery is asynchronous. A later event can change the snapshot. Read again after the test settles if needed. Never resubmit the test to recover a missing reply. Check the child exit, mock and mapping evidence, and independent origin receipts separately. Revocation or expiry ends access even if you kept the run ID.

### Filter shared rows

List and watch accept `--method`, `--status` and `--flag`. List also accepts `--state`. All supplied filters must match. Listing applies the limit after filtering. For a failed HTTP response such as 422, use `--state decoded --status 4xx`. The `failed` state describes an exchange error.

```sh
mitten flows list --method POST --state decoded --status 4xx --limit 5 --json
mitten flows list --state failed --json
mitten flows list --flag mocked --method POST --status 422 --json
mitten flows watch --flag mapped --from now --timeout 30s --jsonl
mitten flows watch --method POST --from now --timeout 30s --jsonl
```

- Methods are `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS`, `CONNECT`, `TRACE`, `TLS` for tunnels and `OTHER` for missing, truncated or unsupported methods.
- States are `pending`, `decoded`, `failed`, `opaque`, `opaqueClosed` and `opaqueError`. Use the exact spelling.
- Supply one `--flag` with the exact spelling `mocked`, `mapped` or `streamed`. It selects rows where Mitten recorded that flag as true. For example, if a real service and a mock both returned 422, `--flag mocked --status 422` finds only the recorded mock. An absent flag cannot rule out a match. These filters do not identify a rule, destination or delivery outcome.
- Watch reports the previous matching row as `removed` when the row leaves the filter or the share, or when it is evicted. A row can start matching on an update. Discard a removed ID from the current result. Omit `--status` to see pending rows without an HTTP status.
- These filters narrow ordinary shared rows only. They cannot search withheld data or filter a marked run. If the listener rejects a filtered query, the current client exits 7. It never retries without the filter. Use matching builds.

### Wait for one request

If watch or list shows a pending row, use its ID under the same grant before stopping capture. For example, replace `FLOW_ID` with the returned ID.

```sh
mitten flows wait FLOW_ID --timeout 10s --json
```

The required timeout is 1–60 whole seconds, with an optional `s` suffix. The client repeats the read-only `show` request about 200 ms after each unfinished reply. It waits through `pending` or an open `opaque` tunnel and prints one `flows show` result for `decoded`, `failed`, `opaqueClosed` or `opaqueError`. Exit 0 means the row reached a terminal state. Check the state and HTTP status before describing the outcome. A closed opaque tunnel reveals no HTTP status.

On timeout the CLI exits 8 with an empty standard output. The request may still be running. Check the row again under the same grant without resending traffic. Missing or evicted rows, session changes and revoked access can also end the wait. No body or optional field value is returned. This command requires ordinary flow access. With a marked-run grant use `runs end` and `flows list --run` instead.

### Explain a rule action or pause

A pending POST may be waiting on the service or on someone in Mitten. If you start **All Apps** yourself and want the CLI to see recorded actions, choose **Capture → CLI Access…**, enter one exact HTTPS host, tick **Also share recorded rule actions and paused queue phases** and choose **Share for 5 Minutes**. The option starts off. The JSON `error` field has its own checkbox.

Reproduce the problem after sharing. Replace `FLOW_ID` with the exact `id` from this grant.

```sh
mitten flows list --method POST --limit 5 --json
mitten flows explain FLOW_ID --json
```

The command makes one read. Look at the [example](cli-examples/flows-explain.json) and compare the two parts of `explanation`.

- **What happened?** `decisions` contains at most the retained request decision and response decision, in that order. In the example, the request hit a breakpoint. A later read may show that the request continued and the response was held. A mock can be `prepared` or `unavailable`. Map Remote can be `routed`, `rejected` or `failed`. A `rewrite` can be `rewritten` or `skipped` in either phase. The explanation omits the field name and both values. None of those outcomes confirms delivery. An empty list leaves prior rule activity unknown.
- **Is it paused now?** With `holdQueue.state` equal to `observed`, `phases` lists this request's entries in Mitten's local pause queue at the time of the read. The example shows `["request"]`. An empty array means no local entry was visible. With `unavailable`, there is no phase list and you cannot tell. A recorded `held` outcome can outlive a queue entry. Check Mitten before taking any action.

An opaque TLS connection has no HTTP decisions or queue observation. The command omits app details, request contents, rule IDs, match settings and destinations. It cannot predict which rule would win now, list other requests, change a rule or release a pause. To inspect those details locally, [offer the request](#offer-a-request-for-local-review).

The option applies only to the current manually started, read-only All Apps share. Samples, files, projects, marked runs and capture control are ineligible. Normal commands keep their existing output. If the grant lacks permission, the command exits 5 before looking up the row. An unknown or evicted ID under an eligible grant exits 8. An unsupported command or incompatible reply gives exit 7. Use the issuing app's matching CLI. There is no automatic retry or fallback.

### Offer a request for local review

If the developer wants to inspect a request that you found, use its `id` from this grant. For example, use the 422 ID from the offline sample.

```sh
mitten flows offer FAILED_ID --json
```

Tell the developer to choose **Capture → Manage CLI Access… → Open Request** within a minute. They can inspect the retained exchange in a separate read-only view or choose **Dismiss Offer**. The traffic table keeps its selection, filters and sort order. An offer never activates the app, sends a request or gives the CLI access to more data.

The response contains `offer.state` set to `offered` and an operation ID. This confirms submission only. The CLI cannot tell whether anyone opened it. A lost or contradictory receipt leaves the outcome unknown. Check **Manage CLI Access…** before trying again. The command never retries automatically.

- Use an available row from the current host grant or the offline sample. For marked projects, use a row from the most recent finished run, including partial results. Open it before starting another run. The inspector shows the retained row as it is now. Frozen run results can differ, and an evicted row may no longer be available to open.
- A new offer replaces the pending one. A visible card or open inspector stays on its original request. Close and reopen **Manage CLI Access…** to see a newer offer. Mitten accepts at most one new offer per second and 64 per grant.
- An offer expires after at most 60 seconds, or earlier if access ends, the session changes or the run is replaced. The user can still inspect other requests in the ordinary window. Use that window for editing or sending a replay.

## Control one proxy listener

Complete [listener setup](proxy-listener.md) in Mitten first. From an idle window open **Capture → CLI Access…**, choose **Proxy Listener**, set the port and exact host and approve control of one listener. The app fixes the target and port when you approve. CLI-controlled starts always require credentials. Only the app reveals the client password.

Use the same capture commands and replacement checks as below. Before starting, require `scope.mode` to be `proxyListener`, `scope.captureControl` to be true and `scope.state` to be `ready`. Check the session alias and mode again after start. Configure the test client privately for that listener. Stop the owned run and remove the client's settings when done. The CLI cannot attach a listener to a running All Apps capture.

A listener control grant lets you pause and resume recording for the whole listener. Reads are limited to the approved HTTPS host. After Resume confirms `live`, send the request immediately. Before Stop, check the app's traffic table for plain HTTP or collect the completed CLI row for approved HTTPS. The client can finish while the row is still queued, and Stop cancels queued delivery.

## Control one All Apps capture

Use read-only sharing to inspect an existing capture, including one the developer started. Choose control only when the debugging task calls for the CLI to start and manage a fresh All Apps capture. The exact HTTPS host limits the evidence the CLI can read. All Apps capture uses normal routing, HTTPS approvals and rules across apps and hosts.

Use an idle Mitten window with All Apps setup already complete and no grant or other work in progress. The CLI requires an active matching extension and an enabled, disconnected proxy. First-use setup, active or paused captures, Local Project Sessions, the Parcel sample and open capture files are ineligible.

In **Capture → CLI Access…**, enter the exact HTTPS host, tick **Allow control of one All Apps capture** and choose **Allow for 5 Minutes**. The control checkbox starts off. Keep metadata-only access unless you need the separately approved JSON `error` field.

If stopped rows remain, save anything you want to keep and tick **Replace the stopped capture when the CLI starts**. This second option also starts off. Mitten won’t offer replacement if the presentation includes notes, a draft or locally sent requests. Granting access leaves the rows in place. Approval belongs to that window and its current presentation. Opening a note editor, sending a local request, starting capture manually or opening another session or file invalidates the unused grant.

Use **Copy Export Command** to supply the grant path to the CLI shell. Run these steps in order, checking each reply before proceeding. The grant already authorises the controls for this capture within its five-minute lifetime.

1. Run `mitten capture status --json`. Require `scope.captureControl` equal to `true`, mode `allApps`, the expected host and state `ready`. Note the `scope.session` alias and remaining seconds. `capture status` is a read-only alias for `status` and works with any grant. Read-only grants omit `captureControl`.
2. Run `mitten capture start --json` once. Wait for exit 0 with `operation.state` equal to `succeeded` and `scope.state` equal to `live` on the same session alias. Start is available once per grant.
3. Use `mitten flows list --limit 5 --json` for retained evidence, or run `mitten flows watch --from now --timeout 45s --jsonl`. Wait for watch readiness before reproducing the issue. Run any authorised test in its own shell and collect the evidence while capture is live or paused. Watch may run in parallel with a control command. List and watch expose only eligible rows from this capture.
4. Run `mitten capture pause --json` and require confirmed state `paused`. New rows stop arriving, routing continues and previously admitted rows can finish.
5. Run `mitten capture resume --json` and require confirmed state `live` before observing fresh traffic. Traffic during the pause does not backfill.
6. Collect any evidence you need, then run `mitten capture stop --json` and require confirmed state `stopped`. Once accepted, stop cuts off access to rows and further mutations. A successful reply confirms routing has stopped. The grant may remain available for status and the last operation result until expiry, revocation or a new presentation or run. A new start requires fresh approval in Mitten.

Mitten owns the capture and deadline, including when the shell disconnects. In the **Capture** menu, use **Revoke CLI Control** before start or **Stop CLI Capture** during the run. Expiry, revocation, user Stop or closing the window requests a stop for the owned capture even while it is starting or paused. Manual Stop, failure or loss of ownership can revoke access before a result is available. Control applies only to the approved run. Grants become invalid on app restart and the app follows its normal launch preferences.

Each control command sends one mutation and polls for its result for up to 20 seconds without resending it. Success emits one v1 JSON object with `scope` and `operation` (UUID `id`, `action` such as `captureStart`, and `state` of `succeeded`). It carries no captured rows, field value, watch cursor or marked run evidence. Errors use fixed diagnostics on stderr. Status has no `operation` and can show `ready`, `starting`, `live`, `paused`, `stopping`, `stopped` or `failed`. During a pending pause or resume it can still show the last confirmed state. Conflicting controls can be rejected as busy. Stop can interrupt an owned start or a pending pause or resume.

On a lost reply, timeout, interrupted shell or stale result, the command outcome can be unknown. Check `capture status` with the same grant and verify the current state in Mitten when needed. Never rerun a mutation to recover its reply. If cleanup is uncertain, use Mitten to stop or revoke the owned capture. Report the command outcome separately from any response evidence. An empty list establishes only that there were no matching retained rows.

## Observe a marked project test

In a ready **Loopback** Local Project Session, open **Capture → CLI Access…**, select **Observe marked project runs** for the exact HTTPS origin and choose **Share for 5 Minutes**. Copy the grant export command into your shell. Separately, use **Capture → Session Details… → Reveal Client Configuration** and pass the resulting `client.json` path only to your test client. The grant authorises observation. The client configuration authorises proxy routing and contains its own credential. [Loopback client setup](local-project-session.md#loopback)

1. Check `mitten status --json`. Confirm `scope.mode` is `project`, capture is live and `scope.runOrigin` is the expected `https://127.0.0.1:PORT`. A host or sample grant requires explicit revocation and new sharing to switch.
2. Run `mitten runs begin --timeout 45s --json`. On success, extract `run.id` and the fresh `run.marker` from the `ready` reply. The 1–60 second observation window is bounded by the remaining grant lifetime. Allow for test setup and drain time. If begin fails or its reply is lost, pause the workflow and let any opened window expire before an explicitly authorised new attempt.
3. From your shell, run the authorised test once. Configure just its client for the exact origin and explicitly set one `X-Mitten-Run` request header to the marker on requests you intend to observe. The origin can see this correlation label, so keep it within the test and its evidence. Give any separate proof IDs their own header.
4. Record the test's exit status, including a nonzero exit. End and read evidence either way. Use `mitten runs end "$run" --json`, then `mitten flows list --run "$run" --json`. In an errexit shell, put the test command in an `if` or capture its failure with `|| test_rc=$?`. Report the test status separately from the observation result.
5. If abandoning the observation, use `mitten runs cancel "$run" --json`. Cancellation discards the live observation's rows. End and cancel leave the Local Project Session running. Stop sharing in the app when finished.

The app admits decoded requests matching the exact origin and marker. On the first end, it checks how much data is waiting on the project's event socket. Complete request records through that point count toward the run, even if the inspector has yet to display them. Later requests can appear in the inspector but cannot join the run. Evidence still waiting inside the engine can miss this cutoff.

Processing queued events and waiting for responses share one five-second limit within the observation window. If the app cannot finish processing queued input in time, it reports a partial result with `loss`. List returns frozen metadata in admission order for the latest terminal run, up to 100 rows. A new successful begin replaces it. Match the results to the test exit, origin receipts or inspector evidence. Another client can copy the marker.

- `observed` reports the admitted matches within the app's observation window. It does not establish full coverage or exclusive attribution.
- `empty` means no marked match was observed. Check the authorised client's routing, TLS and header, and when the test ran.
- `partial` includes reasons such as `timeout`, `pending`, `limit`, `evicted` or `loss`. Report the reasons and treat missing traffic or outcomes as unknown. A pending row can finish in the inspector after the run result freezes.
- `cancelled` reports an abandoned observation. A connection error, revocation or stale ID can leave the result unavailable. If only the end reply was lost, use the same ID for end again while the grant is valid. Check the application and origin before considering another test, since a failed client can already have sent the request.

If there are no observed rows, check the approved origin, per-client routing, CA and marker. Also check the [Local Project upload limits](local-project-session.md). For example, a `text/plain` POST can fail before reaching the origin. Check the origin log for the marker to distinguish a local rejection from HTTP 415 returned by the service.

### Compare a failing test with its rerun

After checking the scope above, use the same test assertion before and after the fix. This Bash or Zsh example uses jq. Replace `./test-checkout` with your real test command. The example assumes your test client already uses the project's routing and reads `MITTEN_RUN_MARKER` to set one `X-Mitten-Run` header on the intended request. The environment variable is a convention for this example.

~~~sh
observe_test() {
  local ready marker
  run= end_reply= snapshot= test_rc=
  ready=$(mitten runs begin --timeout 45s --json) || return "$?"
  run=$(printf '%s\n' "$ready" | jq -er '.run | select(.state == "ready") | .id // empty') || return "$?"
  marker=$(printf '%s\n' "$ready" | jq -er '.run.marker // empty') || return "$?"

  if MITTEN_RUN_MARKER="$marker" "$@"; then
    test_rc=0
  else
    test_rc=$?
  fi

  end_reply=$(mitten runs end "$run" --json) || return "$?"
  snapshot=$(mitten flows list --run "$run" --json) || return "$?"
}

before=
if observe_test ./test-checkout; then
  before=$snapshot
else
  printf 'Observation failed (exit %s). Test exit: %s\n' "$?" "${test_rc:-unavailable}" >&2
fi
before_rc=$test_rc
before_end=$end_reply
~~~

If the list read fails after end succeeds, `before_end` still has the terminal state, counts and reasons. Report that summary with the rows unavailable. Check the assertion and its evidence, then make the fix. When authorised to run the test again, repeat the block starting at `before=` with the same test command, saving to `after`, `after_rc` and `after_end`. Keep the results in the observing shell. An observation error may leave the test outcome or network evidence unknown. Check what happened before sending more traffic.

With two saved snapshots from the same grant, verify the shared scope and compare the results in order. The test exits come from the shell. A successful Mitten read can still report an empty, partial or cancelled observation.

~~~sh
if printf '%s\n' "${before:-}" "${after:-}" | jq -es '
  select(length == 2 and .[0].scope.session != null and .[0].scope.runOrigin != null
    and .[0].scope.session == .[1].scope.session and .[0].scope.runOrigin == .[1].scope.runOrigin
    and .[0].run.id != .[1].run.id)
  | map({session: .scope.session, origin: .scope.runOrigin, run, truncated, rows})
'; then
  printf 'Test exits before=%s after=%s\n' "$before_rc" "$after_rc"
else
  printf 'A pair from the same grant is unavailable. Check the saved results.\n' >&2
fi
~~~

For example, report “The checkout test expected 201 and exited 1. Its marked POST returned 422. After the fix, the same assertion exited 0 and its marked POST returned 201.” Include the run and row IDs, plus durations when available. Connect each observation to the assertion using the test client result or a separate origin receipt. A marker match means Mitten admitted a decoded HTTPS request for the exact project origin with that header value during the window. Another client can copy the marker. Method, timing and admission order cannot establish process identity, coverage or which requests correspond across runs.

For several similar rows, report observed counts by state and status until you can corroborate individual requests. `decoded` can include a 4xx or 5xx response. A `failed` row describes a broken exchange. Call out mocked or mapped exchanges and streamed request bodies when the flags are set. Preserve partial reasons, truncation and pending counts, and leave absent outcomes unknown. Marked sharing grants metadata only. Use the test and project evidence to explain the cause. If the grant expires between attempts, renew access in the app and report the observations under their separate scopes with independent corroboration.

### Controlled Parcel acceptance

From a source checkout on a disposable test Mac, start the disposable origin in the observing shell. This uses Python 3, OpenSSL, curl and jq. The commands apply to the repository wrapper with the matching signed app installed or selected via `MITTEN_APP`.

~~~sh
umask 077
proof_dir=$(mktemp -d)
python3 -B Fixtures/traffic.py serve --marked-runs --https-port 31016 --scratch "$proof_dir" \
  >"$proof_dir/origin.jsonl" &
parcel_pid=$!
~~~

Wait for the first line of `"$proof_dir/origin.jsonl"` to report the certificate and port. In Mitten, start a Loopback Local Project Session for HTTPS port 31016 with that public origin certificate. Reveal the client configuration and grant marked run access as above. Paste the grant export command and set `client_json` to the revealed absolute path in the same shell.

~~~sh
origin="https://127.0.0.1:31016"
origin_ca=$(head -n 1 "$proof_dir/origin.jsonl" | jq -er '.certificate')
tag=$(uuidgen)

begin_parcel_run() {
  run=
  marker=
  local scope ready
  scope=$(Scripts/mitten status --json) || return
  printf '%s\n' "$scope" | jq -e --arg origin "$origin" \
    '.scope | .mode == "project" and .state == "live" and .runOrigin == $origin' \
    >/dev/null || return
  ready=$(Scripts/mitten runs begin --timeout 45s --json) || return
  run=$(printf '%s\n' "$ready" | jq -er '.run | select(.state == "ready") | .id | strings | select(length > 0)') || return
  marker=$(printf '%s\n' "$ready" | jq -er '.run.marker | strings | select(length > 0)')
}
~~~

Using the notarized app, overlap two curl invocations to the same URL. The direct control uses the same marker with its own proof ID. The third request uses the project proxy and omits the marker.

~~~sh
if begin_parcel_run; then
  direct_rc=0 bad_rc=0 unmarked_rc=skipped
  python3 -B Fixtures/parcel_run.py --origin-ca "$origin_ca" --run-marker "$marker" \
    --quantity 0 --delay-ms 1500 "$origin" "$tag-direct" &
  direct_pid=$!
  python3 -B Fixtures/parcel_run.py --client-config "$client_json" --run-marker "$marker" \
    --quantity 0 --delay-ms 1500 "$origin" "$tag-bad" || bad_rc=$?
  wait "$direct_pid" || direct_rc=$?
  if [ "$bad_rc" -eq 0 ] && [ "$direct_rc" -eq 0 ]; then
    unmarked_rc=0
    python3 -B Fixtures/parcel_run.py --client-config "$client_json" \
      --quantity 0 "$origin" "$tag-unmarked" || unmarked_rc=$?
  fi
  printf 'Parcel exits routed=%s direct=%s unmarked=%s\n' "$bad_rc" "$direct_rc" "$unmarked_rc"
  Scripts/mitten runs end "$run" --json &&
    Scripts/mitten flows list --run "$run" --json >"$proof_dir/bad.json"
fi
~~~

Check the exits, end and list replies and Parcel receipts after the first block. If any step failed or the result is ambiguous, review the available evidence before sending more traffic. Run the next block only after authorising the corrected request.

~~~sh
if begin_parcel_run; then
  good_rc=0
  python3 -B Fixtures/parcel_run.py --client-config "$client_json" --run-marker "$marker" \
    --quantity 1 "$origin" "$tag-good" || good_rc=$?
  printf 'Corrected Parcel exit=%s\n' "$good_rc"
  Scripts/mitten runs end "$run" --json &&
    Scripts/mitten flows list --run "$run" --json >"$proof_dir/good.json"
fi
~~~

Fetch each result before opening the next window. The curl helper returns zero for the expected HTTP status, the curl exit for a transport failure, and 1 for an unexpected HTTP status. It sends one fixed-length order with no redirects. It reads the proxy credential privately and gives it to curl for CONNECT via standard input. The direct request uses Parcel's public CA. Neither route needs a system proxy or trust change.

~~~sh
jq '{run, rows: [.rows[] | {id, method, status, state}]}' "$proof_dir/bad.json" "$proof_dir/good.json"
jq -c --arg tag "$tag-" 'select((.marker // "") | startswith($tag))' "$proof_dir/origin.jsonl"
~~~

Expect four Parcel receipts with `authorization` and `proxyAuthorization` both false. The direct and bad receipts should have the same `runMarkers` and their `receivedAt` values should be less than 1.5 seconds apart. The unmarked receipt should have an empty `runMarkers` array. In the inspector, filter with `header:PROOF_ID` using each `X-Mitten-Test` value. Expect three inspector rows for the fixture and one marked `POST` row in each CLI result, with 422 and then 201. Each run should be `observed` with `matched: 1` and `pending: 0`. A receipt records an arrival and intended response status. Use the client result to confirm delivery.

### JDK 21 controls

For the JVM check, start the same Parcel origin and project session. Before beginning an observation, start a Clojure REPL in a second shell from the checkout. Supply the origin URL, public origin CA path and private configuration path via the environment. Basic CONNECT is enabled only in this test JVM.

~~~sh
export PARCEL_ORIGIN="https://127.0.0.1:31016"
export PARCEL_ORIGIN_CA="/path/to/origin.pem"
export PARCEL_CLIENT_JSON="/path/to/revealed/client.json"
JAVA_HOME="$(/usr/libexec/java_home -v 21)" clojure \
  -Sdeps '{:deps {org.clojure/data.json {:mvn/version "2.5.1"}}}' \
  -J-Djdk.http.auth.tunneling.disabledSchemes= -M -r
~~~

~~~clojure
(load-file "Fixtures/orbstack-clojure/mitten_client.clj")
(require '[clojure.data.json :as json])
(import '[java.net URI]
        '[java.net.http HttpRequest HttpRequest$BodyPublishers HttpResponse$BodyHandlers]
        '[java.time Duration])
(def origin (System/getenv "PARCEL_ORIGIN"))
(def routed (mitten.client/loopback-client (System/getenv "PARCEL_CLIENT_JSON") origin))
(def direct (mitten.client/http-client {:trusted-ca (System/getenv "PARCEL_ORIGIN_CA")}))
(defn order! [client proof marker quantity delay-ms]
  (let [uri (URI/create (str origin "/v1/orders?delayMs=" delay-ms))
        request (doto (HttpRequest/newBuilder uri)
                  (.timeout (Duration/ofSeconds 16))
                  (.header "Content-Type" "application/json")
                  (.header "X-Mitten-Test" proof)
                  (.POST (HttpRequest$BodyPublishers/ofString (json/write-str {:quantity quantity}))))]
    (when marker (.header request "X-Mitten-Run" marker))
    (.sendAsync client (.build request) (HttpResponse$BodyHandlers/discarding))))
(defn status! [response] (.statusCode (.join response)))
~~~

Run `begin_parcel_run && printf '%s\n' "$marker"` in the observing shell. In the REPL bind `marker` to the printed UUID with `(def marker "UUID")`. Use unique proof IDs for each attempt and start both calls before waiting for either response.

~~~clojure
(let [a (order! routed "jdk-routed-bad" marker 0 1500)
      b (order! direct "jdk-direct-bad" marker 0 1500)]
  [(status! a) (status! b)])
~~~

Expect `[422 422]`. End and list that observation in the shell using `"$run"`. Confirm both origin receipts, overlap and one 422 inspector row and run row. Begin a fresh run and bind the new marker for a marked correction alongside a routed unmarked request.

~~~clojure
(let [a (order! routed "jdk-routed-good" marker 1 1500)
      b (order! routed "jdk-unmarked" nil 0 1500)]
  [(status! a) (status! b)])
~~~

Expect `[201 422]`, two new inspector rows and one 201 run row. For the drain check, begin a fresh run and use `(def pending (order! routed "jdk-drain" marker 1 3000))` with the fresh marker. End as soon as the pending row is visible in the inspector, before joining the future. List should show one completed 201 after the drain. For the cutoff check, repeat with a fresh marker, proof ID `"jdk-cutoff"` and delay of 10000 ms. End while the row is still pending and within five seconds of its arrival. List should be `partial` with `pending`. Evaluate `(status! pending)` after end and list again to verify the result stays frozen after the response. Use `(.close routed)` and `(.close direct)` when finished.

After either check, exercise `Scripts/mitten runs cancel "$run" --json` in a fresh window and check that project routing still works. Stop CLI sharing in the app and check that the old grant is unavailable. With a notarized build, also verify that an All Apps host grant denies `runs begin` while capture continues. Coordinate capture and grant changes with the session owner. When finished with the disposable origin, stop its own process with `kill "$parcel_pid"` in the launching shell.

## What leaves Mitten

The grant lasts five minutes, including time asleep. End read-only sharing early with **Capture → Stop CLI Sharing** or the terminal button in the toolbar. Switching sessions, ending capture or closing the window also ends read-only access. Revoking a control grant also requests that Mitten stop its capture. Closing the sheet or the shell alone leaves the grant active until Mitten ends it.

At expiry Mitten refuses new requests, even if the grant file is still present. An earlier reply can finish in transit. If the app is busy or suspended, removing the file, clearing an offer and stopping a CLI-controlled capture can take longer. Check the app’s capture state before assuming routing has ended.

The app creates a private Unix socket and a mode-0600 credential file in a temporary directory. **Any process running as you that can read this file can use the grant.** Use this feature only on a trusted account. Supply only the path to the agent through its shell environment or `--grant PATH`. Never read, print or paste the file contents. Revocation closes the socket and removes the file. It cannot retract results already received. A killed app may leave a stale file whose listener no longer exists.

A sandboxed agent needs to run the bundled command, read the supplied path and reach the issuing app’s local socket. If the same grant works in your terminal but the agent gets exit 3 or 4, check those restrictions and the app’s status. Keep the credential file private and leave its permissions unchanged.

Results omit paths, queries, headers, notes, raw failure text and body contents by default. Optional field access returns only the top-level `error` string in a complete UTF-8 `application/json` response preview of at most 16 KiB. The field must be unique, printable and at most 2,048 UTF-8 bytes. Mapped, mocked, incomplete and compressed replies do not qualify. An error string can itself contain secrets. Treat captured text as untrusted. A connected agent may share output with its model. See the [Mitten skill](../skills/mitten/SKILL.md) for choosing a grant and using it from an agent shell.

## Output and errors

Use the schema for the command you ran. Help prints usage text. Errors go to stderr. Always check the exit status, even if a watch printed valid results.

| Command | Output | Schema |
| --- | --- | --- |
| Ordinary commands | One object, or one object per line for `flows watch` | [Ordinary v1](cli-output-v1.schema.json) |
| `saved` | One object with saved HTTP metadata | [Saved v1](cli-saved-output-v1.schema.json) |
| `ws` | One object, a JSON array for `ws watch`, or one object per line for `ws watch --jsonl` | [WebSocket v1](cli-websocket-output-v1.schema.json) |

**WebSocket replies** contain `version`, `scope`, `connections`, `messages`, `more` and `gap`. This applies to live and saved WebSocket grants. The scope lists the exact host, whether the recording is saved, the permissions and seconds remaining. A page can include `cursor`. A successful action includes `result`. A watch starts with the current cursor and an empty message list. See [WebSockets](#websockets) for paging, direction and payload fields.

**Ordinary replies** use a different format. Their `scope` identifies the host, grant session, mode, state, optional field and seconds remaining. `rows` contains metadata with grant-local IDs. Repeated IDs are updates. `sequence` counts admissions within the share, independent of network timestamps. The Parcel retry links back to its shared original via `replayOf`. List defaults to 20 rows, latest first, with a maximum of 100 and a `truncated` flag. Diff returns the two rows in argument order. Body includes a separate `value`. Unavailable optional properties are omitted.

The separately approved `value` contains captured text and can include sensitive data. Capture mutations print a result only after success. See also the [saved recording examples](cli-saved-examples/).

Each [ordinary command example](cli-examples/) shows one record with invented identifiers. `flows watch` emits compact JSON Lines.

| Example | Command or record |
| --- | --- |
| [status](cli-examples/status.json) | `status --json`, with optional HTTPS diagnostics and field access |
| [doctor](cli-examples/doctor.json) | `doctor FLOW_ID --json` explains an open tunnel with a historical TLS signal |
| [client plan](cli-examples/client-plan.json) | Read-only Node.js setup advice for a live listener with exact host approval |
| [client project](cli-examples/client-project.json) | Optional local Node.js version and dependency hints |
| [client setup](cli-examples/client-setup.json) | `client plan --setup` reads the approved listener settings and public CA fingerprint |
| [client run](cli-examples/client-run.json) | A proxy connection was accepted and the local test exited 1 |
| [client check](cli-examples/client-check.json) | A separately approved connection with one decoded HTTP 422 |
| [rule action and queue](cli-examples/flows-explain.json) | `flows explain FLOW_ID --json` for a request at a breakpoint |
| [rows](cli-examples/rows.json) | `flows list --json` on the offline sample, including a shared replay link |
| [control](cli-examples/control.json) | Successful `capture pause --json` under a control grant |
| [body](cli-examples/body.json) | `flows body row-1 --field error --json` under separate field approval |
| [offer](cli-examples/flows-offer.json) | `flows offer ID --json` acknowledges a shared request offered for local inspection |
| [watch readiness](cli-examples/watch-ready.json) | Initial `flows watch --from now --timeout 10s --jsonl` line |
| [watch changes](cli-examples/watch-changes.json) | Later watch line with an update and removal |
| [run readiness](cli-examples/run-ready.json) | `runs begin --timeout 45s --json` |
| [partial run rows](cli-examples/run-partial.json) | `flows list --run ID --json` with frozen pending evidence |

The schema checks the record shape, required keys, types and known values. Check the command's exit status, scope, session, row IDs, truncation and run reasons separately. A structurally valid record alone cannot establish access, freshness or which client sent a request. On a watch, discard an ID when its state becomes `removed`. The row includes its previous metadata. It may have been evicted or left the filter. Neither event implies cancellation. A watch batch can exceed the list limit of 100.

Every ordinary v1 record includes `version`, `scope`, `rows` and `truncated`. Missing optional fields are omitted. Preserve zero, false and empty arrays. Ignore unfamiliar properties so that additive changes stay compatible. Handle unknown states explicitly. A matching version does not guarantee support for every command.

For a local check, run `python3.12 -B -m unittest discover -s Tests -p 'test_cli*schema.py'`. With `swiftc`, the tests check keys and round-trip examples through the Swift Codable types. If the Python environment includes a compatible `jsonschema` validator, they also validate the schema and records offline. The native client tests check stdout using injected replies.

| Exit | Meaning |
| --- | --- |
| 0 | Completed, including an empty result or a watch that completed its final poll and output |
| 2 | Invalid arguments |
| 3 | Missing, unsafe or unreadable grant file |
| 4 | App unavailable or connection unavailable, closed, timed out or failed authentication |
| 5 | Access denied, including the wrong grant type, a setup scope mismatch or capture mutation on a read-only grant, expiry reported by the app, mismatched public CA or declined local run |
| 6 | Stale session, run ID, capture operation or `flows watch` cursor gap |
| 7 | Invalid CLI location, conflicting app override, missing or incompatible bundle declaration, unsupported capability, incompatible reply or protocol version |
| 8 | WebSocket transcript gap, unavailable message, refused or unconfirmed WebSocket action, busy or unavailable capture, failed capture operation, capture or flow wait timeout, incomplete watch, run busy or unfinished, offer limit reached, unknown or evicted request ID, evidence unavailable, interrupted client run, incomplete cleanup or another command or output error |

An authenticated request that detects expiry or a changed session reports exit 5 or 6 respectively. If revocation closes the connection first, an open watch can exit 4 and a later command can exit 3 because the grant file is gone. Renew access in Mitten if needed. No command silently switches to another grant.
