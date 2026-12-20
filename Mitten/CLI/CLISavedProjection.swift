import Foundation

/// The saved grant retains only this projection. Source identifiers, URLs and
/// body ownership never become part of its immutable evidence.
enum CLISavedProjection {
    static func canonicalHost(_ input: String) -> String? { CLISavedHost.canonical(input) }

    @MainActor
    static func make(in store: FlowStore, host: String) throws -> [CLISavedRow] {
        guard canonicalHost(host) == host, store.order.count <= CaptureFile.rowLimit else {
            throw CaptureFileError.changed
        }
        var result: [CLISavedRow] = []
        for id in store.order {
            guard let flow = store.flows[id], !flow.importedFromHAR,
                  !flow.isLocallySent, flow.replayOf == nil,
                  requestedHost(flow) == host,
                  flow.status.map({ (100...999).contains($0) }) ?? true else { continue }

            let state: String
            if let tunnel = flow.tunnel {
                switch tunnel.state {
                case "open": state = "opaqueEnded"
                case "closed": state = "opaqueClosed"
                case "error": state = "opaqueError"
                default: continue
                }
            } else if flow.error != nil {
                state = "failed"
            } else if flow.interrupted || flow.status == nil {
                state = "interrupted"
            } else {
                state = "decoded"
            }
            let elapsed = state == "interrupted" || state == "opaqueEnded" ? nil : milliseconds(flow)
            let verb = flow.method ?? ""
            let method = flow.tunnel != nil ? "TLS" :
                (!flow.methodTruncated && CLIRow.httpMethods.contains(verb) ? verb : "OTHER")
            result.append(CLISavedRow(id: UUID().uuidString, method: method, state: state,
                                      status: flow.tunnel == nil ? flow.status : nil,
                                      milliseconds: elapsed, sequence: result.count + 1))
        }
        return result
    }

    private static func milliseconds(_ flow: TrafficFlow) -> Double? {
        guard let start = flow.started, let end = flow.ended,
              start.isFinite, end.isFinite, start >= 0, end >= start else { return nil }
        let value = (end - start) * 1000
        return value.isFinite ? value : nil
    }

    static func requestedHost(_ flow: TrafficFlow, webSocket: Bool = false) -> String? {
        if let tunnel = flow.tunnel {
            guard flow.method == "TLS", !flow.methodTruncated, let sni = tunnel.sni,
                  let host = canonicalHost(sni), !host.hasPrefix("["),
                  // Strict host parsing admits numeric-final labels only for IPv4.
                  host.split(separator: ".").last?.allSatisfy({ $0.isNumber }) == false else { return nil }
            return host
        }
        guard flow.method != "TLS", flow.method != "TCP", let url = flow.copyableURL else { return nil }
        let secure = url.prefix(8).lowercased() == "https://"
        guard secure || (webSocket && url.prefix(7).lowercased() == "http://"),
              !url.contains("\\"), url.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
              }), validEscapes(url) else { return nil }
        let authority = url.utf8.dropFirst(secure ? 8 : 7).prefix(261).prefix { $0 != 47 && $0 != 63 && $0 != 35 }
        guard !authority.isEmpty, authority.count <= 260 else { return nil }
        let text = String(decoding: authority, as: UTF8.self)
        guard let parts = text.wholeMatch(of: #/(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9_.-]+)(?::([0-9]+))?/#),
              let host = CLISavedHost.canonical(String(parts.1), allowUnderscores: webSocket),
              let components = URLComponents(string: url), components.scheme?.lowercased() == (secure ? "https" : "http"),
              components.host != nil, URL(string: url, encodingInvalidCharacters: false) != nil else { return nil }
        if let port = parts.2, Int(port).map({ (1...65535).contains($0) }) != true { return nil }
        return host
    }

    private static func validEscapes(_ url: String) -> Bool {
        var bytes = url.utf8.makeIterator()
        while let byte = bytes.next() {
            if byte == 37 {
                guard let first = bytes.next(), let second = bytes.next(),
                      isHex(first), isHex(second) else { return false }
            }
        }
        return true
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }
}
