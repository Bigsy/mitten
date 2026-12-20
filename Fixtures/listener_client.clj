(ns parcel-repl
  (:import [java.net Authenticator Authenticator$RequestorType ProxySelector PasswordAuthentication URI]
           [java.security MessageDigest]
           [javax.net.ssl HttpsURLConnection SNIHostName SSLSocketFactory]))

;; JDK 21 omits SNI for single-label localhost. This disposable REPL connects
;; through an HTTP CONNECT tunnel, so only the layered socket overload is used.
(defn install-localhost-sni []
  (let [factory (HttpsURLConnection/getDefaultSSLSocketFactory)]
    (HttpsURLConnection/setDefaultSSLSocketFactory
      (proxy [SSLSocketFactory] []
        (getDefaultCipherSuites [] (.getDefaultCipherSuites factory))
        (getSupportedCipherSuites [] (.getSupportedCipherSuites factory))
        (createSocket [socket host port close]
          (assert (= host "localhost"))
          (let [tls (.createSocket factory socket host port close)
                params (.getSSLParameters tls)]
            (.setServerNames params [(SNIHostName. host)])
            (.setSSLParameters tls params)
            tls))))))

(defn install-authenticator []
  (let [port (Integer/parseInt (System/getProperty "http.proxyPort"))
        password (System/getenv "PARCEL_PROXY_PASSWORD")]
    (Authenticator/setDefault
      (proxy [Authenticator] []
        (requestPasswordAuthenticationInstance [host _ request-port protocol _ scheme _ type]
          (when (and password
                     (= Authenticator$RequestorType/PROXY type)
                     (= "127.0.0.1" host)
                     (= port request-port)
                     (= "http" protocol)
                     (= "basic" scheme))
            (PasswordAuthentication. "mitten" (.toCharArray password))))))))

(defn fetch [marker url]
  (let [uri (URI/create url)
        route (.select (ProxySelector/getDefault) uri)
        connection (.openConnection (.toURL uri))]
    (try
      (.setConnectTimeout connection 4000)
      (.setReadTimeout connection 9000)
      (.setRequestProperty connection "Connection" "close")
      (let [status (.getResponseCode connection)
            leaf (when (and (= 200 status) (instance? HttpsURLConnection connection))
                   (let [cert (first (.getServerCertificates connection))]
                     (format "%064x" (BigInteger. 1 (.digest (MessageDigest/getInstance "SHA-256") (.getEncoded cert))))))]
        (with-open [response (if (< status 400) (.getInputStream connection) (.getErrorStream connection))]
          (when response (.readAllBytes response)))
        (locking *out*
          (println (str "parcel-repl " marker " " status " " (or leaf "-") " " route))))
      (finally
        (.disconnect connection)))))

(defn bypass [marker url]
  (let [before (System/getProperty "http.nonProxyHosts")]
    (try
      (System/clearProperty "http.nonProxyHosts")
      (fetch marker url)
      (finally
        (System/setProperty "http.nonProxyHosts" before)))))
