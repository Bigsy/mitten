#if DEBUG
import Darwin
import Foundation

enum PreviewFixture {
    static let target = TargetLabel(name: "Parcel", pid: 8787, appIdentity: "bundle:test.parcel")
    /// The verified executable of Parcel's rows. No bundle exists there, so they take its path identity.
    static let parcelPath = "/Applications/Parcel.app/Contents/MacOS/Parcel"
    static let session = "parcel-preview"
    static let listeningPorts = [ListeningPort(port: 3000, process: "node", directory: "parcel-web"),
                                 ListeningPort(port: 5173, process: "node", directory: "parcel-admin"),
                                 ListeningPort(port: 8080, process: "java", directory: "parcel-orders"),
                                 ListeningPort(port: 31015, process: "OrbStack")]
    static let request = #"{"quantity":0}"#
    static let response = #"{"error":"quantity must be positive"}"#
    static let baselinePreviewID = "parcel-baseline-422"
    static let comparisonPreviewID = "parcel-comparison-201"
    static let multipartID = "parcel-multipart-review-buffered"
    static let multipartBoundary = "------------------------abcdefghijklmnopqrstuv"
    static let multipartType = "multipart/form-data; boundary=\"\(multipartBoundary)\""
    static let multipartUpload = Data([0x50, 0x41, 0x52, 0x43, 0x45, 0x4c, 0, 0xff,
                                       0x0d, 0x0a, 0x66, 0x69, 0x6c, 0x65, 0x0d, 0x0a])

    /// The same two parts and payload bytes as the curl wire fixture, with a stable preview boundary.
    static func multipartBody(upload: Data = multipartUpload) -> Data {
        let delimiter = "--\(multipartBoundary)"
        let label = "\(delimiter)\r\nContent-Disposition: form-data; name=\"label\"\r\n\r\nParcel\r\n"
        let file = "\(delimiter)\r\nContent-Disposition: form-data; name=\"upload\"; filename=\"parcel.bin\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n"
        return Data((label + file).utf8) + upload + Data("\r\n\(delimiter)--\r\n".utf8)
    }

    @MainActor
    static func seedMultipart(_ store: FlowStore, retain: Bool) async {
        guard let session = store.sessionID else { return }
        let body = multipartBody()
        let request = MessageSnapshot(headers: [Header("Content-Type", multipartType)],
                                      body: .init(kind: .binary, mime: "multipart/form-data", byteCount: body.count))
        let event = FlowEvent(sessionID: session, type: .response, flowID: multipartID, method: "POST",
                              url: "https://api.parcel.test/v1/uploads?marker=\(multipartID)", started: 1042,
                              status: 200, statusReason: "OK", request: request)
        store.apply([.event(event)], from: session)
        store.selectedID = multipartID
        guard retain, let spool = store.bodies else { return }
        let record = StoredRecord(flowID: multipartID, side: .request, bytes: body.count,
                                  diskBytes: BodyFormat.diskSize(body.count), complete: true,
                                  contentType: multipartType)
        let size = await Task.detached { try? spool.write(record.name, contents: body) }.value
        guard size == record.diskBytes else { return }
        store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: [record]))], from: session)
    }

    @MainActor
    static func seedComparison(_ store: FlowStore, partial: Bool, requests: Bool = false, json: Bool = false) {
        let url = "https://api.parcel.test/v1/orders/warehouse/bristol/dispatch/collect-for-delivery"
            + "?tracking=1234567890abcdefghijklmnopqrstuvwxyz&mode=standard&include=shipment-history"
        let received = 1_790_000_000.0
        var first = FlowEvent(sessionID: session, type: .response, flowID: baselinePreviewID,
                              method: "POST", url: url, started: received, status: 422, statusReason: "Unprocessable Content",
                              response: .init(headers: [Header("Content-Type", "application/json"),
                                                        Header("X-Parcel-Validation", "quantity")],
                                              body: .init(kind: .text, text: response, truncated: false)))
        var second = FlowEvent(sessionID: session, type: .response, flowID: comparisonPreviewID,
                               method: "POST", url: url, started: received + 17, status: 201, statusReason: "Created",
                               response: .init(headers: [Header("Content-Type", "application/json"),
                                                         Header("Location", "/v1/orders/18")],
                                               body: .init(kind: .text, text: #"{"order":18,"state":"shipped"}"#,
                                                           truncated: partial)))
        if json {
            first.response?.body?.text = #"{"timestamp":1000,"error":"Invalid quantity","order":null}"#
            second.response?.body?.text = #"{"order":18,"timestamp":1017,"tracking":null}"#
        }
        if requests || json {
            first.url = "https://api.parcel.test/v1/orders?mode=standard&tag=a&tag=b"
            second.method = "PUT"
            second.url = "https://api.parcel.test/v1/orders/18?mode=express&tag=b&tag=a"
            first.request = .init(headers: [Header("Content-Type", "application/json"), Header("X-Depot", "Leeds")],
                                  body: .init(kind: .text, text: request, truncated: false))
            second.request = .init(headers: [Header("Content-Type", "application/json"), Header("X-Depot", "Bristol")],
                                   body: .init(kind: .text, text: #"{"quantity":12}"#, truncated: partial),
                                   headersTruncated: partial)
            if json {
                first.request?.body?.text = #"{"timestamp":1000,"items":[{"sku":"P17","quantity":0}]}"#
                second.request?.body?.text = #"{"items":[{"quantity":12,"sku":"P17"}],"timestamp":1017}"#
            }
        }
        store.apply([.event(first), .event(second)], from: session)
    }

    static func breakpointHolds(_ flow: TrafficFlow) -> [BreakpointHold] {
        let expiry = Date().addingTimeInterval(300).timeIntervalSince1970
        let url = flow.url ?? "https://api.parcel.test/v1/orders"
        let pairs = [Header("Content-Type", "application/json")]
        return [BreakpointHold(id: .init(session: session, flow: flow.id, phase: .request),
                               message: .init(method: "POST", url: url, headers: pairs, body: request), expires: expiry),
                BreakpointHold(id: .init(session: session, flow: "other-preview", phase: .response),
                               message: .init(method: "POST", url: url, status: 422, headers: pairs, body: response), expires: expiry)]
    }

    @MainActor
    static func seed(_ store: FlowStore, bodies: BodySpool? = nil, allApps: Bool = false, headerFixture: Bool = false,
                     session: String = session) {
        store.begin(session, bodies: bodies)
        store.apply((0..<40).flatMap { events(for: $0, allApps: allApps, headerFixture: headerFixture, session: session) }, from: session)
        store.selectedID = "order-17"
    }

    /// The preview with a real spool, as a capture whose engine keeps complete bodies: real, encrypted
    /// files, written off the main thread, then reported in a `stored` event as the engine would.
    @MainActor
    static func seedWithBodies(_ store: FlowStore, bodies: BodySpool?, headerFixture: Bool = false,
                               session: String = session) async {
        seed(store, bodies: bodies, allApps: true, headerFixture: headerFixture, session: session)
        guard let bodies else { return }
        let written = await Task.detached(priority: .userInitiated) { writeBodies(bodies, session: session) }.value
        store.apply(written.events.map { .event($0) }, from: session)
        // A response still arriving: the engine's preview of its first chunks.
        var arriving = FlowEvent(sessionID: session, type: .preview, flowID: "parcel-9")
        let start = String(decoding: shipmentsDocument(count: 90).prefix(20 * 1024), as: UTF8.self)
        arriving.response = MessageSnapshot(body: BodyPreview(kind: .text, text: start, truncated: true, mime: "application/json"))
        store.apply([.event(arriving)], from: session)
        store.apply([.event(FlowEvent(sessionID: session, type: .stored, bodies: written.records))], from: session)
    }

    @MainActor
    static func seedRewriteEvidence(_ store: FlowStore, session: String) {
        let id = "parcel-rewrite"
        let decision = RuleDecision(id: UUID(), scope: .executable, match: .exactURL,
                                    action: .rewrite, phase: .response, outcome: .rewritten)
        let evidence = RewriteEvidence(phase: .response, kind: .json, name: "/delivery",
                                       before: #"{"service":"standard","priority":false}"#,
                                       after: #"{"service":"express","priority":true}"#)
        let reply = #"{"order":17,"delivery":{"service":"express","priority":true}}"#
        store.apply([.event(.init(sessionID: session, type: .response, flowID: id, method: "GET",
                                  url: "https://api.parcel.test/v1/orders/17", started: 1050, ended: 1050.02,
                                  status: 200, response: .init(headers: [Header("Content-Type", "application/json")],
                                                              body: .init(kind: .text, text: reply, truncated: false)),
                                  ruleDecision: .init(decision), rewriteEvidence: .init(evidence)))], from: session)
        store.selectedID = id
    }

    @MainActor
    static func seedRuleDecisions(_ store: FlowStore, session: String) {
        guard let exactID = UUID(uuidString: "0DEFF370-5525-4FB7-BE29-9F4298DE7678"),
              let patternID = UUID(uuidString: "B216FD3C-6900-441A-9D0D-A3C4E9F3AB75"),
              let mapID = UUID(uuidString: "8144480B-F32D-4242-BFF4-C61B27D091F9") else { return }
        let url = "https://api.parcel.test/v1/orders"
        let mock = "parcel-rule-mock"
        let fallback = "parcel-rule-fallback"
        let rejected = "parcel-rule-rejected"
        store.apply([
            .event(.init(sessionID: session, type: .request, flowID: mock, method: "GET", url: url, started: 1060)),
            .event(.init(sessionID: session, type: .response, flowID: mock, ended: 1060.025, status: 200,
                         mocked: true, ruleDecision: .init(.init(id: exactID, scope: .executable, match: .exactURL,
                                                                 action: .mock, phase: .request, outcome: .prepared)))),
            .event(.init(sessionID: session, type: .request, flowID: fallback, method: "GET", url: url, started: 1061)),
            .event(.init(sessionID: session, type: .response, flowID: fallback, ended: 1061.009, status: 200,
                         mocked: true, ruleDecision: .init(.init(id: patternID, scope: .anyApp, match: .wildcardPrefix,
                                                                 action: .mock, phase: .request, outcome: .prepared)))),
            .event(.init(sessionID: session, type: .request, flowID: rejected, method: "GET", url: url, started: 1062)),
            .event(.init(sessionID: session, type: .error, flowID: rejected, ended: 1062.003,
                         reason: "The destination shares the source socket address.", mappedOrigin: "https://localhost:41005",
                         ruleDecision: .init(.init(id: mapID, scope: .development, match: .exactURL,
                                                   action: .mapRemote, phase: .request, outcome: .rejected))))
        ], from: session)
        store.selectedID = mock
    }

    @MainActor
    static func savedCapture(_ store: FlowStore) throws -> URL {
        var file = store.snapshot()
        guard let index = file.flows.firstIndex(where: { $0.id == "order-17" }) else {
            throw CaptureFileError.empty
        }
        file.flows[index].response.headers?.append(Header("X-Parcel-Validation", "quantity"))
        let original = file.flows[index]
        var replay = TrafficFlow(id: "saved-edited-order", method: "POST", url: original.url,
                                 started: 1041, ended: 1041.021, status: 201, statusReason: "Created",
                                 request: .init(headers: original.request.headers,
                                                body: .init(kind: .text, text: #"{"quantity":12}"#, mime: "application/json", replayUTF8: true)),
                                 response: .init(headers: [Header("content-type", "application/json; charset=utf-8"), Header("X-Parcel-Order", "accepted")],
                                                 body: .init(kind: .text, text: #"{"ok":true,"received":{"quantity":12}}"#,
                                                             truncated: false, mime: "application/json")),
                                 isLocallySent: true, replayOf: original.id, appScope: original.appScope, domainScope: original.domainScope)
        let arguments = PreviewFlags.launch
        if arguments.contains("--compare-identical") {
            replay.status = original.status
            replay.statusReason = original.statusReason
            replay.response = original.response
        } else if arguments.contains("--compare-unavailable") {
            replay.response.body = .init(kind: .text, text: #"{"ok":"#, truncated: true, mime: "application/json")
        }
        file.flows.append(replay)
        if !arguments.contains("--select") {
            file.selectedID = replay.id
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Parcel-\(UUID().uuidString).mitten")
        try file.write(to: url)
        return url
    }

    static func events(for index: Int, withLargeBody: Bool = false, flowID: String? = nil, allApps: Bool = false,
                       headerFixture: Bool = false, session: String = session) -> [EventFrame] {
        let paths = [
            "api.parcel.test/v1/projects", "localhost:8787/health", "localhost:8787/v1/orders",
            "api.parcel.test/v1/projects/42/activity", "api.parcel.test/v1/projects/42",
            "api.parcel.test/v1/warehouses?region=eu", "api.parcel.test/v1/session",
            "api.parcel.test/v1/shipments/3b456/labels", "localhost:8787/health",
            "localhost:8787/slow", "api.parcel.test/v1/inventory?warehouse=bristol",
            "localhost:8787/v1/webhooks/parcel", "api.parcel.test/v1/shipments?limit=25",
            "api.parcel.test/v1/projects/42/members", "api.parcel.test/v1/notifications",
            "api.parcel.test/v1/shipments/130/estimate", "localhost:8787/v1/warehouses/9",
            "api.parcel.test/v1/projects?cursor=eyJwYWdlIjoyfQ%3D%3D",
            "localhost:8787/v1/fulfilment", "api.parcel.test/v1/exports/14",
        ]
        let item = index % paths.count
        let order = item == 2
        let scheme = paths[item].hasPrefix("localhost") ? "http" : "https"
        let path = paths[item] + (index >= paths.count ? (paths[item].contains("?") ? "&" : "?") + "page=\(index / paths.count + 1)" : "")
        let method = order || [7, 11, 15].contains(item) ? "POST" : (item == 6 ? "DELETE" : "GET")
        let id = flowID ?? (index == 2 ? "order-17" : "parcel-\(index)")
        let started = 1_000 + Double(index)
        let jsonHeaders = [Header("Content-Type", "application/json")]
        var start = FlowEvent(sessionID: session, type: .request, flowID: id, method: method,
                              url: "\(scheme)://\(path)", started: started,
                              request: MessageSnapshot(headers: order ? jsonHeaders : []))
        if headerFixture {
            switch item {
            case 2:
                start.request?.headers?.append(contentsOf: [Header("X-Request-ID", ""), Header("x-request-id", " req-order, parcel")])
            case 8: start.request?.headers = nil
            case 9: start.request?.headers?.append(Header("X-REQUEST-ID", "req-slow-\(index)"))
            case 11:
                start.request?.headers?.append(Header("X-Request-ID", "req\twebhook-" + String(repeating: "📦", count: 270)))
                start.request?.headersTruncated = true
            case 16:
                start.request?.headersTruncated = true
            default: break
            }
        }
        start.origin = .init(pid: index % 3 == 0 ? 8788 : 8787, path: parcelPath)
        if allApps && !order {
            let sources = ["/System/Applications/Mail.app/Contents/MacOS/Mail", "/usr/bin/curl",
                           "/System/Applications/Calendar.app/Contents/MacOS/Calendar"]
            let source = index % 6
            if source < sources.count {
                start.origin = .init(pid: Int32(6_100 + source), path: sources[source])
            }
        }
        start.request?.body = order ? .init(kind: .text, text: request, mime: "application/json", byteCount: request.utf8.count, replayUTF8: true) : .init(kind: .empty, byteCount: 0)
        if !withLargeBody && (item == 3 || item == 9) { return [.event(start)] }
        let durations = [42, 3, 18, 0, 29, 62, 14, 104, 5, 0, 148, 25, 31, 17, 67, 120, 13, 50, 77, 41]
        let ended = started + Double(durations[item]) / 1000
        if item == 11 {
            return [.event(start), .event(.init(sessionID: session, type: .error, flowID: id,
                                               ended: ended, reason: "Connection refused"))]
        }
        let status = [2: 422, 4: 304, 6: 204, 7: 201, 10: 503, 18: 202][item] ?? 200
        let reason = [422: "Unprocessable Content", 304: "Not Modified", 204: "No Content",
                      201: "Created", 503: "Service Unavailable", 202: "Accepted"][status] ?? "OK"
        let preview: BodyPreview = if status == 204 || status == 304 {
            .init(kind: .empty)
        } else if withLargeBody {
            .init(kind: .text, text: String(repeating: "a", count: BodyPreview.limit), truncated: true, mime: "text/plain")
        } else {
            {
                let text = order ? response : #"{"status":"ok"}"#
                return .init(kind: .text, text: text, mime: "application/json", byteCount: text.utf8.count, replayUTF8: true)
            }()
        }
        var end = FlowEvent(sessionID: session, type: .response, flowID: id, ended: ended,
                            status: status, statusReason: reason, response: .init(headers: jsonHeaders, body: preview))
        if headerFixture && (order || item == 9) {
            end.response?.headers?.append(Header("x-request-id", "rsp-\(order ? "order" : "slow")-\(index)"))
        }
        return [.event(start), .event(end)]
    }

    static var headerFixtureCompletion: EventFrame {
        headerFixtureCompletion(in: session)
    }

    static func headerFixtureCompletion(in session: String) -> EventFrame {
        .event(.init(sessionID: session, type: .response, flowID: "parcel-9", ended: 1_010, status: 200,
                     response: .init(headers: [Header("Content-Type", "application/json"), Header("x-request-id", "rsp-slow-initial")],
                                     body: .init(kind: .empty, byteCount: 0))))
    }

    /// Replaces only the retained response fields. The visible row's status, end time and sizes stay fixed.
    static var headerFixtureReplacement: EventFrame {
        headerFixtureReplacement(in: session)
    }

    static func headerFixtureReplacement(in session: String) -> EventFrame {
        .event(.init(sessionID: session, type: .response, flowID: "parcel-9", ended: 1_010, status: 200,
                     response: .init(headers: [Header("Content-Type", "application/problem+json"), Header("X-Request-ID", "rsp-slow-updated")])))
    }
}

#endif
