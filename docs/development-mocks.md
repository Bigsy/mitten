# Development HTTPS and saved mocks

## Inspect HTTPS

Select a live TLS row and open **Inspect HTTPS…** beside **Add Note…**. Choose
the app or the exact domain, install and trust Mitten’s CA if prompted, then
enable inspection and make a fresh connection. The traffic table and the app
and domain sidebar menus also open this review. Use **Capture → HTTPS
Certificate…** to review or disable saved approvals.

To turn an approval off, right-click its sidebar entry or click the lock
beside it and choose **Disable HTTPS Inspection**. Mitten reports when
separate domain approvals can still inspect matching connections.

App approvals cover new remote connections from the selected app bundle or
command-line executable. A domain approval covers new, already routed TLS
connections to that exact host. The client must trust Mitten’s CA and may
reject it when it pins the server certificate. The capture diagnostics show
whether the TLS handshake failed at the client or server.

## Development app access

Add the Boolean `MittenDevelopmentClient` key with value `true` to the
development build’s Info.plist before signing the app with your team. Run the
app and make a request. In Mitten’s Apps sidebar, open that app’s context menu
and choose **Development Capture Access…**. Review the scope, install and trust
Mitten’s CA if needed, then click **Enable HTTPS for This App**. Make a fresh
connection. The grant covers the app’s approved main executable on already
routed TCP ports 80, 443, 8080 and 8443. Localhost, other ports and QUIC keep
their normal routing. Mitten remembers the approved location, team and
signature of the running build. Use the same menu to revoke the
grant or approve a replacement build. To approve an app before sending a web
request, select its signed bundle using **Capture → HTTPS Certificate… →
Choose Development App…**.

Installing the CA trusts it for SSL in your macOS account. An app that uses
separate trust settings or certificate pinning may still decline intercepted
connections. Removing Mitten’s CA suspends the saved grants. **Capture →
HTTPS Certificate…** manages the CA and lists saved grants even if their app
or domain has no traffic in the sidebar.

## Watch a localhost port

All Apps skips localhost. To capture requests to a server on this Mac, choose
**Capture → Watch Localhost Ports…** or **Watch a Port…** in the sidebar, then
switch on your server’s port. You can also enter the port of a server you have
yet to start, or filter for `localhost:3000` and choose **Watch Port 3000**.

Mitten captures connections from any client to that port on `127.0.0.1` and
`::1`, including browsers, curl, Node.js and the JVM. Clients need no proxy
settings and plain HTTP needs no certificate. Reload or restart the client
after you switch a port on. Connections that are already open stay direct.

Any App and executable rules work on a watched port. For HTTPS, select the TLS
row, choose **Inspect HTTPS…** and approve the exact host, such as
`localhost`. The client must trust Mitten’s CA, and Mitten must trust the
server’s certificate.

You can watch up to 32 ports. Mitten remembers them and watches them
whenever All Apps capture is running. Switch a port off to close the
connections Mitten routed for it. Clients then reconnect directly. Databases
and other servers that don’t speak HTTP appear as raw connections, so Mitten
leaves their usual ports out of the list. Requests between containers, and
connections to this Mac’s network address, are not captured.

The Mitten Network Extension must support watched ports. After an update,
approve the new extension if macOS asks.

## Localhost capture for one build

To capture one signed development build and leave other clients of the port
alone, approve the build instead.


Start capture, then go to **Capture → HTTPS Certificate… → Choose Development
App…**. Select the signed app and enter the service’s TCP port under
**Localhost Capture**. Click **Approve Localhost Capture** and make a fresh
connection. Mitten routes this build’s main executable to that port on
`127.0.0.1` or `::1`. A new build, location or port needs fresh approval.
HTTPS inspection also requires trusting Mitten’s CA. Approving a different
build with the same app identifier retires a saved approval for the earlier
build.

The certificate panel lists saved localhost approvals. Use **Revoke Localhost
Access** or stop capture to return new connections to direct access.

## Test service consent

For a service you operate, configure `HEAD /.well-known/mitten-https` to return
HTTP 204 with `X-Mitten-Allow-HTTPS: 1` over its normally trusted HTTPS
connection. After capturing a TLS tunnel to the service, choose **Enable Test
Service HTTPS…** in that domain’s context menu and click **Verify Service &
Enable HTTPS**. Mitten sends the HEAD request without credentials or redirects
and verifies the server certificate and observed endpoint. This permits
inspection at that host and destination for clients whose TCP traffic is
already routed. A certificate change requires a fresh approval. You can revoke
each grant separately.

## Request conditions

Open a mock, breakpoint, rewrite or network simulation and choose **Conditions…** beside the request match. Select **All (AND)** to require every test or **Any (OR)** to accept one or more. Choose **Examples** for a starting point or add up to eight tests yourself.

| Goal | Source | Field or path | Test | Value |
| --- | --- | --- | --- | --- |
| Pause one operation on `POST /graphql` | JSON | `$.operationName` | equals | `ShipOrder` |
| Mock one JSON-RPC method | JSON | `$.method` | equals | `createPatient` |
| Simulate a failure for large orders | JSON | `$.quantity` | is greater than | `100` |
| Rewrite only when a header is absent | Header | `Authorization` | is missing | |
| Limit an existing rule to one region | Query | `region` | equals | `eu` |

Choose **Use Conditions** to update the draft, then save the parent rule and enable it when ready. **Cancel** discards edits in the current sheet. To clear the tests, choose the condition count, then **Remove All → Remove Conditions** and save the rule. Check the scope and URL first, since clearing conditions broadens the match.

### How conditions match

Mitten checks the original request, including for response actions. Conditions narrow the existing app, method and URL match. **Exact URL** includes the query. For changing query strings, use **Host and path** or the simulation editor’s **Host** option. The existing priority and saved order still decide between eligible rules.

- Header names ignore case. Header values use the same byte-preserving Latin-1 representation as the inspector. Query names and text values are case-sensitive. Query fields are percent-decoded once as UTF-8. A literal `+` stays a plus. Invalid escapes or a raw semicolon make the query unavailable.
- For repeated headers or query fields, one occurrence can satisfy a positive comparison. **does not equal** requires the field to exist and every occurrence to differ. An empty value counts as present.
- JSON paths start at `$` and accept up to 32 dot names or zero-based array indexes, such as `$.items[0].sku`. Names use ASCII letters, digits and underscores and cannot start with a digit. Indexes range from 0 to 999999. The GraphQL example reads an explicit JSON field. An operation name inside the query document alone cannot satisfy it.
- Text tests compare the exact string, number spelling, `true`, `false` or `null`. Objects and arrays support presence tests only. Numeric comparisons use decimal numbers. JSON strings such as `"101"` do not pass a numeric comparison. A condition name can use up to 256 UTF-8 bytes and its value up to 512.
- JSON tests require a complete, uncompressed UTF-8 object or array with an `application/json` or `application/*+json` media type. Mitten normally streams bodies above 64 KiB. The condition reader also limits buffered JSON to 256 KiB and 64 levels. Streamed, truncated, malformed or duplicate-key JSON cannot satisfy a JSON test, even **is missing**. Under **Any**, another available test can still match.
- Map Remote has no conditions. Upload throttling supports header and query tests only. Both actions need a decision at request headers, so an eligible one can win while another rule is still waiting for JSON.

Condition names and values are saved locally in plain text. Avoid secrets. Saved rules reopen disabled.

## Network simulation

Choose [**Simulate Network…**](network-simulation.md) on a captured request to slow real transfers or fail an exchange. Simulation shares the saved rule priority order with mocks, breakpoints, Map Remote and automatic rewrites. Only the winning action runs.

## Automatic rewrites

Right-click a live HTTP or inspected HTTPS row and choose **Create Rewrite Rule…**. The inspector also offers this command under **Rules**. A rewrite changes one field each time an eligible exchange matches, without pausing the client.

For example, to try a feature flag with the rest of the real response intact, choose **Response → JSON Member → Replace**. Enter `/features/express` as the JSON Pointer and `true` as the replacement. Check the captured example under **Preview**. **JSON Changes** compares values relative to the selected member. Editing and previewing the rule send no traffic.

1. Check **This Executable** or **Any App** and the exact method and URL. A verified executable limits the rule to that path. Standalone Proxy Listener supports Any App. Use a [host and path pattern](#host-and-path-patterns) to match requests with different query strings. HTTPS still requires inspection approval.
2. Choose a single change from the table below. The preview uses the captured example. The engine checks each new message independently.
3. Choose **Enable after saving** to apply the rule during capture, then **Save Rule**. New rules start disabled. Open **Rules** to check activation, edit the rule or switch it off. A saved rule reopens disabled after relaunch.
4. Repeat the action in the client. Select the new row and look for **Rewrite applied** or **Rewrite skipped**. Choose **Compare Rewrite…** to check the original and rewritten field while the preview is retained. The row shows the message after editing. Check the client or server receipt to confirm delivery.

| Field | Supported changes |
| --- | --- |
| Custom header | Set or remove one `X-` header on a request or response. Mitten reserves its control headers, forwarding and method override names, and connection-managed fields. Repeated target headers are ambiguous. |
| Query parameter | Replace or remove one existing request parameter. Use an ASCII key made of letters, digits, `-`, `.`, `_` or `~`. Mitten percent-encodes the new value. The comparison includes the equals sign when present. Duplicate keys, invalid escapes and literal semicolons prevent the edit. |
| JSON member | Replace or remove an existing object member. Use `~1` for a slash and `~0` for a tilde in a key. Enter valid JSON, including quotes for strings. You can replace an array as a unit. Paths cannot traverse arrays. |
| Status code | Change an eligible response to a code from 200 to 599, excluding 204, 205, 206 and 304. Bodyless and partial responses cannot be changed this way. |

JSON edits require a complete, uncompressed UTF-8 `application/json` or `application/*+json` message. Both the original and result must fit 64 KiB and 64 nesting levels. Mitten preserves unrelated JSON bytes and adjusts the body length when needed. Invalid JSON, duplicate keys, ambiguous framing, signatures, digests, partial bodies and response validators such as ETag prevent JSON edits. A missing member stays missing. Replacing it with `null` requires an existing member.

One rule wins under the [usual precedence](#host-and-path-patterns). Rewrites do not stack with other actions. Streamed messages, upgrades and messages with trailers pass through unchanged. Pausing capture suspends rewrites. The inspector can retain only the affected field for comparison, within the preview budget. Native recordings keep the final exchange and rule outcome. They omit the extra before-and-after values.

**Privacy** — Saved rules contain the match URL, including any query values, and the replacement in local metadata. Avoid secrets. A rewrite does not redact the recording.

## Request breakpoints

In All Apps capture, select an HTTP or inspected HTTPS row and choose
**Rules → Break on Request for Any App…**. Save and enable the rule.
Mitten pauses buffered requests that match the exact method and URL before it
forwards them. Streamed uploads pass through, and HTTPS needs an active
inspection approval. Use **Paused Traffic** to resume unchanged, edit and
resume, or abort the request. The origin can see a connection or TLS handshake
during a request hold. It receives one HTTP request on Continue and zero on
Abort. Revoking the applicable HTTPS or development localhost approval cancels
the affected holds. A late action on a cancelled hold is refused.

### Response breakpoints

Select a completed row with a buffered origin response and choose
**Rules → Break on Response for Any App…**. Choose one or both phases in
the editor, then save and enable the rule. A response breakpoint holds the
reply after the origin receives the request and before the client receives the
reply. Use **Paused Traffic** to edit the status, headers or editable body,
resume, or close the exchange with **Abort**. Both actions leave the receipt
count at one. A streamed upload can still hit a breakpoint on its buffered
reply with an Any App, executable or scoped localhost rule. A remote
development-app breakpoint requires a buffered upload. Streamed replies and
replies with trailers pass through.

An opted-in development app can use app-scoped request and response breakpoints.
The editor starts with the captured method and exact URL. For more than one
request target, use a [host and path pattern](#host-and-path-patterns).
Open **Rules** to confirm the rule is active. After the engine confirms that
you edited, disabled or removed it, you can still act on an existing
authorized hold. A later phase requires the originally selected action to
remain enabled and unchanged. After relaunch, enable the saved rule again.

Pausing capture hides new exchanges and suppresses new holds. Matching
mocks and maps can still act, and you can finish a hold that is already open.
When Stop completes the provider handoff, existing breakpoint holds resume
unchanged. New connections go directly to their origins after Stop.

## Map Local

In All Apps capture, select a completed response from an ordinary HTTP request
or an inspected HTTPS request and choose **Mock This Response…**. The **Any App**
editor starts with the captured method and exact URL. Edit the status, headers and body,
then save and enable the mock. Requests can match without sending an opt-in
header. A matched request receives the saved response locally with zero HTTP
requests sent to the origin. Mitten can still open a connection or complete a
TLS handshake with the origin.
HTTPS requests need an active inspection approval. Streamed uploads pass through.
Use an app-scoped mock for an approved localhost port.
When a response also qualifies for an app-scoped mock, open the arrow beside
**Mock This Response…** and choose **Any App…**.

To save a mock for a particular development app, send `X-Mitten-Allow-Mock: 1`
from that app for each request you want the mock to cover. An app-scoped mock
uses the app’s approved HTTPS or localhost grant and takes priority over an
Any App mock. It can remember the original destination and serve the response
while the origin is offline. A localhost mock stays bound to its approved port.

**Mock This Response…** creates a separate rule every time. You can reuse the
same captured response to mock another URL without changing the first rule.
To change a saved response in place, open **Rules** and choose **Edit…**.
If two enabled mocks have the same scope, method and exact URL, the earlier
one wins. Disable it in **Rules** to use the other response.

Resize **Saved Rules** to see more rows. The saved count includes disabled
rules. Mocks, breakpoints, Map Remote, rewrites and simulations share a limit of 64 saved rules.
The active count shows how many rules the engine has confirmed. Enable rules
again after relaunching Mitten.

If **Saved Rules** reports busy storage when opening or reloading, wait
for the other operation to finish and choose **Reload**. Mitten keeps the
last readable list and waits for a successful reload before publishing
changes. If an edit or save reports busy storage, retry that operation
after the competing operation finishes.

Use **Edit & Resend…** to send a separate copy of a complete captured request.
Opening the editor and changing its fields are local actions. **Send Request**
contacts the origin using Mitten’s ordinary network and system trust.
[Edit & Resend](edit-and-resend.md)

### Delay a mock response

Set **Delay** in the mock editor to 100–5,000 milliseconds to test how a client
handles a slow response. Leave it blank or use 0 for an immediate reply. This
works for exact and pattern matches in every saved mock scope. Enable the rule
and repeat the request. The timer starts after Mitten receives the buffered
request. A remote server can see a connection or TLS handshake before then.

Pausing capture leaves the rule active. Stopping capture, revoking the
required access, disabling the rule or changing its action cancels a waiting
reply without forwarding the request. Up to 16 replies can wait at once.
A further delayed match gets a local 503.

## Rule groups

Use **Rules → Groups…** to keep several test setups. A group remembers which saved rules to enable. Each rule keeps its current settings and its position in the saved list.

1. Choose **New Group…**, name it `Failing` and select the rules for a failure test. A new checklist starts with the rules currently enabled.
2. Create a second group called `Healthy` with no rules selected. An empty group turns off all saved rules when applied. It does not remove them.
3. During All Apps or standalone Proxy Listener capture, choose **Review & Apply…**. Check which rules will turn on, turn off or stay enabled. Approve each newly enabled [Map Remote pattern](#map-remote) after checking its scope and destination. **Cancel** leaves the current setup unchanged.
4. Choose **Apply Group** and wait for confirmation in **Rules** before sending the test request. To restore normal routing, review and apply `Healthy`.

**Applying a group replaces the entire enabled set**, including rules outside the group. Use [the usual precedence](#host-and-path-patterns) when two rules match. A [limited failure simulation](network-simulation.md#test-a-retry) retained by both groups keeps its count. To reset it, apply a group without that simulation, wait for confirmation, then re-enable it.

A rule can belong to multiple groups. Edit it once and all groups use the updated rule next time. Editing or removing a group alone does not change the live rules. A deleted member appears as missing and blocks application until you deselect it. Missing capture access or an unavailable body can also block a switch. The standalone listener can apply only Any App rules. A group never grants capture or inspection access.

If the rules or capture change during review, review again. If the engine refuses a replacement, the last confirmed set can still be active. Inspect the status and fix the problem before retrying. Rules reopen disabled. Group names and references are stored locally.

## Map Remote

Select a live HTTP or inspected HTTPS request and choose **Map Remote…**.
In All Apps, choose **This Executable…** when available to confine the rule
to one verified executable. **Any App** also works with eligible requests on
the standalone Proxy Listener.

**Exact URL** starts with the captured method and URL, including the query.
To forward several requests to a test server, choose **Host and path**.

1. Set the method, scheme, host and path. For example, use `POST`, `HTTPS`,
   `api.parcel.test` and `/v1/orders/*`. Leave the port blank for 443.
   All queries match. A [wildcard host](#host-and-path-patterns) can cover
   many subdomains. It never grants HTTPS inspection.
2. Enter a destination origin such as `https://staging.example.test:8443`.
   It must fall outside the source host, scheme and port combination, even
   when the new path would be different.
3. Leave **Destination path** blank to keep each original path. For example,
   `/v1/orders/a%2Fb?tag=a&tag=b` arrives at the destination unchanged.
   Entering `/receive` instead sends every match to `/receive?tag=a&tag=b`
   for that query. The replacement is a fixed escaped path. It does not
   substitute a matched suffix. The original query always travels byte for byte.
4. Review **Forwarding scope** and **Sends to** before approving forwarding
   and choosing **Enable after saving**. A mapping can disclose data in the
   body, custom headers and query. Switching an HTTPS source to an HTTP
   destination sends those values over cleartext. Pausing recording leaves
   enabled maps active.

You can save a disabled rule without approving forwarding. In **Rules**, use
**Edit…** to change a saved pattern. Enabling a pattern from the list opens
the review again. Changing the source or destination clears your approval.
Rules reopen disabled.

The inspector keeps the source URL and shows the chosen destination alongside it.
Check [which rule acted](#which-rule-acted) to distinguish a pattern from an
exact match.

Map Remote chooses the destination at request headers, so a matching upload
can stream there. The destination receives the original body and end-to-end
headers after Mitten strips source credentials and forwarding headers. The
engine verifies destination HTTPS normally. An HTTPS source requires active
inspection approval. The source receives zero HTTP requests for a mapped
exchange. On ordinary web traffic Mitten may connect to the source before it
sees the request, so keep the source reachable. Turning off inspection returns
fresh connections that relied on the approval to opaque passthrough. A rule
miss or a disabled map uses the original route. A selected map that fails
ends the exchange with an error and sends no HTTP request to the source.

An opted-in development app can also use Map Remote on its approved localhost
port. Enter that approved port explicitly in the pattern. Use a dedicated
client-first HTTP(S) port for that scoped mode. Mitten
can defer connecting to that port when a map might apply, so a server that
sends a greeting first can stall. On ordinary traffic, an eligible development
app rule takes priority with its opt-in header, followed by a matching
executable rule and then Any App rules.

When the engine already knows at headers that an upload will stream, a map or
a response breakpoint can win. A mock or request-only breakpoint requires
buffering. On scoped localhost, if an earlier mock or request-only breakpoint
won at headers and the upload only later starts streaming, the request goes
to the source and bypasses that action. A map already selected at headers
keeps its destination. See [Host and path patterns](#host-and-path-patterns)
for priority within each scope.

## Which rule acted

In All Apps, a short rule ID beside a URL identifies a recorded action.
Select the exchange to see the full ID, scope, kind of match and outcome
in the inspector. If a breakpoint acted on both the request and the
response, check each phase separately. In **Rules**, hover over the ID or
right-click it and choose **Copy Rule ID** to compare the full values.
Short IDs can coincide.

For example, if a wildcard mock and an executable rule both cover your
request, check which ID the inspector recorded. A mock marked **prepared**
means the engine prepared a response. A Map Remote rewrite means it chose
the destination. Verify delivery at the client or origin. Editing or
disabling a rule later leaves the recorded outcome intact.

Both native save modes keep rule details. An offline hold is a record of
what happened and cannot be resumed.
HAR and CLI output omit rule IDs. A late update with a rule decision cannot
recreate a row among the last 5,000 HTTP evictions. After that, a full
snapshot with a method and URL can appear again.

## Rules for one executable

Select a live HTTP or inspected HTTPS row in All Apps capture. In the mock or
Map Remote menu, choose **This Executable…**. The inspector’s **Rules** menu offers
request and response actions for the same executable. The editor shows the
canonical executable path verified by the Network Extension when it admitted
the connection. The rule matches that path and the configured request target.
Another executable in the same bundle has its own path.

Executable rules use the same buffering limits and HTTPS inspection approvals
as Any App rules. A rule applies only when the extension verified the path.
Use the approved port’s development app rule for localhost capture.
Development app rules take priority, followed by matching executable rules
and then Any App rules. Enable a saved rule again after relaunch.

## Host and path patterns

Select **Host and path** in the Map Remote, mock or breakpoint editor. Enter a literal host
such as `example.test`, or use `*.example.test` to match subdomains such as
`api.example.test` and `west.api.example.test`. Use a separate literal rule
for the bare domain. Use the leading `*.` only for domain names.

Enter a literal path or add one final `*` for a path prefix. The engine matches
the raw path and ignores the query. Use `/*` for all paths. Leave **Method**
empty to match any method, choose **Any** to use either HTTP or HTTPS, and
leave **Port** empty to match the default port for the request scheme.
HTTPS requests still need an active inspection approval.

Mitten checks eligible development app rules first, then matching executable
rules, then Any App rules. Within a scope, exact URLs take priority over
patterns. Among patterns, a literal host wins over a wildcard, followed by
the longest wildcard suffix, an explicit port, then the longest literal path.
The earlier saved rule wins ties.
