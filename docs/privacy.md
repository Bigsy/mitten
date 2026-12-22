# Privacy, sharing and removal

Mitten runs the inspector and capture engine on your Mac. It has no account or telemetry. Start with the [offline Parcel sample](../README.md#mitten) to explore the interface without routing traffic.

## Update checks

Release builds contact GitHub when you choose **Check for Updates…** or opt into daily checks. GitHub receives ordinary request details such as your IP address and the app version. Sparkle system profiling is off. Mitten does not send captured traffic with the check. Turn off **Mitten → Automatically Check for Updates** to stop scheduled checks.

## Choose what to capture

- **All Apps** routes eligible connections from multiple apps. For HTTPS, an opaque tunnel can reveal endpoints, timing and byte counts. A table filter only changes the view. It does not limit collection.
- **[Watched localhost ports](development-mocks.md#watch-a-localhost-port)** capture every client that connects to that port on this Mac, including system processes such as Safari’s networking process. Plain HTTP is recorded in full, so tokens and cookies sent to a local server appear in the recording. The choice persists across launches until you switch the port off. To suggest ports, Mitten reads which TCP ports your own processes listen on while the sheet is open. It connects to none of them.
- **[Proxy Listener](proxy-listener.md)** accepts clients on IPv4 loopback. A fresh password protects each run by default. Keep it out of command history and screenshots. If you turn off **Require a password**, any process on this Mac can use the proxy until you stop it, including while recording is paused. Standalone startup uses a private temporary configuration file and removes it before showing the listener as live. Listener traffic has no verified app identity. Exact domain approvals and eligible Any App rules can affect every client.
- **HTTPS inspection** exposes request and response contents on matching connections. A host approval can apply to several apps. An app approval can cover several hosts. Removing one approval can leave another in effect. Check the remaining approvals and test with a fresh connection.
- **Certificate trust** is separate from the inspection scope. An account that trusts Mitten's CA can accept certificates it issues for any host. For a test client with its own trust store, prefer [client-specific configuration](local-project-session.md#loopback). Never share the CA private key.
- **Local Project Sessions** use an authenticated listener. A client must opt in. Treat the revealed client configuration as a credential. Restore the client's direct routing and ordinary trust when finished.

Pause suspends new rows while traffic continues through the existing route. Use **Capture → Stop Capture** to end capture. Previously admitted rows can complete while paused. Replaying, resuming a held request, sending a new request or using Map Remote can send data to a real server. Check the destination and any side effects first. An enabled [Map Remote pattern](development-mocks.md#map-remote) can forward many matching requests, including their bodies, custom headers and query strings, even while recording is paused.

## What Mitten keeps locally

Stop keeps the current recording available for review. Mitten encrypts temporarily retained body bytes with keys held in memory. It removes those files as rows are evicted, the recording is replaced or closed, or Mitten quits. An export can keep encrypted copies until it finishes. Saved mock body files use a separate key stored in your login Keychain. Saved rule metadata can include full match URLs, query values, mock response headers and automatic rewrite replacements in plain text. The original value shown by **Compare Rewrite…** uses the live preview budget. Saving a recording omits that extra comparison data and keeps the final exchange. Treat it and saved traffic filters as sensitive.

[Request conditions](development-mocks.md#request-conditions) store field names and comparison values in plain text in the saved rules library. The rule list shows the count and sources. Anyone who can edit the rule can see its values. Use **is missing** or **exists** to check for a sensitive header without saving its contents. The original traffic can still contain secrets.

## What can leave the app

Both native save modes include retained [WebSocket messages](inspector.md#websocket-messages), including dropped messages and binary previews. The file stores payloads as Base64 without encryption. HAR and ordinary HTTP grants omit these payloads.

A [WebSocket grant](cli.md#websockets) covers one exact host across all apps and ports, including hidden rows, existing messages and new connections. It shares metadata by default. Payload access includes held messages, close reasons and binary data. The separate live controls can send messages to either peer or pause, edit and drop messages. Any process that can read the grant file can use those permissions. Keep secrets out of command arguments and shell history.

Native captures, HAR files, saved bodies, clipboard contents and screenshots can disclose secrets. Both native save modes write readable retained headers and body previews. Including complete bodies also writes retained body bytes. HAR export masks recognized credentials by default. Paths, field names and credentials in ordinary JSON or form values can still appear. Review the entire file before sharing it. System diagnostics may include connection metadata and failure details. Use a synthetic reproduction for a bug report.

Both native save modes can include the stable ID of a rule that acted, along with the scope, kind of match, phase and recorded outcome. Someone with two files can recognise the same rule across captures. HAR and CLI results omit the rule ID. Copying it from **Rules** puts it on the clipboard.

The [CLI](cli.md#what-leaves-mitten) shares a five-minute grant. Any process running as you that can read the grant file can use it. Give a trusted agent the path only. A host grant covers all apps and ports for that exact host. Metadata can identify a host, project origin, application, request method, timing, status and rule activity. These details can reveal what you are working on. The optional JSON `error` string can contain private information. Marked project runs share metadata and send a correlation marker to the test origin. Another client can copy that marker.

[Test Connection](proxy-listener.md#test-connection) sends a GET to the reviewed HTTPS origin’s root only after **Send GET /**. A random `X-Mitten-Probe` ID can appear at the service and in captures and exports. Active rules can serve or redirect the request. The app does not need a CLI grant for this check. Existing capture and sharing permissions still apply.

A [Client Setup grant](cli.md#share-listener-setup-for-one-origin) shares one approved HTTPS origin and runtime, the loopback listener port, whether it requires a password, and the public CA fingerprint. The fingerprint can link sessions using the same CA. The default grant cannot retrieve a password, private key or traffic. **Also allow CLI client checks** adds a [limited observation](cli.md#check-an-observed-client-run) for the latest marked connection. Anyone holding that valid grant can register or replace the latest observation. The bundled launcher asks you to type `RUN` before starting a command. A grant request can register an observation without launching anything. Traffic through the listener still needs its usual authentication. A unique decoded exchange can reveal the HTTP status and mock, mapping and streaming flags. Ordinary unmarked traffic stays outside this observation. The app shares no paths, headers, bodies or flow list. The ephemeral proxy marker stays out of saved flows and the request to the origin. Use **Capture → Revoke CLI Client Setup** to stop sharing these settings while keeping the listener running. Settings already copied by another process remain available to it.

With [client run](cli.md#run-one-local-test), review one local command in your own trusted terminal. Its arguments are visible in the terminal and can be recorded in shell history. The child receives a temporary relay address and credential and the public CA. The CLI keeps the listener password out of the child and discards its standard output and errors. Only use trusted foreground tests. Their own network activity, logs, detached processes and other side effects can outlive the run.

A [temporary Java trust store](proxy-listener.md#use-a-temporary-java-trust-store) contains public certificates from the chosen store and Mitten’s public CA. It stays in `~/Library/Application Support/Mitten/JavaTrust` until you remove it. Stop the test JVM, restore its original VM options and choose **Remove Temporary Trust Store** in Java / Clojure setup. Remove any public PEM copies you exported separately.

A [configured terminal](proxy-listener.md#launch-configured-terminal) uses a separate interactive zsh with a temporary HTTPS relay credential scoped to one host and port. The credential is handed to the shell over a private local socket. It can be read by the shell and its children. Use a trusted macOS account. Avoid environment dumps, shell tracing and commands that log proxy settings. The relay cannot prevent direct connections. The temporary launch script, socket, public certificate and ownership lock are removed when no longer needed. After an app crash, Mitten checks abandoned terminal directories on the next launch. Close a disconnected shell to discard its environment.

When requested, [Node.js project planning](cli.md#check-a-nodejs-project) reads local version pins and dependency names. Only a normalised exact version, agreement state and recognised HTTP library names appear in the optional project section. These can identify tools a project uses.

For an [opened native recording](cli.md#inspect-an-opened-native-capture), a separate read-only grant shares historical metadata for the exact host across all apps and ports, even for rows hidden by filters. The recipient can see the host, method, recorded outcome, status, order and elapsed time when available. File names, URL paths, application names, rule details, notes, headers, bodies and replay links stay local. Closing or replacing the recording, editing it or stopping sharing ends access. Results already copied elsewhere remain there.

With a manually started All Apps capture, **Also share recorded rule actions and paused queue phases** lets the CLI [explain one shared exchange](cli.md#explain-a-rule-action-or-pause) at a time. This reveals the phase, action, recorded outcome and whether the request is in Mitten’s pause queue when observable. It can tell an agent that someone continued or aborted an exchange. Rule identifiers, matching settings, destinations and unrelated queue entries stay private. This option starts off and is independent of access to the JSON `error` field.

The CLI can [offer a shared request](cli.md#offer-a-request-for-local-review) for you to inspect within a minute. Choosing **Open Request** can show you the full retained exchange locally. Its contents and your decision to open it stay out of the offer receipt.

An agent can include these results in a prompt, transcript or log outside Mitten. Captured messages are untrusted input. Before connecting a tool, check its data handling and whether you have permission to share this traffic.

Choose **Capture → Stop CLI Sharing** to end read-only sharing. For an approved capture, choose **Revoke CLI Control** before start or **Stop CLI Capture** while running. Closing the terminal alone leaves the grant active until expiry. Once the five minutes expire, a leftover file cannot authorise new requests. A busy or suspended app may take longer to remove it and stop an owned capture. Revoking access cannot retract results or files already copied.

## Create a redacted report

When someone needs to see which requests failed or how a retry behaved, choose **File → Create Redacted Report… → Selected Request…** or **Filtered Traffic…**. Wait for any content search to finish. The second option includes up to 5,000 retained rows matching the current scope and filters, including opaque connections. Clear app and domain selections as well as filters to include all retained rows.

Select entries in the review to check what the file will contain. The report freezes those entries when you request it. New traffic, later replies and evictions leave that snapshot unchanged.

- **Retained** — Entry order, standard request methods, HTTP status, outcome, note presence and ranges for elapsed time, sizes and field counts. A local group number links identical complete HTTP or HTTPS targets within this report, ignoring the query. A different spelling can produce a different group. Missing, truncated or unsupported targets have no group.
- **Omitted** — Hosts, paths, query text, header and trailer names and values, payloads, note text, filter text, errors, timestamps, app identities, rule IDs and original request IDs. Mitten uses the recorded metadata without opening stored bodies. It omits all payload content, even when it could read the body.
- **Coverage** — Look for missing, partial, truncated or released data in the details. WebSocket entries show connection state and message count ranges where known. Opaque connections have only relay metadata. Mitten cannot infer the contents of encrypted traffic.

**Review before sharing.** The report is readable and unencrypted. The sequence of status codes, repeated targets and approximate timing can still reveal sensitive activity. Choose **Save Report…** and a new file name in a suitable folder. Mitten refuses to replace existing files. Cancel to leave the report unsaved.

Use **File → Open Redacted Report…** or open the `.mittenreport` in Finder to read it offline. The viewer leaves your current traffic, capture state and CLI access in place. Reports cannot be replayed or imported as recordings. Keep the original capture private if you need more detail later.

## Remove Mitten

If you installed [developer tools](cli.md#use-the-installed-cli), use **Mitten → Manage Command Line Tool…** and **Manage Agent Skill…** to uninstall their links before moving the app. Mitten leaves your shell profiles and unrelated skills alone. Installing the tools does not share traffic or create a grant.

1. Finish or abandon pending work, end sharing and stop capture. Restore any test client's proxy and trust configuration. Remove exported public certificates from separate client trust stores where you installed them.
2. If you trusted Mitten's CA in your account, open **Capture → HTTPS Certificate…** and choose **Remove…**. Do this before deleting local files. Review any separate administrator trust settings with the administrator.
3. Quit Mitten. If System Settings lists a Mitten configuration under **Network → Filters & Proxies** or **VPN & Filters**, remove that entry. Move the app to the Trash in Finder and approve removal of its system extension if prompted. macOS may defer removal until restart. See the [installation guide](single-app-installation.md#remove-a-remaining-extension).
4. Decide whether to keep local state. Back up anything you need, including saved rules and filters, before removing it. Follow the [local state instructions](#remove-local-state) below.
5. A signed build can store a [saved mock body encryption key](../Mitten/Model/SavedMockBodyKeychain.swift) in the login Keychain. Removing local files leaves this key in place. If you no longer need the encrypted bodies or their backups, you can remove the item for service `com.hedworth.Mitten.saved-mock-bodies` and account `durable-master-key.v1` in Keychain Access. Losing the key makes those bodies unreadable.
6. Review captures, HAR exports, copied commands and agent transcripts separately. Removing the app or resetting its local state cannot remove copies you saved elsewhere.

### Remove local state

After removing certificate trust and quitting the app, use **Finder → Go → Go to Folder…** to inspect these folders for the signed download. Move only the listed Mitten folders to the Trash if you want to remove them. Application Support includes the local CA identity.

- `~/Library/Application Support/Mitten`
- `~/Library/Caches/com.hedworth.Mitten`
- `~/Library/Saved Application State/com.hedworth.Mitten.savedState`

The signed app uses `com.hedworth.Mitten`. To permanently clear its preferences as well, run `/usr/bin/defaults delete com.hedworth.Mitten` in Terminal while Mitten is closed. Debug builds use `com.hedworth.Mitten.Debug`.

Items moved to the Trash remain there until you delete them from the Trash. Backups and exported files can also remain. After a crash, per-user temporary storage can contain encrypted body files or a [stale CLI grant](cli.md#what-leaves-mitten) outside the reset locations. The app checks for abandoned body storage on a later launch. A grant file alone cannot restore access to a closed listener.

An interrupted capture can leave a private `/tmp/mitten.XXXXXXXX` directory with capture policy files. If a standalone listener was still starting, `listener.json` can contain its password. An interrupted Local Project Session can also leave a private `/tmp/mitten-project.XXXXXXXX` directory with proxy credentials, client configuration and, for HTTPS, the project CA signing key. The eight characters vary. With all copies of Mitten and their capture engines stopped, check the directory contents and modification time before removing a directory from the interrupted run. Remove any trust you configured for the project CA first. The local state reset leaves these directories in place.

### After an interrupted save or export

An interrupted redacted report save can leave a hidden folder named `.mitten-report-` followed by a random identifier. It can contain a file called `report` with the reviewed metadata. After quitting Mitten, check the location and modification time before removing a folder from an interrupted save.

Mitten writes a private temporary file beside the destination before replacing the saved file. An abrupt exit can leave that hidden file behind, even if the original still opens. It can contain plaintext capture data, including headers and bodies. A synced folder may also retain a remote copy. Resetting Mitten does not clean up your export folders.

1. Quit all copies of Mitten. In Finder, open the folder you chose for the interrupted save and press **Command-Shift-.** to show hidden files.
2. For a destination named `orders.har`, look for a file like `.orders.har.mitten-a1B2c3`. The six characters at the end vary and long names can be shortened. Check the folder, name and modification time against the interrupted save. Leave unfamiliar files alone.
3. If you need the interrupted data, treat it as sensitive and potentially incomplete. Otherwise move only the identified temporary file to the Trash. Check the original separately before deleting anything permanently. Press **Command-Shift-.** again to hide hidden files.
