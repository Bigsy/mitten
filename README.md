# Mitten

<img align="right" src="Artwork/mitten-kitten.png" width="108" alt="">

Mitten is a native HTTP and HTTPS debugger for macOS. Click an app’s window to see its requests. Edit a failed request, resend it and compare the responses side by side.

Apple Silicon · macOS 26 or later · Public beta

[Try the interactive demo](https://mitten.top/#demo) · [Download Beta 3 and checksums](https://github.com/Bigsy/mitten/releases/tag/v0.1.0-beta.3) · [Build from source](#building-from-source) · [Privacy and removal](docs/privacy.md)

![Mitten in dark mode showing a sample capture filtered to POST requests. A localhost order returned 422 with “quantity must be positive”, and its replay returned 201.](Artwork/parcel-inspector.png)

Parcel tried to ship zero items. The server rejected the order with `422 Unprocessable Content`. Replaying the request with `{"quantity":12}` returned `201 Created`.

Choose **Start with the sample** on first launch to see what changed. Open the packing slip, then choose **Show Replay** and **Compare with Original**. The sample runs offline and needs no system permissions.

## Capture your first request

1. Copy `Mitten.app` to `/Applications`, open it and choose **Capture my traffic**.
2. Approve the Network Extension and proxy configuration when macOS asks. Wait for **Live**.
3. Click the kitten in the menu bar, choose **Pick App…** and click your app’s window. Reproduce the problem.
4. If you see a TLS tunnel, select it and choose [**Inspect HTTPS…**](docs/development-mocks.md#inspect-https). Approve the app or host, follow the certificate prompts and make a fresh connection. Apps that pin certificates may reject inspection.

**Pick App** filters the view. All Apps capture still routes traffic from other apps on ports 80, 443, 8080 and 8443. **Pause** stops recording new requests but keeps routing traffic. To end routing, choose **Capture → Stop Capture**.

For a server on this Mac, choose **Capture → Watch Localhost Ports…** and [switch on its port](docs/development-mocks.md#watch-a-localhost-port). For a private OrbStack Compose service, use a [Local Project Session](docs/local-project-session.md) to route one client instead.

## Features

This list describes the [current source build](#building-from-source). Check the [release notes](https://github.com/Bigsy/mitten/releases) for features in the latest download.

- Choose **Mitten → Check for Updates…** or turn on **Automatically Check for Updates** for daily checks. You choose when to install and restart. See [how updates work](docs/updates.md).
- [Watch a localhost port](docs/development-mocks.md#watch-a-localhost-port) to capture requests from any app to a server on this Mac. Clients need no proxy settings, and plain HTTP needs no certificate.
- Use the disclosure arrows in the sidebar to expand or collapse **Pinned**, **Apps** and **Domains** independently. Pinned and Apps start open. Domains starts closed.
- Test a Java request through a live Proxy Listener. In **Capture Setup → Client Setup**, choose **Java / Clojure**, enter an HTTPS origin and [copy the command](docs/proxy-listener.md#test-java) to run with JDK 21. Choose [Java Trust Store…](docs/proxy-listener.md#use-a-temporary-java-trust-store) to set up HTTPS trust for an existing test JVM.
- Right-click a traffic heading and choose [**Add Custom Column…**](docs/inspector.md#custom-traffic-columns) to show up to eight named values from headers, query parameters or JSON paths. JSON columns require complete text up to 256 KiB per body.
- Select a [GraphQL request](docs/inspector.md#inspect-graphql-operations) to see its operation and errors, even with HTTP 200. **Details…** shows the document, variables and batch results for complete text up to 256 KiB per side. In **WebSocket → Messages**, follow a subscription and its retained updates.
- Click a request’s duration in the inspector to see its [timing waterfall](docs/inspector.md#read-the-request-timing-waterfall). Compare upstream connection setup, request read, wait and response transfer. Missing measurements are marked **Unknown**.
- Open [**Response → Stream**](docs/response-streams.md) for server-sent events or newline-delimited JSON. Use **Follow** to watch new records. The live view keeps the latest 32 KiB per eligible UTF-8 response.
- Save named [rule groups](docs/development-mocks.md#rule-groups) under **Rules → Groups…**. Review and apply a group to enable its members and disable all other rules. An empty group restores normal routing.
- [Search traffic](docs/inspector.md) by app, host, headers or body text. Try `method:POST status:4xx` in the sample to isolate the failed order.
- [Search beyond previews](docs/inspector.md#search-beyond-a-preview) with `fullbody:"must be positive"`. Select a match to jump to it in **Raw**. Mitten searches up to 4 MiB of decoded text per request or response and flags gaps in coverage.
- Select an ID in an HTTP header or body, or in a WebSocket text message. Right-click and choose [Trace This Value](docs/inspector.md#trace-this-value) to follow exact, case-sensitive matches across a snapshot of retained traffic. The trace lists up to 1,000 locations and keeps the value out of the filter field.
- Select a request to keep it in the inspector as a busy capture reaches its 5,000-row limit and removes older rows. Sidebar counts refresh up to four times a second.
- [Edit & Resend](docs/edit-and-resend.md) a complete request or copy it as cURL. You can also start a request from a Postman collection or an OpenAPI description.
- Choose **Compare with Original → Requests** on a replay or [compare two requests](docs/inspector.md#compare-requests-and-responses) using a baseline. Check the method, URL, ordered query, headers and complete text bodies up to 256 KiB per side.
- In either comparison, choose [**Body → JSON**](docs/inspector.md#compare-json-values). See added, removed and changed values by path, then exclude fields such as timestamps. JSON ignores object key order and keeps array positions. Switch to **Text** to see the original formatting.
- Right-click a decoded HTTP or HTTPS request and choose [**Simulate Network…**](docs/network-simulation.md). Add latency, cap uploads and downloads or simulate a timeout, dropped connection or local offline response. **Stop Simulation** disables all simulations together.
- Choose [**Conditions…**](docs/development-mocks.md#request-conditions) in a mock, breakpoint, rewrite or network simulation. Match **All** or **Any** of up to eight header, query or JSON tests. For example, pause only `POST /graphql` requests where `$.operationName` equals `ShipOrder`. JSON requires a complete buffered request and is unavailable with upload throttling.
- [Test retry behaviour](docs/network-simulation.md#test-a-retry) with **Number of requests to fail** in the simulation editor. Fail the first matching requests, then let retries reach the real server. Connections in the selected scope share one count.
- Right-click live traffic and choose [**Create Rewrite Rule…**](docs/development-mocks.md#automatic-rewrites) to change a custom header, a query parameter, a JSON object member or a response status automatically. Preview the change before enabling it. Rewrites apply to eligible buffered traffic.
- Select a live request and choose [**Map Remote… → Host and path**](docs/development-mocks.md#map-remote) to forward matching requests to a test origin. Review the scope before enabling it. Mitten preserves the original query, including repeated fields.
- [Set a breakpoint](docs/development-mocks.md#request-breakpoints) to change a request or response in flight. For a development app calling localhost, you can [delay a mock response](docs/development-mocks.md#delay-a-mock-response) to test a timeout or [redirect a request](docs/development-mocks.md#map-remote) to another server.
- Drag the edge of an editor, comparison or list to [resize it](docs/inspector.md#resize-a-sheet). Mitten remembers the size of each kind of sheet.
- Save a `.mitten` recording with notes and reopen it offline. You can also import and export HAR files.
- Choose **File → Create Redacted Report…** to review a [diagnostic snapshot](docs/privacy.md#create-a-redacted-report) of one request or the filtered rows. A read-only `.mittenreport` omits URLs, field names and values, payloads and note text. Status, order and timing ranges can still identify traffic.

### WebSockets, Proxy Listener and CLI

Select a [WebSocket](docs/inspector.md#websocket-messages) to search messages in either direction. Use **Actions** to send a message or pause the next one for editing. For terminal access, choose **Capture → CLI Access… → WebSockets** and start with [`mitten ws list`](docs/cli.md#websockets). Mitten keeps up to 16 KiB per message.

Point curl or Node.js at the standalone [Proxy Listener](docs/proxy-listener.md) to inspect traffic without installing the Network Extension. The expanded **Capture Setup** panel includes client instructions.

To follow requests from a terminal, choose **Capture → CLI Access…** and share one host’s request metadata with the [CLI](docs/cli.md) for five minutes. There’s also an [agent skill](docs/cli.md#use-the-installed-cli) for Codex, Claude Code, Pi and OpenCode.

## Privacy

Mitten runs [mitmproxy](https://mitmproxy.org) locally. It has no accounts or telemetry. A connected agent may send shared data to its model.

Review recordings and copied commands before sharing them. HAR export masks recognised credentials by default, but personal data and tokens can still appear in URLs and request bodies.

[Manage certificate trust, revoke access or remove Mitten](docs/privacy.md)

## Building from source

With [Xcode and Python set up](docs/development.md), run these commands from the repository root.

```sh
make preview   # build and open the offline Parcel sample
make test      # run the native, Python and loopback tests
```

The first build downloads and verifies the capture engine. Live All Apps capture requires a [signed installation](docs/single-app-installation.md).

[Architecture](docs/architecture.md) · [Contributing](CONTRIBUTING.md) · [Report a security issue](SECURITY.md)

## License

Mitten uses the [MIT License](LICENSE). See the [runtime notices](Engine/Runtime/README.md) for mitmproxy, mitmproxy_rs and their dependencies.
