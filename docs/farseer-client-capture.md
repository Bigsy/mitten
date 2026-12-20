# Capture a Farseer JSON-RPC request

Use a Mitten [Loopback session](local-project-session.md#loopback) to capture the JSON POST from an existing Farseer client. This walkthrough uses Farseer 0.1.2, Clojure 1.12.5, the Clojure CLI and JDK 21. It calls `(client/call client :user/get-by-id [1])`, the same invocation used in Farseer's upstream test. [Clojars artifact](https://clojars.org/com.github.igrishaev/farseer-client) · [Upstream test](https://github.com/igrishaev/farseer/blob/dce11a3a91ba91ff409de921f45e8eeb5f22153f/farseer-client/test/farseer/client_test.clj#L54-L62)

## Prepare Parcel and two projects

From the Mitten checkout, start the controlled Parcel fixture in a terminal. Use Python 3 and an `openssl` with `req -addext` support. Leave this terminal running while you send requests.

```sh
python3 -B -c '
from contextlib import ExitStack
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Event
from Fixtures.traffic import origins

with ExitStack() as stack:
    directory = Path(stack.enter_context(TemporaryDirectory(prefix="mitten-farseer-")))
    ca, ports = origins(stack, directory)
    print("HTTP  http://127.0.0.1:{}".format(ports["http"]))
    print("HTTPS https://127.0.0.1:{}".format(ports["https"]))
    print(f"Origin CA {ca}")
    try:
        Event().wait()
    except KeyboardInterrupt:
        pass
'
```

Create two project directories, one opted in and one direct. Put this `deps.edn` in each. From each directory run `export JAVA_HOME="$(/usr/libexec/java_home -v 21)"` and `clojure -Srepro -P` before starting the Mitten session.

```clojure
{:deps {org.clojure/clojure {:mvn/version "1.12.5"}
        com.github.igrishaev/farseer-client {:mvn/version "0.1.2"}}
 :mvn/repos {"central" {:url "https://repo.maven.apache.org/maven2/"}}}
```

## Configure Farseer

Save the following as `call.clj` in each directory. It builds one client for the chosen origin and disables redirects. Farseer serializes the JSON-RPC envelope and sends it via clj-http and Apache HttpClient. The fixed request ID makes the body bytes repeatable.

```clojure
(require '[cheshire.core :as json]
         '[clojure.java.io :as io]
         '[farseer.client :as client])
(import '[java.net URI]
        '[java.security KeyStore]
        '[java.security.cert CertificateFactory])

(defn trust-store [pem]
  (with-open [stream (io/input-stream pem)]
    (doto (KeyStore/getInstance (KeyStore/getDefaultType))
      (.load nil nil)
      (.setCertificateEntry "peer" (.generateCertificate
                                      (CertificateFactory/getInstance "X.509") stream)))))

(defn mitten-options [configuration origin]
  (with-open [reader (io/reader configuration)]
    (let [{:keys [version origins proxyHost proxyPort username password captureCA]}
          (json/parse-stream reader true)]
      (when-not (and (= version 1) (some #{origin} origins) (= proxyHost "127.0.0.1"))
        (throw (IllegalArgumentException. "Use an exact Loopback origin from Session Details.")))
      (cond-> {:http/proxy-host proxyHost
               :http/proxy-port proxyPort
               :http/proxy-user username
               :http/proxy-pass password
               :http/proxy-ignore-hosts #{}}
        (= "https" (.getScheme (URI/create origin)))
        (assoc :http/trust-store (trust-store captureCA))))))

(let [[origin marker trust-path configuration] *command-line-args*
      target (URI/create origin)]
  (when-not (and (re-matches #"https?://127\.0\.0\.1:[1-9][0-9]{0,4}" origin)
                 (<= (.getPort target) 65535)
                 (re-matches #"[a-z0-9-]+" marker))
    (throw (IllegalArgumentException. "Pass the loopback origin with its port and a marker.")))
  (let [route (cond
                configuration (mitten-options configuration origin)
                (= "https" (.getScheme target)) {:http/trust-store (trust-store trust-path)}
                :else {})
        client (client/make-client
                (merge {:http/url (str origin "/v1/orders/" marker)
                        :http/headers {"X-Mitten-Test" marker}
                        :http/redirect-strategy :none
                        :rpc/fn-id (constantly 42)}
                       route))]
    (prn (client/call client :user/get-by-id [1]))))
```

Start a Loopback session in Mitten with both Parcel ports and select the public origin certificate printed by the fixture. In **Capture → Session Details…**, choose **Reveal Client Configuration**. With `client.json` selected in Finder, press **Option–Command–C** to copy its pathname. The JSON holds the session credential. Give its pathname only to the opted-in project and keep the contents out of source, command arguments and logs.

In the following commands, set `parcel_http`, `parcel_https` and `origin_ca` to the values printed by the fixture. Set `mitten_config` to the copied pathname in the opted-in terminal. Substitute the paths to your two project directories.

```sh
cd /path/to/opted-in-project
clojure -Srepro -M call.clj "$parcel_http" farseer-opted-http - "$mitten_config"
clojure -Srepro -M call.clj "$parcel_https" farseer-opted-https - "$mitten_config"
```

For HTTPS, Mitten verifies Parcel using the origin certificate. The opted-in client verifies Mitten using the session's public capture CA loaded into its own in-memory trust store. Apache HttpClient handles HTTP proxy authentication and HTTPS CONNECT using the options from `client.json`.

While the session is active, send both requests from the direct project. It connects to Parcel and uses the origin certificate for HTTPS.

```sh
cd /path/to/direct-project
clojure -Srepro -M call.clj "$parcel_http" farseer-direct-http -
clojure -Srepro -M call.clj "$parcel_https" farseer-direct-https "$origin_ca"
```

## Inspect the 422

Parcel returns 422 to all four calls because the JSON-RPC envelope has no top-level positive `quantity`. Farseer prints the decoded error body. Match the four markers to the receipts in the Parcel terminal. The inspector shows the two opted-in POSTs with status 422. For each, open **Request → Body** to read the JSON-RPC payload, and use **Save Body…** to save the request bytes. The direct markers have no inspector rows.

Stop the session in Mitten and stop Parcel with **Control–C**. Mitten removes `client.json` and its capture CA when the session stops. Reveal the new configuration if you start another session.
