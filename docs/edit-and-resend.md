# Edit & Resend

Choose **New Request** above the traffic table, or **File → New Request…** (⌘N),
to compose a request with capture stopped or running. The blank draft starts with
GET, an empty URL, headers and body. Enter an absolute HTTP or HTTPS URL and add an
explicit Content-Type for a nonempty POST body. New Request supports up to 64 KiB
of UTF-8 text and shares the validation and transport used by Edit & Resend.
Opening, editing, validation and Cancel send no traffic.

**Send Request** creates and selects an independent original row, without a
capture target or parent. These requests appear under the **Mitten** app scope and
their domain, and match `app:Mitten`, also while capture is running.
Incompatible scopes and text filters are cleared to reveal the result. Errors
remain inspectable. **Edit & Resend…** on a composed row creates a linked replay;
**Show Original** on that replay returns to the composed original. Capture Stop
does not interrupt either send. Starting a capture clears the current rows and
discards late completions from the previous presentation.

Select a captured request and choose **Edit & Resend…**. The sheet contains a copy of its method, URL and editable headers. It offers either editable text or the unchanged captured body. Only **Send Request** contacts the server. It creates a new Replay row, selects it and clears the traffic filter so the result is visible. **Show Original** returns to the captured request. Repeated sends create separate rows linked to the root original, including when editing an earlier replay.

On a replay row, choose **Compare with Original**.
Switch between [Requests and Responses](inspector.md#compare-requests-and-responses)
to check the prepared request and the reply. Comparing sends no traffic.
Body comparison requires complete, supported text on both sides and accepts up
to 256 KiB per body. Choose [**JSON**](inspector.md#compare-json-values) to check
values by path or **Text** to see line changes. Excluding a JSON path affects
only this view. Long diffs can have limited detail. **Done** returns to
the selected replay. **Show Original** selects the root original, including
when you replayed an earlier replay.

Postman and OpenAPI imports accept JSON files up to 8 MiB with at most 64
nested objects and arrays, including schema metadata. Remove duplicate object
keys and trailing commas before importing. These checks apply to the whole file.

## Postman collections

Choose **New Request → Open Postman Collection…** and select a local Collection
v2.1 JSON export. The chooser lists HTTP requests in export order with their
folder paths. **Use Request** replaces the current draft. Inspect or edit its
method, URL, headers and body, then choose **Send Request** when ready. You can
cancel the chooser and keep your current draft. Import needs no Postman account
or network connection.

The importer supports literal HTTP or HTTPS URLs, header arrays and empty or
raw text bodies. It keeps the original URL spelling, including escapes and
ordered query parameters. An omitted port uses the scheme default. An explicit
port in the URL must have a value from 1 to 65,535. An empty or overflowing
port makes the request unavailable in the chooser. If a URL object has both a raw URL and structured
fields, their routing fields must agree. Requests with unresolved variables,
disabled query parameters, scripts, authentication helpers or unsupported
body modes show a reason in the chooser. A literal `Authorization` header can
be reviewed and edited like any other Compose header. The importer skips
disabled headers and bodies and does not open referenced files.

Compose copies raw body text as written. Add any headers Postman normally
generates, such as `Content-Type: application/json` for a raw JSON POST, and
remove any JSON comments the server cannot read. Compose applies the same limits
and validation as a manually entered request.

## OpenAPI descriptions

Choose **New Request → Import OpenAPI…** and open a local OpenAPI 3.0 or 3.1
JSON file. Select an operation and choose **Use Request** to replace the current
draft. Review or edit the method, URL, headers and body. Only **Send Request**
contacts the server.

If the description supplies a single absolute HTTP or HTTPS server, Mitten
appends the operation path to its URL. When the server is missing, relative,
templated or one of several choices, enter the full URL yourself. For a
templated operation path, enter a URL with the path parameters filled in. The
draft starts with an empty URL in either case, and the complete operation
target stays selectable while you enter it.

Mitten can copy an inline `application/json` example into the editable body.
It sorts object keys and preserves numeric spelling, including large identifiers,
decimal places and exponents.
The chooser gives an unavailable reason when an operation requires
authentication, query parameters, headers or cookies, or needs a request input
from a reference. Required bodies need an inline JSON example. Import uses
only the chosen JSON file. Response and schema metadata can remain in the
description without being loaded or used to generate inputs.

## Replay contract

The engine emits method and original URL with request headers at `requestheaders`, then final body metadata at `request`. A complete body record alone cannot make either action available before that final metadata arrives. The inspector uses metadata to show eligibility and opens the encrypted body only after you choose an action. A released, damaged or mismatched file can still prevent a request that appeared eligible. Mitten checks that the same presentation, row and body are still current before using the result.

Empty bodies and complete previews attested as UTF-8 or ASCII by `replayUTF8` remain available, including after opening a saved capture. For other requests, both actions need a complete, unreleased body record. Missing or truncated headers, methods and URLs prevent both actions. Asterisk and authority request targets and requests with trailers are excluded.

**Edit & Resend** offers up to 4 MiB of editable text from a stored body when the full decoded representation round-trips as UTF-8 and matches the declared charset. It sends the edited text with identity encoding. Other complete bodies can be sent unchanged up to the 64 MiB encrypted-file cap, which includes encryption overhead. Unchanged mode also preserves bodies covered by recognized digest or signing headers, including complete UTF-8 previews in recordings without stored bodies. Mitten manages Content-Encoding from the captured headers and the stored record. Ambiguous or Connection-nominated coding prevents an unchanged send.

**Copy as cURL** includes up to 1 MiB of the original complete body bytes via base64 on stdin. It preserves Content-Encoding and prepares headers under the same request rules as Edit & Resend. Copying sends no traffic. Verification failure or cancellation leaves the clipboard alone. Use Save Body… to export a larger body.

Requests use absolute HTTP or HTTPS URLs without credentials or fragments, a supported token method of at most 128 bytes, and at most 64 KiB of URL, 128 headers and 32 KiB of header text. Mitten rejects URL or method inputs that Foundation would silently rewrite, GET or HEAD with a body, CONNECT, TRACE, duplicate application headers, and upgrade, trailer, expect or proxy-authentication semantics. Header values must fit Latin-1. Editable text with an explicit charset must use UTF-8, or ASCII if the text contains only ASCII bytes. A nonempty POST needs an explicit Content-Type to avoid Foundation's implicit form content type.

IPv4 addresses must use canonical dotted decimal, such as `127.0.0.1`. Shortened, octal and hexadecimal spellings are unavailable in both request actions because curl rewrites them, which can change the HTTP authority and proxy-exclusion matching.

Mitten recalculates or removes Host, Content-Length, Transfer-Encoding, Connection (including its nominated fields), Keep-Alive, Proxy-Connection and TE. Accept-Encoding becomes identity. The operating system can supply ordinary defaults such as User-Agent, Accept and Accept-Language. The replay inspector records the prepared request. Header order, casing and framing can change in transit.

## Transport and retention

Each explicit send uses a fresh ephemeral URLSession in Mitten, independently of whether capture is running. No shared cookie jar, credential store or cache participates. Captured Cookie/Authorization headers remain explicit editable headers. TLS uses normal system trust with no trust override; the capture engine's custom upstream CA setting does not apply to this path.

Redirects remain visible as responses without being followed. Authentication challenges are cancelled to avoid a second request. The challenge status and headers remain visible when available. Before starting an unchanged upload, Mitten verifies the length and every encrypted chunk. It then streams from the same open file, verifies each chunk again, and supplies one initial body stream with a fixed Content-Length. If a later local read fails, Mitten cancels the send and reports that the origin may have received a prefix. It declines replacement and offset streams.

Mitten stores bounded URLSession response bytes in an encrypted spool for the current presentation. It displays response headers as reported by URLSession and labels the stored body as bytes delivered by URLSession. If an origin supplies a non-identity Content-Encoding, those bytes are kept with undetermined coding. The inspector can show their preview or Hex and Save Body… can export the opaque bytes. A body kept only in part is labelled as such. A storage failure still leaves the bounded preview available. Large or unchanged outgoing bodies use their own encrypted record, bound to the replay row.

Local body retention counts encrypted file lengths, including active writer reservations and files whose names were removed while a reader still has them open. The ordinary session target is 1 GiB. A replay replacing its own evicted source can temporarily use one additional allowance after the source name is gone. The allowance is capped at the smaller of the encrypted per-body limit and the gap between the session target and the engine ceiling, which is 64 MiB at the default limits. It stays charged until the last source descriptor closes, including across reset. The engine separately budgets files in its capture spool.

Outgoing retention can briefly wait for a specific cleanup to free space. The send and its preview proceed independently. If the wait expires or the body cannot be stored, the row reports the storage reason.

Capture Stop does not interrupt replays. Reset or starting a new capture cancels the old presentation's replay work and discards its files. The existing capture retention limits apply. A selected replay protects its root from eviction, even when filtered out. Evicting a root evicts its dependent replay rows.

## Save and reopen

Choose **File → Save Capture…** to keep all retained rows, including composed
requests and their linked replays. **Include complete bodies** is on by
default and saves any body bytes Mitten still holds. Turn it off to save just
the previews with the method, URL, headers and status.

Choose **File → Open Capture…** to reopen the file offline. **Compare with
Original** and **Show Original** still work when the original is in the file.
The body comparison can use a complete text preview. An eligible request
with a complete UTF-8 text preview can still be edited and resent from a
previews-only file. **Hex** and **Save Body…** need retained body bytes.
Comparison, saving and opening send no traffic.

## Controlled fixture

The HTTP Parcel origin accepts positive quantities with HTTP 201 and returns `{"ok":true,"received":{"quantity":12}}` for quantity 12. Zero returns the original HTTP 422 payload. **Send large order** sends a 70 KiB note and exercises stored upload eligibility once capture has retained the complete body. The replay and cURL test fixtures also compare exact bytes, lengths and content coding and count upload attempts.

`make test DESTINATION='platform=macOS,arch=arm64'` exercises request eligibility, header validation, localhost replay and cURL, incomplete transfers, corruption and presentation lifetime.
