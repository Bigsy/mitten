# Using the traffic inspector

Click the kitten in the menu bar and choose **Open Traffic Inspector** to bring the window back. To practise with the examples below, stop capture and choose **Help → Open Parcel Sample**.

## Find a request

The sample contains two orders. Try these searches one at a time.

| Search | What you’ll see |
| --- | --- |
| `host:api.parcel.test method:POST` | Both orders |
| `status:4xx body:"must be positive"` | The rejected order |
| `status:201` | The successful replay |

Use `port:3000` to show requests to one destination port, such as a [watched localhost port](development-mocks.md#watch-a-localhost-port). Use `host:localhost:3000` to match both the host name and the exact port. Bracket IPv6 addresses, as in `host:[::1]:3000`.

Combine terms to narrow the results. `header:` searches header names and values on both sides of an exchange. `body:` searches retained text previews, so it can miss a match further into a large body. For example, use `header:x-request-id` to find exchanges with a request ID.

Choose **Saved Filters → Save Current Filter…** to reuse a query. The same menu lets you import and export filters as plain JSON. Review the file for sensitive search terms before sharing it.

You can also combine a protocol and a content type above the table. Choosing **HTTPS** and **JSON** adds `protocol:https type:json` to the search field. Either the request or the response can match the type. Clear both filters to see opaque TLS tunnels again.

### Search beyond a preview

Try `fullbody:"must be positive"` in the sample. Select the rejected order to see the first match highlighted in **Response → Raw**. Use `fullbody:parcel-4821` to find an order ID in your own traffic. Matching ignores case and includes substrings. Multiple terms must all match the exchange, and they can appear on different sides.

Mitten reads up to 4 MiB of decoded text per HTTP request or response in the background. It uses a retained text preview when the stored body cannot supply text. For WebSocket messages, use [message search](#websocket-messages).

The search bar counts bodies that passed your other filters, including those in rows with no match. **Partial** means only a prefix or a preview of uncertain length was searched. **Unavailable** means Mitten couldn't read the body. **Skipped** includes binary and unsupported content. If any count appears, there may be more matches outside the searched text.

Choose **Cancel** during a scan or **End Search** afterwards to remove only the `fullbody:` terms. Native recordings and saved filters keep the filter text. If the filter exceeds 64 KiB of UTF-8 text, the save panel warns that the recording will omit it. The live filter stays in place. Clear sensitive terms before saving. Include complete bodies when saving a recording to search beyond its previews later.

### Trace This Value

Select an order ID in **Headers**, **Body**, **Raw** or a WebSocket text message. Right-click the selection and choose **Trace This Value**. Select a single line of up to 256 UTF-8 bytes. For a JSON string containing escapes, include the surrounding double quotes to trace the decoded value.

The trace replaces the traffic table with a snapshot of all retained traffic, including filtered-out rows. It checks request URLs, HTTP header values, decoded text bodies and retained WebSocket text. Matching is case-sensitive. Letters, numbers, combining marks, hyphens and underscores are part of an identifier, so tracing `parcel-4821` excludes `parcel-48210` and `parcel-4821-next`.

Each row links to an exchange and names the matching location. Repeated occurrences in one location share a count. Select a row to see the relevant HTTP pane or WebSocket message. Opening a hidden exchange can clear conflicting traffic filters or broaden the sidebar scope. **Back to Traffic** returns to the table. Trace the value again to include new traffic. Links become unavailable when the underlying data changes or is evicted.

Mitten shows the earliest 1,000 matching locations in time order, with missing times last. The [body search limits](#search-beyond-a-preview) apply. WebSocket text is limited to the retained 16 KiB per message. A partial, unavailable or skipped item can hide further matches. Choose **Cancel** to stop a scan.

The result list uses row numbers and locations. Tracing doesn't copy the selection to the clipboard, add it to a filter or save a trace in a recording. The original traffic and any earlier search terms can still contain sensitive values.

## Read the request timing waterfall

Select an HTTP exchange and click the duration at the right of the inspector header. Each bar uses the same time scale, from the request start to the end observed at the proxy.

| Phase | What Mitten measured |
| --- | --- |
| TCP connect | Start of the upstream dial to TCP establishment |
| TLS handshake | TCP establishment to upstream TLS establishment |
| Request read | Request start to the end of the request read |
| Wait for response | End of the request read to the start of response headers |
| Response transfer | Response headers to the end of the response read |
| Unattributed | Elapsed time outside all measured intervals |

**Wait for response** can include sending data upstream, connecting to the server and delays at the proxy. Setup can overlap the request read or wait. Adding all the bars together can double-count time. For an early response, **Overlapping** means the response started before the request finished uploading.

**Reused** means Mitten saw an earlier response on that upstream connection. On a plain HTTP upstream, the TLS lane shows **Not used**. A [Map Remote](development-mocks.md#map-remote) destination can use a different transport from the source URL. The waterfall uses the actual upstream when available.

**Unknown** means the recording lacks evidence for the phase. For example, a connection can open before the request begins, or concurrent HTTP/2 streams can share setup. HAR imports, local replays and synthetic responses may have only an elapsed time. Native recordings retain observed timing information in both save modes. HAR export maps the request read, wait and response transfer to send, wait and receive. Overlap counts once, under receive. Complete TCP and TLS setup measurements appear separately in `_mittenTCPConnect` and `_mittenTLSHandshake` in milliseconds. When measurements are missing, the timing comment explains which intervals are included in wait. These measurements describe the proxy’s view of the exchange. Client rendering time and separate DNS timing are unavailable.

## Resize a sheet

Drag an edge of an editor, comparison or list sheet to resize it. New Request, the mock, Map Remote, rewrite and network simulation editors, **Paused Traffic**, GraphQL **Details…** and flow notes all resize. Where a sheet has a body or list, extra height goes there. Short forms such as **Breakpoint** keep a fixed size. Mitten remembers the size of each kind of sheet on this Mac. Until you resize one, it opens at a size based on the main window.

## Focus on an app

During All Apps capture, choose **Pick App…** from the menu bar and click a window. Pin an app or domain in the sidebar to find it again. Filters only change which rows you see.

**Capture System Processes** in the sidebar controls whether Mitten records new connections from macOS services. **Hide System Traffic** adds `system:hide` to the filter. It hides existing and incoming system rows while leaving unknown sources visible.

To pause recording in All Apps, press ⇧⌘R. Existing requests can still finish. Press it again to resume, or choose **Capture → Stop Capture** to end routing.

## Custom traffic columns

Right-click any traffic heading and choose **Add Custom Column…**, or use **View → Add Custom Column…**. Choose a source, enter the field name or path, and optionally give it a shorter title. Click **Add Column**. Repeat to show up to eight values side by side.

| Source | Enter | Suggested title |
| --- | --- | --- |
| Request Header | `X-Request-ID` | Request ID |
| Response Header | `Content-Type` | Format |
| Query Parameter | `page` | Page |
| Request JSON | `$.items[0].sku` | First SKU |
| Response JSON | `$.error` | Error |

For the Parcel sample, add **Request JSON** with `$.quantity` and **Response JSON** with `$.error`. The failed order shows `0` and `quantity must be positive`. The retry shows `12` and a dash. Hover over a value or dash to check its source and why a value may be missing.

- Header names ignore case. Query names match the exact decoded text, including case and spaces. A literal `+` stays a plus. For repeated fields the first value appears with a count of additional occurrences. **Partial** flags truncated data.
- JSON paths start at `$`. Use dots for simple keys, zero-based indexes for arrays and brackets for keys such as `$["order.id"]`. Paths select one location, with up to 64 steps. Wildcards and filters are unsupported.
- Mitten reads complete retained text up to 256 KiB per body, including stored bodies beyond the inspector preview. HAR columns use the representation supplied by the archive. A truncated preview alone cannot provide a JSON value. **Ambiguous** means the document contains duplicate keys. Objects and arrays show their type. **Empty** identifies an empty string, and JSON `null` appears as `null`.
- Click a heading to sort by the displayed text, with missing values last. JSON values fill in as Mitten reads the bodies. Click **#** to restore arrival order. Drag a column edge to resize it. Scroll horizontally to reach more columns in a narrow window.

Right-click a heading and open the numbered entry for a custom column to **Edit Column…** or **Remove Column**. **Reset Columns** removes all custom columns and restores the default layout. Mitten remembers definitions and widths on this Mac and computes the values again when you reopen a recording. Column settings stay out of recordings and HAR exports. Visible values can include sensitive data.

## Inspect the payload

Select a row to see the request and response side by side. In **Response → Body**, click the magnifying glass and enter an exact JSON field name. Press Return to step through matches and see each field’s path and line number.

For server-sent events and newline-delimited JSON, open [**Response → Stream**](response-streams.md). Use **Follow** to track the newest records.

For a retained multipart upload, **Request → Form Data** lists each top-level field, filename, content type and byte count. Use **Hex** for binary data or **Save Body** to write the retained bytes to disk. A **Streamed** request went upstream while the body was still arriving, so a mock or breakpoint couldn’t intercept it.

If a row shows only endpoints and byte counts, check [HTTPS inspection](development-mocks.md#inspect-https). Enabling inspection affects new connections.

## Inspect GraphQL operations

Choose **GraphQL** above the traffic table. Select a request to see the operation and reported errors alongside the HTTP status. A successful HTTP exchange can still contain a GraphQL error. For example, `mutation ShipOrder` might return HTTP 200 along with `Quantity must be positive`.

Choose **Details…** to inspect the document, variables and error objects. For a batch with the same number of requests and results, the picker steps through them by position. If only one side contains a batch or the counts differ, Mitten shows the two sides separately and flags the mismatch. Review **Raw** to see the complete captured representation.

- Mitten recognises paths ending in `/graphql` or `/graphql/` and GraphQL media types. It can inspect GET parameters, JSON POST envelopes and raw `application/graphql` POST documents.
- Inspection uses complete retained text up to 256 KiB per side and up to 128 entries per batch. A truncated preview alone cannot establish that a response had no errors. For a HAR, the inspector reads the representation in the archive.
- If a document contains multiple operations, `operationName` identifies which one to display. Unnamed operations are labelled. A persisted query without its document cannot be verified from the name alone. Mitten does not fetch a schema or execute the query.
- To compare named JSON requests in the table, add a [custom column](#custom-traffic-columns) for **Request JSON** with `$.operationName`. This reads the supplied field. The inspector can also identify an operation from its document.

### Follow a subscription

Open **WebSocket → Messages** on a connection that negotiated `graphql-transport-ws` or `graphql-ws`. Select a subscription or update. The arrows beside the operation ID step through its linked messages, skipping unrelated operations. **Start #** returns to its initial request. Following a link can reveal a message outside the current filter.

Links use retained messages from one connection. Mitten treats overlapping IDs, incomplete history and uncertain reuse conservatively. If a start has been evicted, the update can still be read without a link. [WebSocket retention limits](#what-the-recording-keeps) apply.

## WebSocket messages

Start All Apps capture or a [Proxy Listener](proxy-listener.md), then connect your client. For `wss://`, [approve HTTPS inspection](development-mocks.md#inspect-https) and reconnect. Local Project Sessions don’t support WebSocket upgrades.

Select **WebSocket** above the traffic table. Open a connection with status `101 Switching Protocols`. **HTTP Handshake** shows the original headers. **Messages** shows what the client sent and received after the upgrade.

Select a message to see formatted JSON, plain text or a hex dump. Filter by **Sent** or **Received** and search for text or hex bytes such as `DE AD`. **Follow** scrolls to new matches. Click a message to stop following.

Clearing a filter restores the selected message if Mitten still has it. If the recording fills up and Mitten removes the selected message, the inspector selects the oldest visible message.

Mitten joins fragments into messages. The timeline omits protocol ping and pong frames. **Closed** shows the close code and reason when available. **Ended** means recording stopped without a recorded close.

### Send or change a message

On an open socket, choose **Actions → New Message…** or select a complete message and choose **Edit & Resend…**. Check the destination and payload before choosing **Send to Server** or **Send to Client**. The message travels over the existing connection and can change the state of the app or server. The editor uses Base64 for binary data and text with hidden controls.

Choose **Break on Next to Server** or **Break on Next to Client** to pause one message. Edit it and choose **Apply & Resume**, forward it unchanged, or choose **Drop**. The breakpoint expires after 30 seconds if nothing matches. A paused message can delay traffic in both directions, including ping, pong and close frames. Mitten resumes it unchanged after 30 seconds or sooner under load.

### What the recording keeps

Mitten keeps the first 16 KiB of each message. Larger messages still pass through in full. You can drop one at a breakpoint, but you can’t edit or resend a partial preview.

Each connection retains up to 256 messages or 1 MiB of payloads, whichever comes first. The session limits are 4,096 messages and 8 MiB. Both directions count towards these limits.

If the inspector falls behind, the engine can buffer up to 1 MiB of encoded events for ordinary messages. The app reads batches of up to 256 events or 4 MiB across all connections. When the queues fill, Mitten can skip message previews to keep forwarding traffic and preserve connection and control events. The unavailable count includes evictions and gaps detected when a later message or close arrives.

Both native save modes include retained messages. Edited entries show the replacement and the original byte count. You can read saved messages offline. HAR omits WebSocket payloads. To read them in a terminal, choose [WebSockets in CLI Access](cli.md#websockets) and allow payload sharing.

## Compare requests and responses

On a replay, choose **Compare with Original** (⇧⌘D). Choose **Requests** to check what changed before the send, then **Responses** to see the result. In the Parcel sample, the quantity changes from 0 to 12 and the response status changes from 422 to 201.

For independent exchanges, select the first row and choose **View → Set as Baseline**. Select the second row and choose **View → Compare with Baseline**. Both commands are also on the row’s right-click menu. You can filter the table between selections. **View → Clear Baseline** removes the mark. Mitten clears it automatically when the baseline is evicted or the capture is replaced.

**Requests** compares the method, the URL without its query, and each query item in its original position. Repeated parameters, empty values and percent-encoding differences stay visible. Queries with more than 128 items appear as a single raw query. Header names ignore case and repeated values keep their order. Choose **Show matching** to include unchanged headers. Values can include credentials, so review them before sharing a screenshot.

The sheet starts on **Requests** if either exchange has no recorded response. Missing or truncated data is marked separately from an absent field. For requests sent by Mitten, the comparison uses the request prepared for URLSession. macOS may adjust headers and framing in transit.

Both tabs compare [complete, supported text](edit-and-resend.md) up to 256 KiB per side. The line diff preserves JSON formatting and key order. When a complete comparison is unavailable, the sheet gives a reason for each side. Imported HAR request text cannot establish what was sent on the wire, so only known-empty HAR request bodies qualify.

Choose **Add Note…** to record what you found. Both native save modes keep notes in plain text, including notes on hidden rows. HAR exports omit them. Review [what a saved recording contains](privacy.md#what-can-leave-the-app) before sharing one.

### Compare JSON values

Choose **JSON** beside **Body** in either tab. In the Parcel sample, **Requests** shows `$.quantity` changing from `0` to `12`. **Responses** also shows the removal of `$.error` and the addition of `$.order`. **Missing** means the key or array position was absent. An explicit `null` is a value.

Mitten ignores object key order, whitespace between tokens and equivalent escape spellings. It compares numbers exactly, so `1.0` matches `1e0` and adjacent large integers remain distinct. Arrays compare by index, starting at zero. Inserting an item can change every later position. A path starts at `$`. For example, `$.items[0].quantity` names the first item's quantity, while `$["items.quantity"]` names a single key containing a dot.

Choose **Exclude** on a difference to ignore that path and its contents. **Excluded JSON paths** lists up to 32 exclusions for the current tab. Choose **Undo** beside a path to restore it. Closing the sheet clears both tabs’ exclusions. **Text** always compares the full source text. Exclusions leave the capture, exports and outgoing requests unchanged.

Both documents must parse completely, even inside excluded paths. Empty bodies, duplicate keys and malformed JSON prevent comparison. The 256 KiB limit applies to stored bytes and decoded UTF-8. Mitten accepts up to 64 nested containers, 128 bytes per number and explicit exponents from −1,000,000 to 1,000,000. HAR responses describe the content supplied in the archive, which can differ from what crossed the wire.

If the bodies differ, Mitten shows up to 512 changed paths, with 2 KiB per escaped path or value and 128 KiB of results overall. Beyond these display limits, the sheet reports that the bodies differ and explains why it cannot list the changes. Switch to **Text** to inspect the source when available.
