(ns mitten.client
  (:require [clojure.java.io :as io])
  (:import [java.net Authenticator Authenticator$RequestorType InetSocketAddress PasswordAuthentication
            Proxy Proxy$Type ProxySelector URI URL]
           [java.net.http HttpClient HttpClient$Redirect HttpClient$Version]
           [java.nio.file Files LinkOption]
           [java.nio.file.attribute PosixFileAttributes PosixFilePermissions]
           [java.security KeyStore]
           [java.security.cert CertificateFactory]
           [java.time Duration]
           [javax.net.ssl SSLContext TrustManagerFactory]))

(defn- trust-context [certificate]
  (let [store (KeyStore/getInstance (KeyStore/getDefaultType))
        factory (TrustManagerFactory/getInstance (TrustManagerFactory/getDefaultAlgorithm))
        context (SSLContext/getInstance "TLS")]
    (.load store nil nil)
    (with-open [pem (io/input-stream (io/file certificate))]
      (.setCertificateEntry store "capture" (.generateCertificate (CertificateFactory/getInstance "X.509") pem)))
    (.init factory store)
    (.init context nil (.getTrustManagers factory) nil)
    context))

(defn- uri-origin [^URI uri]
  [(.getScheme uri) (.getHost uri) (.getPort uri)])

(defn http-client
  "Build the HTTP/1.1 client shared by the fixture and the host REPL."
  [{:keys [host port username password trusted-ca origin observe-route]}]
  (let [http-proxy (when host (Proxy. Proxy$Type/HTTP (InetSocketAddress. ^String host (int port))))
        selector (proxy [ProxySelector] []
                   (select [uri]
                     (let [target (uri-origin uri)
                           use-proxy (and http-proxy (= origin target))]
                       (when observe-route
                         (observe-route target (boolean use-proxy)))
                       [(if use-proxy http-proxy Proxy/NO_PROXY)]))
                   (connectFailed [_ _ _]))
        builder (doto (HttpClient/newBuilder)
                  (.version HttpClient$Version/HTTP_1_1)
                  (.followRedirects HttpClient$Redirect/NEVER)
                  (.connectTimeout (Duration/ofSeconds 4))
                  (.proxy selector))]
    (when (not-empty trusted-ca)
      (.sslContext builder (trust-context trusted-ca)))
    (when password
      (.authenticator builder
        (proxy [Authenticator] []
          (requestPasswordAuthenticationInstance [request-host _ request-port protocol _ scheme ^URL url type]
            ;; JDK 21 supplies the original target URL for both HTTP and HTTPS CONNECT.
            (when (and (= Authenticator$RequestorType/PROXY type)
                       (= host request-host) (= port request-port)
                       (= "http" protocol) (= "basic" scheme)
                       url (= origin [(.getProtocol url) (.getHost url) (.getPort url)]))
              (PasswordAuthentication. username (.toCharArray ^String password)))))))
    (.build builder)))

(defn- read-configuration [client-json]
  (let [read-json (try
                    (requiring-resolve 'clojure.data.json/read)
                    (catch java.io.FileNotFoundException _
                      (throw (IllegalStateException. "Add org.clojure/data.json to this REPL's dependencies."))))
        private-file (try
                       (let [attributes (Files/readAttributes (.toPath (io/file client-json))
                                                             PosixFileAttributes (make-array LinkOption 0))]
                         (and (.isRegularFile attributes)
                              (= (PosixFilePermissions/fromString "rw-------") (.permissions attributes))))
                       (catch Exception _
                         (throw (IllegalArgumentException. "Cannot open client.json. Use Reveal Client Configuration in the active Mitten session."))))]
    (when-not private-file
      (throw (IllegalArgumentException. "Use the regular mode-0600 client.json from Reveal Client Configuration.")))
    (try
      (with-open [reader (io/reader (io/file client-json) :encoding "UTF-8")]
        (read-json reader :extra-data-fn (requiring-resolve 'clojure.data.json/on-extra-throw)))
      (catch Exception _
        (throw (IllegalArgumentException. "Cannot read client.json. Reveal the file from the active Mitten session."))))))

(defn loopback-client
  "Open a JDK 21 HttpClient for an exact origin listed in the active Mitten Loopback session."
  [client-json origin]
  (let [{:strs [version proxyHost proxyPort username password origins captureCA]} (read-configuration client-json)]
    (when-not (and (= 1 version) (= "127.0.0.1" proxyHost)
                   (integer? proxyPort) (<= 1 proxyPort 65535) (= "mitten" username)
                   (string? password) (re-matches #"[0-9a-f]{64}" password)
                   (vector? origins))
      (throw (IllegalArgumentException. "Use client.json from an active Mitten Loopback session.")))
    (when-not (and (string? origin) (re-matches #"https?://127\.0\.0\.1:[1-9][0-9]{0,4}" origin)
                   (some #{origin} origins) (<= (.getPort (URI/create origin)) 65535))
      (throw (IllegalArgumentException. "Use the exact origin from Session Details, without a request path.")))
    (let [target (uri-origin (URI/create origin))
          https? (= "https" (first target))]
      (when (and https? (not (and (string? captureCA) (not-empty captureCA))))
        (throw (IllegalArgumentException. "The HTTPS client needs the capture CA from the active Mitten session.")))
      (try
        (http-client {:host proxyHost :port proxyPort :username username :password password
                      :origin target :trusted-ca (when https? captureCA)})
        (catch java.io.IOException _
          (throw (IllegalArgumentException. "Cannot read the HTTPS capture CA. Reveal the configuration from the active session.")))
        (catch java.security.cert.CertificateException _
          (throw (IllegalArgumentException. "Cannot load the HTTPS capture CA. Reveal the configuration from the active session.")))))))
