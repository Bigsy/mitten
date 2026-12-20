import Darwin
import Foundation
import SystemExtensions
import XCTest
@testable import Mitten

/// Capture everything, slice (a): tunnel rows, identity in All Apps rows, saved captures readable by the
/// version 1 reader, HAR without tunnels, the policy files and setPolicy, the launcher's All Apps checks,
/// activation error categories and the heartbeat.
@MainActor
final class CaptureEverythingTests: LiveCaptureTestCase {
    private let session = "all-apps"

    private func event(_ json: String) -> EventFrame {
        let data = Data((json.replacingOccurrences(of: "SESSION", with: session)).utf8)
        guard let event = try? JSONDecoder().decode(FlowEvent.self, from: data), event.isValid else { return .invalid }
        return .event(event)
    }

    private func tunnel(_ id: String, _ state: String, sent: Int = 0, received: Int = 0, ended: Double? = nil, extra: String = "") -> EventFrame {
        event(#"{"v":1,"type":"tunnel","sessionID":"SESSION","flowID":"\#(id)","state":"\#(state)","protocol":"tls","key":"origin.example","port":8443,"sni":"origin.example","alpn":["h2"],"started":100,"sent":\#(sent),"received":\#(received)"# + (ended.map { #","ended":\#($0)"# } ?? "") + #","origin":{"pid":42,"pidVersion":7,"path":"/usr/bin/curl"},"destination":"192.0.2.1:8443","upstream":{"local":"10.0.0.2:50000","remote":"192.0.2.1:8443"}\#(extra)}"#)
    }

    private func liveStore(rowLimit: Int = 5_000) -> FlowStore {
        let store = FlowStore(rowLimit: rowLimit)
        store.begin(session)
        return store
    }

    func testAppsViewKeepsDefaultSavedScopeAndFiltersByAppAndDomain() throws {
        let store = liveStore()
        store.apply([
            tunnel("connection", "open", sent: 64, received: 256),
            event(#"{"v":1,"type":"request","sessionID":"SESSION","flowID":"parcel","method":"POST","url":"http://origin.example:8080/orders","started":101,"origin":{"pid":9,"path":"/usr/bin/swift"}}"#),
        ], from: session)
        XCTAssertEqual(store.scope, .all)
        XCTAssertEqual(store.scope.displayTitle, "Apps")
        XCTAssertEqual(store.snapshot().scope.title, "All Traffic")
        XCTAssertEqual(store.appEntries.map(\.scope.title), ["curl", "swift"])
        XCTAssertEqual(store.appEntries.map(\.count), [1, 1])
        XCTAssertEqual(store.domainEntries.map(\.count), [2])
        XCTAssertEqual(store.visibleRows.first?.size, "320 B")
        XCTAssertEqual(store.visibleRows.first?.sizeHelp, "Sent 64 B · Received 256 B")
        XCTAssertEqual(store.visibleRows.first?.openTunnelStarted, 100)
        store.setScope(try XCTUnwrap(store.appEntries.first?.scope))
        XCTAssertEqual(store.visibleRows.map(\.id), ["connection"])
        store.setScope(try XCTUnwrap(store.domainEntries.first?.scope))
        XCTAssertEqual(store.visibleRows.map(\.id), ["connection", "parcel"])
    }

    func testIdleTunnelIsReclassifiedInPlaceOrDiscardedWithoutEviction() throws {
        let store = liveStore()
        let idle = event(#"{"v":1,"type":"tunnel","sessionID":"SESSION","flowID":"idle","state":"open","protocol":"tcp","key":"192.0.2.5","port":443,"started":100}"#)
        store.apply([idle], from: session)
        store.selectedID = "idle"
        XCTAssertEqual(store.selected?.url, "tcp://192.0.2.5:443")
        let classified = tunnel("idle", "classified")
        store.apply([classified], from: session)
        XCTAssertEqual(store.retainedCount, 1)
        XCTAssertEqual(store.selected?.url, "https://origin.example:8443")
        XCTAssertEqual(store.selected?.method, "TLS")
        XCTAssertEqual(store.domainEntries.first?.scope.key, "origin.example")

        let waitingForRequest = event(#"{"v":1,"type":"tunnel","sessionID":"SESSION","flowID":"request-wait","state":"open","protocol":"tcp","key":"192.0.2.9","port":443,"started":101}"#)
        store.apply([waitingForRequest], from: session)
        store.selectedID = "request-wait"
        store.apply([tunnel("request-wait", "discard"), tunnel("request-wait", "classified")], from: session)
        XCTAssertEqual(store.retainedCount, 1)
        XCTAssertNil(store.selectedID)
        XCTAssertNil(store.flows["request-wait"])
        XCTAssertEqual(store.evicted, 0)
        XCTAssertEqual(store.domainEntries.map(\.scope.key), ["origin.example"])
    }

    func testTunnelEndpointsAndALPNCountAgainstSavedMetadataBudget() throws {
        let text = String(repeating: "r", count: 64 * 1024)
        let endpoint = String(repeating: "a", count: 1024)
        let alpn = Array(repeating: String(repeating: "p", count: 256), count: 16)
        let tunnel = FlowTunnel(key: "fixture.test", alpn: alpn, destination: endpoint,
                                upstreamLocal: endpoint, upstreamRemote: endpoint)
        var file = liveStore().snapshot()
        file.flows = (0..<2_000).map { TrafficFlow(id: String($0), statusReason: text, tunnel: tunnel) }
        XCTAssertThrowsError(try file.validate())
        file.flows = file.flows.map { flow in
            var flow = flow
            flow.tunnel = FlowTunnel(key: "fixture.test")
            return flow
        }
        XCTAssertNoThrow(try file.validate())
    }

    func testOnlyOpenCreatesATunnelRowAndUpdatesApplyToRetainedRows() throws {
        let store = liveStore()
        // An update or close for a connection the app never saw open is dropped: no row, no tombstone needed.
        store.apply([tunnel("ghost", "update", sent: 5), tunnel("ghost", "closed", ended: 101)], from: session)
        XCTAssertEqual(store.retainedCount, 0)
        store.apply([tunnel("t1", "open")], from: session)
        var flow = try XCTUnwrap(store.flows["t1"])
        XCTAssertEqual(flow.method, "TLS")
        XCTAssertEqual(flow.url, "https://origin.example:8443")
        XCTAssertEqual(flow.statusText, "Active")
        XCTAssertTrue(flow.isPending)
        XCTAssertEqual(flow.origin?.name, "curl")
        XCTAssertEqual(flow.origin?.appIdentity, "path:/usr/bin/curl")
        XCTAssertEqual(flow.origin?.path, "/usr/bin/curl")
        XCTAssertNil(flow.origin?.system)
        XCTAssertEqual(flow.appScope?.key, "path:/usr/bin/curl")
        XCTAssertEqual(flow.domainScope?.key, "origin.example")
        XCTAssertEqual(flow.tunnel?.destination, "192.0.2.1:8443")
        XCTAssertEqual(flow.tunnel?.upstreamRemote, "192.0.2.1:8443")
        XCTAssertEqual(store.visibleRows.first?.status, "Active")
        store.apply([tunnel("t1", "update", sent: 300, received: 9000)], from: session)
        flow = try XCTUnwrap(store.flows["t1"])
        XCTAssertEqual(flow.tunnel?.sent, 300)
        XCTAssertEqual(flow.tunnel?.received, 9000)
        store.apply([tunnel("t1", "closed", sent: 310, received: 9100, ended: 103)], from: session)
        flow = try XCTUnwrap(store.flows["t1"])
        XCTAssertEqual(flow.statusText, "Closed")
        XCTAssertEqual(flow.duration, "3,000 ms")
        XCTAssertFalse(flow.isPending)
        XCTAssertFalse(flow.isErrored)
        XCTAssertEqual(store.visibleRows.first?.status, "Closed")
        // A late update never reopens it, and counters never go backwards.
        store.apply([tunnel("t1", "update", sent: 1)], from: session)
        XCTAssertEqual(store.flows["t1"]?.tunnel?.state, "closed")
        XCTAssertEqual(store.flows["t1"]?.tunnel?.sent, 310)
        // An error carries its reason.
        store.apply([tunnel("t2", "open"), tunnel("t2", "error", ended: 104, extra: #","reason":"Connection reset by peer""#)], from: session)
        XCTAssertEqual(store.flows["t2"]?.statusText, "Error")
        XCTAssertEqual(store.flows["t2"]?.error, "Connection reset by peer")
        XCTAssertTrue(store.flows["t2"]?.isErrored == true)
    }

    func testAnEvictedTunnelNeverReappears() throws {
        let store = liveStore(rowLimit: 2)
        store.apply([tunnel("old", "open")], from: session)
        XCTAssertNotNil(store.flows["old"]?.tunnel)
        let frames = (0..<3).map { index in
            event(#"{"v":1,"type":"request","sessionID":"SESSION","flowID":"r\#(index)","method":"GET","url":"http://a.example/\#(index)","started":\#(200 + index),"origin":{"pid":9,"path":"/usr/bin/curl"}}"#)
        }
        store.apply(frames, from: session)
        XCTAssertNil(store.flows["old"])
        XCTAssertEqual(store.evicted, 2)
        store.apply([tunnel("old", "update", sent: 1), tunnel("old", "closed", ended: 500)], from: session)
        XCTAssertNil(store.flows["old"])
        XCTAssertEqual(store.retainedCount, store.rowLimit)
    }

    func testStopEndsOpenTunnelsAndSaveKeepsThemReadableByTheVersion1Reader() throws {
        let store = liveStore()
        store.apply([tunnel("open", "open", sent: 10, received: 20), tunnel("done", "open"),
                     tunnel("done", "closed", sent: 1, received: 2, ended: 105),
                     event(#"{"v":1,"type":"request","sessionID":"SESSION","flowID":"h1","method":"GET","url":"https://api.example/x","started":101,"origin":{"pid":42,"path":"/usr/bin/curl"}}"#)],
                    from: session)
        store.end()
        let open = try XCTUnwrap(store.flows["open"])
        XCTAssertEqual(open.statusText, "Ended")
        XCTAssertTrue(open.interrupted)
        XCTAssertFalse(open.isErrored)
        XCTAssertEqual(store.visibleRows.first { $0.id == "open" }?.status, "Ended")

        let file = store.snapshot()
        XCTAssertNil(file.target)
        XCTAssertEqual(file.title, "All Apps")
        XCTAssertEqual(file.scope, .all)
        let directory = try makeTemporaryDirectory()
        let url = directory.appending(path: "All Apps.mitten")
        try file.write(to: url)

        // Today's reader decodes and validates it, and shows the open tunnel as Interrupted.
        let legacy = try LegacyCaptureFileV1.read(from: url)
        XCTAssertNil(legacy.target)
        XCTAssertEqual(legacy.scope, .all)
        XCTAssertEqual(legacy.flows.map(\.id), file.flows.map(\.id))
        let legacyOpen = try XCTUnwrap(legacy.flows.first { $0.id == "open" })
        XCTAssertTrue(legacyOpen.interrupted && legacyOpen.status == nil)
        XCTAssertEqual(legacyOpen.method, "TLS")
        XCTAssertEqual(legacyOpen.url, "https://origin.example:8443")

        // The new reader restores the tunnels, their scopes and the title.
        let restored = FlowStore()
        try restored.restore(try CaptureFile.read(from: url), name: url.lastPathComponent)
        XCTAssertNil(restored.target)
        XCTAssertEqual(restored.captureTitle, "All Apps")
        XCTAssertEqual(restored.flows["open"]?.tunnel?.state, "open")
        XCTAssertEqual(restored.flows["open"]?.statusText, "Ended")
        XCTAssertEqual(restored.flows["done"]?.statusText, "Closed")
        XCTAssertEqual(restored.flows["done"]?.tunnel?.received, 2)
        XCTAssertEqual(restored.flows["open"]?.domainScope, store.flows["open"]?.domainScope)
        XCTAssertEqual(restored.flows["h1"]?.appScope?.key, "path:/usr/bin/curl")
    }

    func testAnOldCaptureIsReadByTheNewReader() throws {
        let label = LegacyTargetLabel(name: "Parcel", pid: 77, appIdentity: "bundle:com.example.Parcel")
        var flow = LegacyTrafficFlow(id: "f1", method: "GET", url: "https://parcel.test/v1", started: 1, ended: 2, status: 200)
        flow.origin = label
        flow.appScope = .app(label)
        let old = LegacyCaptureFileV1(target: label, flows: [flow], selectedID: "f1", filter: "", scope: .all, evicted: 0, released: 0)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mitten")
        defer { try? FileManager.default.removeItem(at: url) }
        try old.write(to: url)
        let file = try CaptureFile.read(from: url)
        XCTAssertEqual(file.capture.target?.name, "Parcel")
        XCTAssertNil(file.capture.title)
        XCTAssertNil(file.capture.flows.first?.tunnel)
        let store = FlowStore()
        try store.restore(file, name: "old.mitten")
        XCTAssertEqual(store.flows["f1"]?.statusText, "200")
    }

    func testExpandedIPv6SelectionInV1RestoresBothSpellingsAndSavesTheCanonicalScope() async throws {
        let expanded = "http://[2001:db8:0:0:0:0:0:1]/expanded"
        let compressed = "http://[2001:db8::1]/compressed"
        let legacyScope = try XCTUnwrap(LegacyTrafficScope.domain(expanded))
        XCTAssertNotEqual(legacyScope, LegacyTrafficScope.domain(compressed))
        let file = LegacyCaptureFileV1(target: nil, flows: [
            LegacyTrafficFlow(id: "expanded", method: "GET", url: expanded, status: 200),
            LegacyTrafficFlow(id: "compressed", method: "GET", url: compressed, status: 200),
            LegacyTrafficFlow(id: "other", method: "GET", url: "http://other.test/", status: 200),
        ], selectedID: "expanded", filter: "", scope: legacyScope, evicted: 0, released: 0)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mitten")
        defer { try? FileManager.default.removeItem(at: url) }
        try file.write(to: url)

        let capture = CaptureSession()
        try await capture.openCapture(from: url)
        let store = capture.store
        XCTAssertEqual(store.scope.key, "[2001:db8::1]")
        XCTAssertEqual(store.visibleRows.map(\.id), ["expanded", "compressed"])
        XCTAssertEqual(store.scopedCount, 2)
        XCTAssertEqual(store.domainEntries.first { $0.scope == store.scope }?.count, 2)
        XCTAssertEqual(store.selected?.id, "expanded")

        try await capture.saveCapture(to: url, includingBodies: false)
        let saved = try LegacyCaptureFileV1.read(from: url)
        XCTAssertEqual(saved.scope, LegacyTrafficScope(kind: .domain, key: "[2001:db8::1]", title: "[2001:db8::1]"))
        XCTAssertEqual(saved.selectedID, "expanded")
        try await capture.openCapture(from: url)
        let reopened = capture.store
        XCTAssertEqual(reopened.scope.key, "[2001:db8::1]")
        XCTAssertEqual(reopened.visibleRows.map(\.id), ["expanded", "compressed"])
        XCTAssertEqual(reopened.selected?.id, saved.selectedID)
    }

    func testV1DomainSelectionKeepsItsRowsThroughSaveAndReopen() async throws {
        let cases = [
            ("https://[2001:db8:0:0:0:0:0:1]/one", "https://[2001:db8:0:0:0:0:0:1]/two", "[2001:db8::1]"),
            ("https://bücher.example/one", "https://xn--bcher-kva.example/two", "xn--bcher-kva.example"),
        ]
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mitten")
        defer { try? FileManager.default.removeItem(at: url) }
        for (first, second, canonical) in cases {
            let capture = CaptureSession()
            let store = capture.store
            store.begin(session)
            store.apply([("one", first), ("two", second), ("other", "https://other.test/")].map { id, address in
                .event(FlowEvent(sessionID: session, type: .request, flowID: id, url: address, started: 1))
            }, from: session)
            store.setScope(try XCTUnwrap(TrafficScope.domain(first)))
            store.selectedID = "two"
            XCTAssertEqual(store.scope.key, canonical)
            XCTAssertEqual(store.visibleRows.map(\.id), ["one", "two"])
            XCTAssertEqual(store.scopedCount, 2)

            try await capture.saveCapture(to: url, includingBodies: false)
            let saved = try LegacyCaptureFileV1.read(from: url)
            XCTAssertEqual(saved.scope.key, canonical)
            XCTAssertEqual(saved.selectedID, "two")
            try await capture.openCapture(from: url)
            let reopened = capture.store
            XCTAssertEqual(reopened.scope.key, canonical)
            XCTAssertEqual(reopened.visibleRows.map(\.id), ["one", "two"])
            XCTAssertEqual(reopened.selected?.id, "two")
            XCTAssertEqual(reopened.domainEntries.first { $0.scope.key == canonical }?.count, 2)
        }
    }

    func testCaptureFileRefusesInvalidTunnelFields() throws {
        let store = liveStore()
        store.apply([tunnel("t", "open")], from: session)
        var file = store.snapshot()
        XCTAssertNoThrow(try file.validate())
        file.flows[0].tunnel?.state = "half-open"
        XCTAssertThrowsError(try file.validate())
        file.flows[0].tunnel?.state = "closed"
        file.flows[0].tunnel?.sent = -1
        XCTAssertThrowsError(try file.validate())
        file.flows[0].tunnel?.sent = 0
        file.title = String(repeating: "x", count: 5000)
        XCTAssertThrowsError(try file.validate())
    }

    func testHARLeavesTunnelsOutAndNamesTheApp() throws {
        let store = liveStore()
        store.apply([tunnel("t", "open"),
                     event(#"{"v":1,"type":"request","sessionID":"SESSION","flowID":"h","method":"GET","url":"https://api.example/x","started":101,"origin":{"pid":42,"path":"/usr/bin/curl"}}"#),
                     event(#"{"v":1,"type":"response","sessionID":"SESSION","flowID":"h","method":"GET","url":"https://api.example/x","started":101,"ended":102,"status":200,"response":{"headers":[],"body":{"kind":"empty","byteCount":0}}}"#)],
                    from: session)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".har")
        defer { try? FileManager.default.removeItem(at: url) }
        try HARExport(flows: store.order.compactMap { store.flows[$0] }).write(to: url)
        let har = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let entries = try XCTUnwrap((har["log"] as? [String: Any])?["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual((entries[0]["_mitten"] as? [String: Any])?["app"] as? String, "curl")
    }

    func testPolicyDocumentRoutingAndLimits() throws {
        var policy = CapturePolicyDocument(revision: 3, apps: [
            PolicyGrant(app: "bundle:com.example.App", roots: ["/Applications/Example.app"], binding: "ABCDE12345"),
            PolicyGrant(app: "path:/opt/homebrew/bin/node", executable: "/opt/homebrew/bin/node", binding: "unsigned"),
        ], httpsApps: ["bundle:com.example.App"], httpsDomains: ["api.example.com"])
        XCTAssertNoThrow(try policy.validate())
        let routing = try XCTUnwrap(JSONSerialization.jsonObject(with: policy.routing()) as? [String: Any])
        XCTAssertEqual(Set(routing.keys), ["v", "revision", "system", "grants"])
        XCTAssertEqual((routing["grants"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual(((routing["grants"] as? [[String: Any]])?.first?.keys).map(Set.init), ["app", "roots", "binding"])
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: policy.encoded()) as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), ["revision", "apps", "httpsApps", "httpsDomains", "system", "paused"])
        policy.httpsDomains = ["API.example.com"]
        XCTAssertThrowsError(try policy.validate())
        policy.httpsDomains = []
        policy.httpsApps = ["bundle:com.unknown.App"]
        XCTAssertThrowsError(try policy.validate())
        policy.httpsApps = []
        policy.apps[0] = PolicyGrant(app: "bundle:com.example.App", roots: ["/Applications/Example.app"], binding: "team")
        XCTAssertThrowsError(try policy.validate())
        let roots = (0..<5).map { "/Applications/A very long application folder name \($0).app" }
        let many = (0..<250).map { PolicyGrant(app: "bundle:com.example.app\($0)", roots: roots, binding: "unsigned") }
        XCTAssertThrowsError(try CapturePolicyDocument(revision: 1, apps: many, httpsApps: many.map(\.app)).validate())
        XCTAssertNoThrow(try CapturePolicyDocument(revision: 1, apps: many).validate())
    }

    func testPolicyFilesArePrivateAndTheDigestBindsTheRouting() throws {
        let directory = try makeTemporaryDirectory()
        let policy = CapturePolicyDocument(revision: 1, apps: [PolicyGrant(app: "path:/usr/bin/curl", executable: "/usr/bin/curl", binding: "unsigned")],
                                           httpsApps: ["path:/usr/bin/curl"])
        let files = try CaptureSession.writePolicyFiles(policy, in: directory)
        for path in [files.policy, files.routing] {
            let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
            XCTAssertEqual(mode & 0o777, 0o600, path)
        }
        XCTAssertEqual(EmbeddedRedirector.routing(path: files.routing, digest: files.digest).map { Data($0.utf8) }, try policy.routing())
        XCTAssertNil(EmbeddedRedirector.routing(path: files.routing, digest: String(repeating: "0", count: 64)))
        // A second run never reuses an existing file.
        XCTAssertThrowsError(try CaptureSession.writePolicyFiles(policy, in: directory))
        let decoded = try JSONDecoder().decode(CapturePolicyDocument.self, from: Data(contentsOf: URL(fileURLWithPath: files.policy)))
        XCTAssertEqual(decoded, policy)
    }

    func testTheLauncherAcceptsAllAppsOnlyWithTheRoutingFileAndDigest() {
        let arguments = ["/Applications/Mitten.app/Contents/MacOS/Mitten", "--mitten-extension", "/tmp/mitmproxy-99"]
        let all = ["MITTEN_RULES_SOCKET": "/private/tmp/mitten.x/rules", "MITTEN_SESSION_ID": "session",
                   "MITTEN_CAPTURE_SCOPE": "all", "MITTEN_ROUTING_FILE": "/private/tmp/mitten.x/routing.json",
                   "MITTEN_ROUTING_DIGEST": String(repeating: "a", count: 64)]
        XCTAssertTrue(EmbeddedRedirector.validInvocation(arguments: arguments, environment: all, engine: 99))
        for (key, value) in [("MITTEN_ROUTING_FILE", nil), ("MITTEN_ROUTING_DIGEST", "short"), ("MITTEN_MEMBERS", "12:3"),
                             ("MITTEN_CAPTURE_SCOPE", "everything")] as [(String, String?)] {
            var environment = all
            environment[key] = value
            XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: arguments, environment: environment, engine: 99), key)
        }
        // The retired PID scope is refused, whether named or left as the old default.
        var pids = ["MITTEN_RULES_SOCKET": "/private/tmp/rules.sock", "MITTEN_MEMBERS": "123:4", "MITTEN_SESSION_ID": "session"]
        XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: arguments, environment: pids, engine: 99))
        pids["MITTEN_CAPTURE_SCOPE"] = "pids"
        XCTAssertFalse(EmbeddedRedirector.validInvocation(arguments: arguments, environment: pids, engine: 99))
        XCTAssertTrue(CaptureAuthorization.policyKeys.isSuperset(of: ["MITTEN_CAPTURE_SCOPE", "MITTEN_ROUTING_DIGEST"]))
        XCTAssertFalse(CaptureAuthorization.policyKeys.contains("MITTEN_ROUTING_FILE"))
    }

    func testScopedStartupPolicyFilesAndLegacyOption() throws {
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: vectorURL("scoped-localhost-policy.json"))) as? [String: NSDictionary])
        var policy = CapturePolicyDocument(revision: 1, system: true, development: true)
        CaptureSession.PolicyIntent.grantLocalhost(Self.parcel, 31005).apply(to: &policy)
        try policy.validate()
        let directory = try makeTemporaryDirectory()
        let files = try CaptureSession.writePolicyFiles(policy, in: directory)
        let engine = try Data(contentsOf: URL(fileURLWithPath: files.policy))
        XCTAssertEqual(try JSONDecoder().decode(CapturePolicyDocument.self, from: engine), policy)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: engine) as? NSDictionary, fixture["policy"])
        let routing = try XCTUnwrap(EmbeddedRedirector.routing(path: files.routing, digest: files.digest))
        let options = try EmbeddedRedirector.routingOptions(routing)
        for (option, vector) in [("mittenRouting", "legacy"), ("mittenScopedRouting", "routing")] {
            let value = try XCTUnwrap(options[option] as? String)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(value.utf8)) as? NSDictionary, fixture[vector])
        }
        XCTAssertThrowsError(try EmbeddedRedirector.routingOptions(String(routing.dropLast())))
        try Data((routing + " ").utf8).write(to: URL(fileURLWithPath: files.routing))
        XCTAssertNil(EmbeddedRedirector.routing(path: files.routing, digest: files.digest))
    }

    func testLocalhostMockScopeSurvivesEditingAndOnlyItsOwnRevocationRetiresIt() async throws {
        var policy = Self.developmentPolicy()
        CaptureSession.PolicyIntent.grantLocalhost(Self.parcel, 31005, https: true).apply(to: &policy)
        let capture = CaptureSession(savedRuleStore: temporaryRuleStore())
        let socket = try EventSocket()
        let id = capture.startForTesting(.allApps(policy: policy), socket: socket, bodies: nil)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path, receiveTimeout: 12)
        engine.send(WireLine.ready(id, #","scopedLocalhost":true"#))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }

        let local = SavedRule(app: Self.parcel.app, localhostPort: 31005,
                              match: .pattern(scheme: .http, host: "localhost", port: 31005, path: "/new*"),
                              action: .mock(reply: .init(status: 503, headers: [], body: "")))
        var edited = try SavedMockDraft(rule: local, appTitle: "Parcel")
        edited.target.host = "127.0.0.1"
        edited.enabled = true
        let enabled = try edited.savedRule()
        XCTAssertEqual(enabled.localhostPort, 31005)
        XCTAssertTrue(enabled.cachedAddresses.isEmpty)
        try await capture.saveRule(enabled)
        let published = await engine.command()
        let rules = try XCTUnwrap(published?["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["localhostPort"] as? Int, 31005)
        engine.answer(try XCTUnwrap(published), session: id)
        await eventually(timeout: .seconds(2)) { capture.activeRules.first?.id == local.id }

        for intent: CaptureSession.PolicyIntent in [.revokeDevelopmentApp(Self.parcel.app), .suspendDevelopmentHTTPS] {
            let change = Task { await capture.applyPolicy(intent) }
            let command = await engine.command()
            engine.answer(try XCTUnwrap(command), session: id)
            guard case .installed = await change.value else { return XCTFail("Expected a confirmed policy change") }
            XCTAssertEqual(capture.activeRules.first?.id, local.id)
            XCTAssertEqual(capture.savedRules.first?.enabled, true)
        }

        let revoke = Task { await capture.applyPolicy(.revokeLocalhost(Self.parcel.app)) }
        let revocation = await engine.command()
        engine.answer(try XCTUnwrap(revocation), session: id)
        _ = await revoke.value
        XCTAssertTrue(capture.activeRules.isEmpty)
        XCTAssertEqual(capture.savedRules.first?.enabled, false)
    }

    func testActivationFailuresKeepTheirCategory() {
        func failure(_ code: OSSystemExtensionError.Code) -> Error { NSError(domain: OSSystemExtensionErrorDomain, code: code.rawValue) }
        XCTAssertEqual(SystemExtensionInstaller.category(failure(.forbiddenBySystemPolicy)), .policyBlocked)
        for code in [OSSystemExtensionError.Code.codeSignatureInvalid, .validationFailed, .missingEntitlement,
                     .unsupportedParentBundleLocation, .extensionNotFound] {
            XCTAssertEqual(SystemExtensionInstaller.category(failure(code)), .damaged)
        }
        for code in [OSSystemExtensionError.Code.requestCanceled, .requestSuperseded, .unknown, .authorizationRequired] {
            XCTAssertEqual(SystemExtensionInstaller.category(failure(code)), .indeterminate)
        }
        let messages = EngineMessages()
        messages.append(Data("MITTEN_EXTENSION_DAMAGED 8\n".utf8), stream: 1)
        XCTAssertEqual(messages.latest, .extensionDamaged(8))
        messages.append(Data("MITTEN_EXTENSION_FAILED 11\n".utf8), stream: 1)
        XCTAssertEqual(messages.latest, .activationFailed(11))
    }

    func testDomainScopesKeepALabels() throws {
        XCTAssertEqual(TrafficScope.domain("https://xn--bcher-kva.example:8443")?.key, "xn--bcher-kva.example")
        XCTAssertEqual(TrafficScope.domain("https://bücher.example/")?.key, "xn--bcher-kva.example")
        XCTAssertEqual(TrafficScope.domain("https://[2001:DB8::1]:8443/")?.key, "[2001:db8::1]")
        let store = liveStore()
        store.apply([event(#"{"v":1,"type":"tunnel","sessionID":"SESSION","flowID":"idn","state":"open","protocol":"tls","key":"xn--bcher-kva.example","port":8443,"started":1,"origin":{"pid":4,"path":"/usr/bin/curl"}}"#)], from: session)
        XCTAssertEqual(store.flows["idn"]?.domainScope?.key, "xn--bcher-kva.example")
        let restored = FlowStore()
        try restored.restore(store.snapshot(), name: "idn.mitten")
        XCTAssertEqual(restored.flows["idn"]?.domainScope?.key, "xn--bcher-kva.example")
        XCTAssertNoThrow(try CapturePolicyDocument(revision: 1, httpsDomains: [try XCTUnwrap(store.flows["idn"]?.domainScope?.key)]).validate())
    }

    func testAReplacedBundleIsLabelledAsItself() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "Example.app")
        try FileManager.default.createDirectory(at: root.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        func plist(_ id: String) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id, "CFBundleName": id], format: .xml, options: 0)
            let replacement = root.appending(path: "Contents/Info.plist.new")
            try data.write(to: replacement)
            XCTAssertEqual(rename(replacement.path, root.appending(path: "Contents/Info.plist").path), 0)
        }
        let executable = root.appending(path: "Contents/MacOS/Example").path
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "path:" + executable)
        try plist("com.example.First")
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "bundle:com.example.First")
        try plist("com.example.Second")
        XCTAssertEqual(AppIdentity.resolve(path: executable).identity, "bundle:com.example.Second")
    }

    func testAnOpenTunnelRowIsNotAPendingRequest() throws {
        let store = liveStore()
        store.apply([tunnel("t", "open")], from: session)
        let row = try XCTUnwrap(store.visibleRows.first)
        XCTAssertFalse(row.pending)
        XCTAssertEqual(row.status, "Active")
        XCTAssertFalse(row.accessibilityName.contains("Pending"))
        XCTAssertTrue(store.flows["t"]?.isPending == true)
    }

    func testTunnelDurationsOutsideTheRepresentableRangeShowAPlaceholder() {
        XCTAssertEqual(TunnelInspector.duration(started: -1.7e308, ended: 1.7e308), "—")
        XCTAssertEqual(TunnelInspector.duration(started: 0, ended: 1e300), "—")
        XCTAssertEqual(TunnelInspector.duration(started: 5, ended: 1), "—")
        XCTAssertNotEqual(TunnelInspector.duration(started: 0, ended: 65), "—")
    }

    func testAnUnsignedPIDVersionDecodes() throws {
        let frame = event(#"{"v":1,"type":"request","sessionID":"SESSION","flowID":"p","method":"GET","url":"http://a.example/","started":1,"origin":{"pid":9,"pidVersion":4294967295,"path":"/usr/bin/curl"}}"#)
        guard case .event(let decoded) = frame else { return XCTFail("rejected") }
        XCTAssertEqual(decoded.origin?.pidVersion, 4294967295)
    }

    func testHARNeverOffersATunnel() {
        let store = liveStore()
        store.apply([tunnel("t", "open"), event(#"{"v":1,"type":"request","sessionID":"SESSION","flowID":"h","method":"GET","url":"https://api.example/x","started":101,"origin":{"pid":42,"path":"/usr/bin/curl"}}"#)], from: session)
        store.selectedID = "t"
        XCTAssertTrue(HARScope.selection.snapshot(in: store).isEmpty)
        XCTAssertEqual(HARScope.filtered.snapshot(in: store).map(\.id), ["h"])
    }
}
