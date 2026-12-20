# Network simulation

Use Mitten to test a client against a slow service or a failed exchange. Start with a request you can repeat safely. A shaped POST can still create an order on the server.

1. Capture the request in All Apps or through Proxy Listener. For HTTPS, [approve inspection](development-mocks.md#inspect-https) first. Make a new connection if the row still shows a tunnel.
2. Right-click the decoded row and choose **Simulate Network…**. Check the method, exact URL and application. To start without a capture, open **Rules → New Simulation…**.
3. Choose a profile or enter custom settings. Save the rule and enable it when ready. Wait for the engine to confirm activation in **Rules**.
4. Repeat the request. Look for the simulation indicator in the traffic table and select the row for the recorded outcome and settings. Compare a second, unmatched request to distinguish a slow origin from an artificial delay.
5. Choose **Simulation Active · Stop** in the traffic window or in Rules to disable all simulations together. This leaves the other rule switches alone. Open **Rules** to turn off, edit or remove one simulation. Saved rules reopen disabled.

## Test a retry

Choose **Offline**, **Timeout** or **Drop Connection** in the simulation editor. Set **Number of requests to fail** to `2` and enable the rule. Leave the field blank for continuous failures.

For example, match one exact GET request and select **Executable** where available. The first two matching requests fail. The third and later matches go to the real server, which can still return an error. The inspector shows each failed attempt and marks requests after the limit as passed through. No lower-priority action runs in place of the exhausted simulation.

The limit is 1–1,000. Mitten counts a request when the rule wins. A request that fails its conditions leaves the count unchanged. When a decision needs JSON, the buffered body must arrive first. Concurrent requests count in that order, including a request cancelled later. Connections share the counter. With **Any App**, another matching client can use an attempt. Choose a specific executable or narrow the URL to isolate your test.

To repeat the sequence, disable the rule, wait for confirmation and enable it again. A new capture or a change to the match, conditions, scope or simulation settings resets the counter. Pausing and unrelated rule changes preserve it. Saved rules reopen disabled.

## Choose the target

**Exact URL** includes the method and query. The full URL goes into local rule storage, so avoid secrets. **Host** covers every method and path on that host within the chosen scheme and port. A blank port means the default for the scheme. **Pattern** uses the [saved rule matcher](development-mocks.md#host-and-path-patterns), including subdomain and path-prefix wildcards. Patterns ignore the query.

Use **Executable** when Mitten can verify the originating executable. The listener receives a proxy connection without that identity. Choose **Any App** for listener traffic. This can affect other clients of the same service. Local Project Session, scoped development localhost grants, opaque TLS, CONNECT and WebSocket upgrades are outside this feature. A rule cannot turn on inspection or change the route.

Choose [**Conditions…**](development-mocks.md#request-conditions) to test request headers, query parameters or buffered JSON. Turn off upload throttling before adding a JSON test. Upload limits take effect before the body arrives.

## Choose the effect

The presets are repeatable test settings. Actual mobile and wireless connections vary.

| Profile | Added latency | Upload (B/s) | Download (B/s) |
| --- | ---: | ---: | ---: |
| 3G | 200 ms | 49,152 | 131,072 |
| 4G | 50 ms | 1,048,576 | 4,194,304 |
| Poor Wi-Fi | 350 ms | 65,536 | 262,144 |
| Offline | Immediate local HTTP 503 | — | — |

**Shape Traffic** delays the request once before it goes upstream. Each cap sets the maximum rate of the encoded HTTP body in bytes per second, excluding framing, headers and TLS. Each exchange gets its own limits, including streams on the same HTTP/2 connection. Leave a field empty to omit that effect. Set at least one effect. Delays range from 1 to 30,000 ms and rates from 1,024 to 104,857,600 B/s. Use **Save Profile** to reuse a named set of values locally. Rules copy those values, so removing the profile leaves existing rules intact.

Mitten sends capped bodies in small pieces. Short transfers can fit in a single piece, and the client's send buffer can accept an upload before it reaches the server. Use a multi-second transfer and measure upload at the origin. Slower endpoints, scheduling and flow control can reduce observed rates. Capped bodies can appear as streamed in the inspector. Features that require a complete buffered message may be unavailable.

| Failure | What the client sees |
| --- | --- |
| Offline | A local HTTP 503. Use this for the client's unavailable-service path. |
| Timeout | The request waits for the chosen interval, then the exchange closes. Set a shorter client deadline to exercise the client's own timeout. |
| Drop Connection | An immediate close on HTTP/1 or a reset of the matching HTTP/2 stream. Other streams can continue. |

These failures prevent delivery of the HTTP request to the origin. A connection or TLS handshake may already have occurred. Clients may retry automatically. Mitten simulates HTTP behaviour only. It leaves macOS network settings, reachability, packet delivery, DNS and other applications' direct connections unchanged.

When Mitten streams a capped HTTP/2 body to HTTP/1.1, it uses chunked transfer encoding so that trailers can arrive after the body. An older origin that requires Content-Length may reject a chunked upload with HTTP 411. HTTP/1.0 cannot carry trailers. The [transport adapter](architecture.md#network-simulation) also uses a smaller per-stream receive window on HTTP/2 connections. This may affect peak throughput on high-latency links even for an unmatched stream.

## Interactions and limits

One eligible saved action wins. Existing development rules keep their precedence. An eligible executable rule beats Any App, a more specific match wins within a scope, and saved order breaks ties. Mitten starts comparing eligible actions at request headers. Map Remote and upload limits take precedence over candidates still waiting for a body. Other decisions can wait for the original buffered request. Already streaming uploads exclude actions requiring a buffered request. A winning simulation excludes later actions on that exchange, even after you disable it. Test overlaps by checking the recorded rule ID and the origin receipt.

Turning off or replacing a winning rule releases its rate limits and delay. A pending simulated failure is terminated to prevent an unintended send. Pausing suspends simulation. Stopping capture or losing inspection access can interrupt in-flight traffic. Nothing can undo bytes already delivered. With 64 concurrent simulations in progress, further matching requests can fail with an unavailable outcome. Unmatched traffic remains eligible for normal forwarding.

The inspector uses the engine's settings at the time of the exchange. It reports configured limits, not measured throughput. The simulation annotations stay in live memory. Native recordings, HAR and CLI v1 omit them. The exchange itself, including a local 503 or an error, may still be recorded.
