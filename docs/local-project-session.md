# Capture a local project's requests

Choose **Open Traffic Inspector** from Mitten’s menu bar. Choose **Not Now** if Mitten offers to set up All Apps capture. If capture is running, choose **Capture → Stop Capture** and wait for it to finish. Choose **Capture → Local Project Session…**, then select **Loopback** or **OrbStack Compose**.

Enter a project label and the origin ports you want to capture. A session handles bodyless HTTP/1.1 GET, HEAD and uppercase DELETE and fixed-length JSON, EDN, form or binary POST, PUT and PATCH from one explicitly configured client. For HTTPS, give Mitten the origin’s public CA so it can verify the origin. The opted-in client uses the session’s public capture CA to verify Mitten. Direct clients keep their existing routing and origin trust.

After entering the origin settings below, click **Start Session**. Choose **Capture → Session Details… → Reveal Client Configuration**. Finder shows `client.json`, which holds the proxy address, approved origins, session credential and public capture CA path. Share the file only with the opted-in client. Return to the inspector after locating the file.

## Loopback

Start your controlled origin on `127.0.0.1` before starting capture. Enter the ports it actually listens on. For HTTPS, the leaf certificate must have an IP subject alternative name for `127.0.0.1`. Choose the origin’s public CA in the setup sheet.

If your project already uses the Farseer JSON-RPC client, see [Capture a Farseer JSON-RPC request](farseer-client-capture.md) for per-client proxy authentication and HTTPS trust.

### Send a request from a host Clojure REPL

In **Capture → Session Details…**, note the exact origin you want to call. Click **Reveal Client Configuration**. With `client.json` selected in Finder, press **Option–Command–C** to copy its pathname. Keep the configuration contents private.

Put [mitten_client.clj](../Fixtures/orbstack-clojure/mitten_client.clj) in your project directory. Start the Clojure CLI REPL there with JDK 21 and `data.json`. For HTTPS, add `-J-Djdk.http.auth.tunneling.disabledSchemes=` before `-M` to allow authenticated Basic CONNECT in this REPL JVM.

```sh
JAVA_HOME="$(/usr/libexec/java_home -v 21)" clojure \
  -Sdeps '{:deps {org.clojure/data.json {:mvn/version "2.5.1"}}}' -M -r
```

Paste the configuration pathname into the `def client` form and use the origin from Session Details. Choose request paths your service accepts. The helper returns a standard `java.net.http.HttpClient`.

```clojure
(load-file "mitten_client.clj")
(import '[java.net URI]
        '[java.net.http HttpRequest HttpRequest$BodyPublishers HttpResponse$BodyHandlers])

(def origin "http://127.0.0.1:31015")
(def client (mitten.client/loopback-client "/path/copied/from/Finder/client.json" origin))

(defn send! [request]
  (let [response (.send client request (HttpResponse$BodyHandlers/ofString))]
    {:status (.statusCode response) :body (.body response)}))

(send! (-> (HttpRequest/newBuilder (URI/create (str origin "/health")))
           (.GET)
           (.build)))

(send! (-> (HttpRequest/newBuilder (URI/create (str origin "/records")))
           (.header "Content-Type" "application/edn")
           (.POST (HttpRequest$BodyPublishers/ofString "{:name \"café\"}\n"))
           (.build)))
```

`ofString` sends a fixed-length UTF-8 body. Select the POST in the inspector and open **Request → Body** to read it or **Save Body…** to save the bytes. For HTTPS, set `origin` to the approved `https://127.0.0.1:<port>` and use the HTTPS REPL launch option above. The helper loads the public capture CA into that client’s SSL context. It proxies the selected scheme, address and port, and follows no redirects. Use an ordinary client with your usual trust for other endpoints.

Evaluate `(.close client)` when you finish and stop the session in Mitten. After starting a new session, reveal its new configuration and recreate the client.

### Run the controlled Loopback fixture

For a controlled origin that answers `GET /proof/<marker>`, run the repository Clojure client with JDK 21 and the Clojure 1.12.5, `spec.alpha` 0.5.238 and `core.specs.alpha` 0.4.74 jars. Use the exact scheme and port from Session Details. This example assumes an HTTPS origin already listening on port 31016.

```sh
python3 -B Fixtures/orbstack-clojure/project_client.py \
  /path/to/client.json https://127.0.0.1:31016 sample-https \
  --java /path/to/jdk21/bin/java --classpath '/path/to/clojure-jars/*'
```

For HTTP, repeat with the approved `http://127.0.0.1:<port>` and a new marker. The client sends the credential to the opted-in JVM on standard input. It uses HTTP/1.1, an exact-origin proxy selector and a proxy-only Basic authenticator. For HTTPS, the wrapper enables Basic CONNECT in that JVM and loads the session CA into the client’s in-memory trust context. The [loopback fixture](../Fixtures/orbstack-clojure/run.py) runs its own origin and proxy and closes both when it finishes.

### Capture a host JVM calling an OrbStack published port

In your Compose file, publish the service’s HTTP and HTTPS listeners to IPv4 loopback. In this example, `orders` listens on the container’s network interface on ports 8080 and 8443.

```yaml
services:
  orders:
    ports:
      - "127.0.0.1:31015:8080"
      - "127.0.0.1:31016:8443"
```

Start the service and confirm both published addresses from the directory containing the Compose file.

```sh
docker --context orbstack compose up -d orders
docker --context orbstack compose port orders 8080
docker --context orbstack compose port orders 8443
```

In Mitten, start a **Loopback** session for the published Mac ports, `31015` and `31016` in this example. For HTTPS, the service must present a certificate with the `127.0.0.1` IP subject alternative name. Select its public issuer CA in Mitten. Reveal the configuration and use the [host Clojure REPL](#send-a-request-from-a-host-clojure-repl) with the published URL. For a service that implements `/proof/<marker>`, you can also run the [fixture client command](#run-the-controlled-loopback-fixture). The opted-in JVM reads the capture CA from its session configuration. A second JVM can keep connecting directly to the same URLs with the origin’s CA.

If the service accepts POST, PUT or PATCH at `/proof/<marker>`, use the [request-file options](#send-json-edn-or-forms-with-post-put-or-patch) and a fresh marker. Filter the inspector by that marker, then open **Request → Body**. **Save Body…** saves the captured bytes. Stop the session when you finish. To remove a disposable test project, run `docker --context orbstack compose down` from its directory with the same `-p` and `-f` options you used for `up`, if any.

## Send a bodyless DELETE

Use an exact configured origin and a disposable record for a test. With the JDK 21 Clojure client configured above, build a request for the record’s URL with `(.DELETE builder)`. Call `.send` when you intend to delete the record. Mitten accepts the exact uppercase method with an absent `Content-Length` or one `Content-Length: 0`. Requests with a body, transfer encoding, `Expect`, trailers or an upgrade are refused.

To seed the controlled origin, put a fresh record ID in a JSON object with the value `reply`. Start the origin with `--delete-seed`. The certificate directory below contains the disposable origin’s `origin.crt` and `origin.key` with a `127.0.0.1` IP SAN.

```sh
printf '%s\n' '{"delete-demo":"reply"}' > delete-seed.json
python3 -B Fixtures/orbstack-clojure/services.py origin --bind 127.0.0.1 \
  --identity delete-demo --certs /path/to/fixture-certs --delete-seed delete-seed.json \
  --http-port 31015 --https-port 31016
```

Use the record ID as the marker in the client command above and add `--method DELETE` without `--body-file` or `--content-type`. The fixture sends one explicit DELETE to `/proof/records/<marker>?source=fixture` with the `X-Request-Marker` header. Use the public capture CA copy for HTTPS in Compose. The inspector shows the request headers and the origin’s response. If the connection fails before the response arrives, check the origin’s state before sending again. The origin may already have deleted the record.

Run the isolated native proof with a signed Debug build. Pass `--java` for a local JDK 21 path, or `--orbstack` for disposable Compose services with the pinned Temurin image.

```sh
python3 -B Fixtures/orbstack-clojure/run_delete.py /path/to/signed/Debug/Mitten.app
```

<a id="send-a-json-post"></a>
<a id="send-json-with-post-put-or-patch"></a>
<a id="send-json-or-edn-with-post-put-or-patch"></a>

## Send JSON, EDN or forms with POST, PUT or PATCH

Use an origin that accepts the method and media type at the requested path. With the repository Clojure client, add `--body-file /path/to/request.json` and use a new marker. The client defaults to POST with `Content-Type: application/json`. For EDN, use `--body-file /path/to/request.edn --content-type application/edn`. For a URL-encoded form, use `--body-file /path/to/request.form --content-type application/x-www-form-urlencoded`. Add `--method PUT` or `--method PATCH` for an update. The client sends the file bytes with a fixed length. In Compose, the body file path must be readable inside the elected service.

Mitten accepts 1 to 65,536 bytes with one `Content-Length` containing decimal digits without leading zeros and one `Content-Type` of `application/json`, `application/edn` or `application/x-www-form-urlencoded`. These three media types may include `charset=utf-8`. These methods require an unencoded body and exclude `Content-Encoding`, `Transfer-Encoding`, `Expect`, trailers and upgrades. Mitten forwards the bytes unchanged after the full body arrives. The origin handles parsing. An upload that ends early has no inspector row.

### Send a binary file

Use `--body-file /path/to/request.bin --content-type application/octet-stream` with uppercase POST, PUT or PATCH. Use a bare media type and the same HTTP/1.1 length and framing rules above. Both Loopback and private Compose sessions support binary uploads.

Choose **Request → Hex** to view retained bytes or **Save Body…** to write the original bytes to a file. Unredacted HAR stores the body as base64 using Mitten’s `_encoding` extension. Redacted HAR omits the binary request payload. Reopen a HAR for inspection. Replay requires the original capture’s verified body.

For a complete request that cannot be decoded as UTF-8, **Edit & Resend** opens with **Body · Unchanged**. **Copy as cURL** embeds the verified bytes in the command. Sending either way uses the caller’s ordinary routing and trust, so the original URL must be reachable outside the Local Project Session. [Replay and retention](edit-and-resend.md#transport-and-retention)

## Capture one OrbStack Compose service

Start local OrbStack. Find the full ID of the project’s private IPv4 Compose bridge and preload Mitten’s relay image on OrbStack.

```sh
docker --context orbstack network inspect --format '{{.Id}}' yourproject_default
docker --context orbstack pull python:3.13-slim@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7
```

In **OrbStack Compose** setup, enter that ID and the lowercase service name, such as `orders`. The HTTPS origin’s certificate needs a DNS subject alternative name for that service. Mitten starts a disposable relay on the bridge and resolves the unpublished origin through Compose DNS.

The proxy address inside the elected service is `host.docker.internal` with the port in `client.json`. Give only that service a mode-0600 copy of the JSON readable by the client process. For HTTPS, copy the session’s **public** capture CA to a separate file the client can read. Keep Mitten’s private session directory and keys on the Mac.

Use this template in a service that already has Python 3, JDK 21 and the same three Clojure jars. Place `project_client.py`, `client.clj` and `mitten_client.clj` from `Fixtures/orbstack-clojure` next to each other in that service. Substitute the service’s own paths. The repository smoke test below runs Java inside its Temurin worker through Compose. It uses Python on the Mac.

```sh
python3 -B /fixture/project_client.py /session/client.json \
  https://orders:8443 sample-https --public-capture-ca /session/capture-ca.pem \
  --java /opt/java/openjdk/bin/java --classpath '/jars/*'
```

For HTTP, use the approved `http://orders:<port>` and a new marker. The HTTP invocation needs only the private configuration file.

The relay carries up to 32 client connections at once and answers a further connection with `503 Service Unavailable`. It allows an origin up to 10 minutes to start answering a request. A connection that carries no bytes for 45 seconds after a response closes, and the client opens a new one for its next request.

### Run the repository's OrbStack smoke test

From the repository root, use host Python 3, OpenSSL with `req -addext`, the three jars in a local Maven repository, Docker Compose on OrbStack and a signed Debug build of Mitten. Run these checks before the smoke test.

```sh
docker --context orbstack context inspect orbstack --format '{{(index .Endpoints "docker").Host}}'
docker --context orbstack info --format '{{.OperatingSystem}}'
```

The first command should print the Unix endpoint for `~/.orbstack/run/docker.sock`, with an absolute home path. The second should print `OrbStack`.

```sh
python3 -B Fixtures/orbstack-clojure/run_app.py /path/to/signed/Debug/Mitten.app \
  --maven /path/to/maven/repository
```

The runner opens a separate Mitten process in the background and creates disposable Compose projects. It verifies HTTP and HTTPS GET, HEAD and JSON, EDN or form POST, PUT and PATCH, along with captured payload bytes, direct callers, rejected uploads and cleanup.

## Inspect, stop and restart

For the controlled sample, look for `response <marker> 200` in the client output. In Mitten, filter by the marker, select the matching request and check its URL, status and **Response → Body**. Open **Request → Body** to inspect the payload. EDN appears as literal text, including any tags. Use **Raw** for the original JSON formatting, **Hex** for retained bytes that fail text decoding, or **Save Body…** to save the captured bytes.

Starting the session and configuring a client with its credential opts that client into request and response capture. The inspector and search can show application data, including passwords and assertions submitted in login or OAuth forms. Native captures save retained headers and previews even when **Include complete bodies** is unchecked. **Save Body → As Captured** needs a retained complete body. Unredacted HAR includes retained data. Redacted HAR masks sensitive data in headers, queries and recognized JSON and form fields, including recognized names in bracketed form keys. It can omit bodies it cannot reliably redact. A secret in an arbitrary field or reflected in an ordinary response field can still appear in a redacted HAR.

Click **Stop** in the inspector, choose **Capture → Stop Capture**, or quit Mitten. Mitten closes the listener and attempts to remove the published configuration and CA files. For Compose it also closes the relay and reports if relay removal could not be confirmed. Remove any client copies or mounts you created for the elected service.

To continue directly, recreate the client with direct routing and its original origin trust. To capture again, wait for Stop to finish or reopen Mitten after Quit. Start a new **Local Project Session…**, reveal the new JSON and recreate the client with its endpoint and credential. For Compose, replace the elected service’s JSON copy. For HTTPS, also replace its public capture CA.
