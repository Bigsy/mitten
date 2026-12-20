(import '[java.io File]
        '[java.net URI]
        '[java.net.http HttpRequest HttpRequest$BodyPublishers HttpResponse$BodyHandlers]
        '[java.time Duration]
        '[java.util Base64])

(load-file (str (File. (.getParentFile (.getAbsoluteFile (File. *file*))) "mitten_client.clj")))

(let [[scheme marker ca host port target-host target-port username body-file method content-type prime-marker] *command-line-args*
      body-file (not-empty body-file)
      prime-marker (not-empty prime-marker)
      host (not-empty host)
      password (when host (not-empty (read-line)))
      port (when host (Integer/parseInt port))
      target-host (or target-host "orders")
      target-port (if target-port (Integer/parseInt target-port) ({"http" 8080 "https" 8443} scheme))
      origin (str scheme "://" target-host ":" target-port)
      request (fn [path marker]
                (doto (HttpRequest/newBuilder (URI/create (str origin path)))
                  (.timeout (Duration/ofSeconds 8))
                  (.header "X-Request-Marker" marker)))
      delete? (= "DELETE" method)
      binary? (and content-type (.equalsIgnoreCase "application/octet-stream" content-type))
      path (if delete? (str "/proof/records/" marker "?source=fixture") (str "/proof/" marker))
      builder (request path marker)]
  (when-not (= 21 (.feature (Runtime/version)))
    (throw (IllegalStateException. "The fixture requires JDK 21")))
  (println "runtime" (System/getProperty "java.vendor") (System/getProperty "java.version")
           "Clojure" (clojure-version) "java.net.http.HttpClient")
  (try
    (cond
      delete? (do
                (when body-file (throw (IllegalArgumentException. "DELETE is bodyless")))
                (.DELETE builder))
      body-file (do
                  (.header builder "Content-Type" (or content-type "application/json"))
                  (.method builder (or method "POST") (HttpRequest$BodyPublishers/ofFile (.toPath (File. body-file))))))
    (with-open [client (mitten.client/http-client
                         {:host host :port port :username (or username "worker") :password password
                          :origin [scheme target-host target-port] :trusted-ca ca
                          :observe-route (fn [[scheme host port] proxied?]
                                           (println "selector" scheme host port (if proxied? "proxy" "direct")))})]
      (when prime-marker
        (let [prime (.build (request (str "/proof/" prime-marker) prime-marker))
              reply (.send client prime (HttpResponse$BodyHandlers/discarding))]
          (when-not (= 200 (.statusCode reply))
            (throw (IllegalStateException. "The authentication priming GET failed")))
          (println "primed" prime-marker)))
      (let [response (.send client (.build builder) (if binary? (HttpResponse$BodyHandlers/ofByteArray)
                                                                 (HttpResponse$BodyHandlers/ofString)))]
        (if binary?
          (let [headers (.headers response)]
            (println "response-bytes" marker (.statusCode response)
                     (pr-str (vec (.allValues headers "Content-Type"))) (pr-str (vec (.allValues headers "X-Receipt")))
                     (.encodeToString (Base64/getEncoder) (.body response))))
          (println "response" marker (.statusCode response) (.body response)))
        (when-let [session (.orElse (.sslSession response) nil)]
          (let [certificate (first (.getPeerCertificates session))]
            (doseq [[kind name] (.getSubjectAlternativeNames certificate)]
              (println "peer-san" marker kind name))))))
    (catch java.io.IOException error
      (println "failure" marker (.getName (class error)) (.getMessage error))
      (System/exit 2))))
