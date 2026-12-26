import Darwin
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class WatchedPortsTests: LiveCaptureTestCase {
    private typealias Intent = CaptureSession.PolicyIntent

    private func watching(_ ports: [UInt16]) -> CapturePolicyDocument {
        CapturePolicyDocument(revision: 1, development: true, watchedPorts: ports)
    }

    private func object(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    // MARK: Policy

    func testSharedVectorsForPolicyRoutingAndOlderExtensions() throws {
        let cases = try XCTUnwrap(vectors("watched-ports-policy.json")["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 3)
        for vector in cases {
            let name = try XCTUnwrap(vector["name"] as? String)
            let expected = try XCTUnwrap(vector["policy"] as? NSDictionary)
            let policy = try JSONDecoder().decode(CapturePolicyDocument.self, from: JSONSerialization.data(withJSONObject: expected))
            XCTAssertNoThrow(try policy.validate(), name)
            XCTAssertEqual(try object(policy.encoded()), expected, name)
            let routing = try policy.routing()
            XCTAssertEqual(try object(routing), vector["routing"] as? NSDictionary, name)

            var options = try EmbeddedRedirector.routingOptions(String(decoding: routing, as: UTF8.self))
            XCTAssertEqual(options.removeValue(forKey: "mittenWatchedRouting") as? String, String(decoding: routing, as: UTF8.self), name)
            let legacy = try XCTUnwrap(vector["legacy"] as? [String: NSDictionary])
            XCTAssertEqual(try options.mapValues { try object(Data(XCTUnwrap($0 as? String).utf8)) }, legacy, name)
        }
        XCTAssertThrowsError(try EmbeddedRedirector.routingOptions(
            #"{"v":4,"revision":1,"system":false,"grants":[],"watchedPorts":[3000]}"#), "a v4 document needs every field")
    }

    func testPortsStaySortedUniqueAndWithinTheLimit() throws {
        var policy = CapturePolicyDocument(revision: 1, development: true)
        for port: UInt16 in [5173, 3000, 5173] { Intent.watchPort(port).apply(to: &policy) }
        XCTAssertEqual(policy.watchedPorts, [3000, 5173])
        XCTAssertNoThrow(try policy.validate())
        policy.suspendHTTPS()
        XCTAssertEqual(policy.watchedPorts, [3000, 5173], "plain HTTP does not depend on the capture CA")
        for port: UInt16 in [3000, 9999, 5173] { Intent.stopWatchingPort(port).apply(to: &policy) }
        XCTAssertNil(policy.watchedPorts)

        let limit = CapturePolicyDocument.watchedPortLimit
        XCTAssertNoThrow(try watching((1...limit).map(UInt16.init)).validate())
        for ports in [[], [0], [3000, 3000], [5173, 3000], (1...(limit + 1)).map(UInt16.init)] as [[UInt16]] {
            XCTAssertThrowsError(try watching(ports).validate(), "\(ports)")
        }
        XCTAssertThrowsError(try CapturePolicyDocument(revision: 1, watchedPorts: [3000]).validate(), "outside a development policy")
    }

    func testSavedPortsSeedTheNextCaptureAndDamagedOnesAreDropped() throws {
        let defaults = scratchDefaults()
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        XCTAssertNil(saved.policy().watchedPorts)
        saved.watchedPorts = [3000, 5173]
        try saved.save(to: defaults)
        XCTAssertEqual(try CaptureSession.initialPolicy(defaults: defaults).watchedPorts, [3000, 5173])

        for (stored, expected) in [([5173, 0, 3000, 3000], [3000, 5173]), ([0], nil), (Array(1...33), nil)] as [([UInt16], [UInt16]?)] {
            let data = try JSONSerialization.data(withJSONObject: ["apps": [], "watchedPorts": stored])
            defaults.set(data, forKey: DevelopmentHTTPSGrants.key)
            XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).watchedPorts, expected, "\(stored)")
        }
    }

    // MARK: Session

    func testAPortIsSavedOnlyOnceTheEngineConfirmsIt() async throws {
        let defaults = scratchDefaults()
        let (capture, engine, id, socket) = try await liveAllApps(policy: CapturePolicyDocument(revision: 1, development: true),
            ruleStore: nil, defaults: defaults, watchedPorts: true)
        defer { capture.stop(); _ = socket }
        XCTAssertTrue(capture.canOfferWatch(3000))

        let refused = Task { try await capture.watchPort(3000) }
        let first = await engine.command()
        engine.answer(try XCTUnwrap(first), session: id, error: "watchedPortsUnsupported")
        do { try await refused.value; XCTFail("The engine refused the port") } catch {}
        XCTAssertEqual(capture.savedWatchedPorts, [])
        XCTAssertFalse(capture.isWatching(3000))

        let watch = Task { try await capture.watchPort(3000) }
        let second = await engine.command()
        XCTAssertEqual(second?["type"] as? String, "setPolicy")
        XCTAssertEqual(second?["watchedPorts"] as? [Int], [3000])
        XCTAssertEqual(capture.savedWatchedPorts, [], "saved before the engine answered")
        engine.answer(try XCTUnwrap(second), session: id)
        try await watch.value
        XCTAssertEqual(capture.savedWatchedPorts, [3000])
        XCTAssertTrue(capture.isWatching(3000))
        XCTAssertFalse(capture.canOfferWatch(3000))
        XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).watchedPorts, [3000])

        let stop = Task { try await capture.stopWatching(3000) }
        let third = await engine.command()
        XCTAssertNil(third?["watchedPorts"])
        XCTAssertEqual(capture.savedWatchedPorts, [], "a withdrawal is saved first")
        engine.answer(try XCTUnwrap(third), session: id)
        try await stop.value
        XCTAssertFalse(capture.isWatching(3000))
        XCTAssertNil(DevelopmentHTTPSGrants(defaults: defaults).watchedPorts)
    }

    func testAnOlderExtensionCapturesWithoutTheSavedPortsAndSaysSo() async throws {
        let defaults = scratchDefaults()
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        saved.watchedPorts = [3000]
        try saved.save(to: defaults)
        let (capture, _, _, socket) = try await liveAllApps(policy: watching([3000]), ruleStore: nil, defaults: defaults,
                                                            scopedLocalhost: true)
        defer { capture.stop(); _ = socket }
        XCTAssertFalse(capture.supportsWatchedPorts)
        XCTAssertFalse(capture.isWatching(3000))
        XCTAssertFalse(capture.canOfferWatch(5173))
        XCTAssertEqual(capture.policyError, CaptureSession.watchedPortsUnsupported)
        XCTAssertEqual(capture.savedWatchedPorts, [3000], "the choice waits for the update")
        do { try await capture.watchPort(5173); XCTFail("Accepted a port the extension cannot route") }
        catch { XCTAssertEqual(error.localizedDescription, CaptureSession.watchedPortsUnsupported) }
        XCTAssertEqual(capture.savedWatchedPorts, [3000])
    }

    func testPortsCanBeChosenBeforeCaptureStarts() async throws {
        let defaults = scratchDefaults()
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        try await capture.watchPort(5173)
        try await capture.watchPort(3000)
        XCTAssertEqual(capture.savedWatchedPorts, [3000, 5173])
        XCTAssertFalse(capture.isWatching(3000))
        XCTAssertEqual(try CaptureSession.initialPolicy(defaults: defaults).watchedPorts, [3000, 5173])
        do { try await capture.watchPort(0); XCTFail("Port 0") } catch {}
        try await capture.stopWatching(5173)
        XCTAssertEqual(CaptureSession(defaults: defaults, savedRuleStore: nil).savedWatchedPorts, [3000])

        for port in 1..<CapturePolicyDocument.watchedPortLimit { try await capture.watchPort(UInt16(port)) }
        do { try await capture.watchPort(9000); XCTFail("Past the limit") } catch {}
        XCTAssertEqual(capture.savedWatchedPorts.count, CapturePolicyDocument.watchedPortLimit)
    }

    func testTheProxyListenerAndAWatchedPortNeverShareANumber() async throws {
        let (capture, engine, id, socket) = try await liveAllApps(policy: CapturePolicyDocument(revision: 1, development: true),
            ruleStore: nil, defaults: scratchDefaults(), watchedPorts: true)
        defer { capture.stop(); _ = socket }
        let watch = Task { try await capture.watchPort(19234) }
        let command = await engine.command()
        engine.answer(try XCTUnwrap(command), session: id)
        try await watch.value
        let shared = await capture.setProxyListener(enabled: true, port: 19234)
        XCTAssertFalse(shared)
        XCTAssertTrue(capture.listenerIssue?.contains("19234") == true)

        capture.listener = .init(port: 19235, access: .passwordFree)
        XCTAssertFalse(capture.canOfferWatch(19235))
        do { try await capture.watchPort(19235); XCTFail("Watched Mitten’s own listener") } catch {}
        XCTAssertEqual(capture.savedWatchedPorts, [19234])
    }

    // MARK: Finding the port

    func testAFilterNamesALocalhostPort() {
        for (filter, port) in [("localhost:3000", 3000), ("host:localhost:3000 method:POST", 3000), ("127.0.0.1:5173", 5173),
                               ("[::1]:8000/orders", 8000), ("http://LOCALHOST:8080/orders", 8080), ("port:3000", 3000),
                               ("host:localhost port:443", 443), ("host:[::1]:3000", 3000),
                               ("status:4xx port:3000", 3000), ("localhost:3000 port:3000", 3000)] as [(String, UInt16)] {
            XCTAssertEqual(TrafficQuery(filter).localhostPort, port, filter)
        }
        for filter in ["", "localhost", "localhost:", "localhost:0", "localhost:70000", "localhost:123456", "notlocalhost:3000",
                       "body:localhost:3000", #"fullbody:"connect to localhost:3000""#, "header:http://localhost:3000",
                       "app:localhost:3000", "host:api.parcel.test port:3000", "localhost:3000a", "localhost:3000 port:443",
                       "host:h:443", "host:1 port:443", "host:localhost host:127.0.0.1 port:3000", "localhost:3000 [::1]:3000",
                       "https://parcel.test/?next=http://localhost:3000", "api.parcel.test:3000", "port:443", "port:x",
                       "report:3000", "localhost:3000 localhost:5173"] {
            XCTAssertNil(TrafficQuery(filter).localhostPort, filter)
        }
    }

    func testHostAndPortSuggestionsMatchTheTrafficTheyOfferToWatch() {
        for host in ["localhost", "127.0.0.1", "[::1]"] {
            let filter = "host:\(host):3000 method:POST"
            XCTAssertEqual(TrafficQuery(filter).localhostPort, 3000)
            let query = TrafficQuery(filter)
            var flow = TrafficFlow(id: "test", method: "POST", url: "http://\(host):3000/orders")
            XCTAssertTrue(query.matches(flow, target: nil), filter)
            flow.url = "http://\(host):30001/orders"
            XCTAssertFalse(query.matches(flow, target: nil))
            flow.url = "http://parcel.test:3000/?next=\(host):3000"
            XCTAssertFalse(query.matches(flow, target: nil))
        }
        let secure = TrafficFlow(id: "test", url: "https://api.parcel.test/orders")
        XCTAssertTrue(TrafficQuery("host:parcel.test:443").matches(secure, target: nil))
        XCTAssertFalse(TrafficQuery("host:parcel.test:65536").matches(secure, target: nil))
    }

    func testThePortFilterMatchesTheDestinationPort() {
        func flow(_ url: String) -> TrafficFlow {
            var flow = TrafficFlow(id: url)
            flow.url = url
            return flow
        }
        func matches(_ filter: String, _ url: String) -> Bool { TrafficQuery(filter).matches(flow(url), target: nil) }
        XCTAssertTrue(matches("port:3000", "http://localhost:3000/orders"))
        XCTAssertTrue(matches("port:3000 host:127", "http://127.0.0.1:3000/orders"))
        XCTAssertFalse(matches("port:3000", "http://localhost:30001/orders"))
        XCTAssertFalse(matches("port:3000", "http://localhost/orders?next=localhost:3000"))
        XCTAssertTrue(matches("port:80", "http://parcel.test/") && matches("port:443", "https://parcel.test/"))
        XCTAssertTrue(matches("port:443", "wss://parcel.test/live"))
        XCTAssertTrue(TrafficQuery("port:").isEmpty)
        for invalid in ["port:0", "port:65536", "port:web", "port:+3000"] { XCTAssertFalse(matches(invalid, "http://localhost:3000/"), invalid) }
    }

    func testPortFiltersRequireAnEstablishedDestination() {
        for url in ["", "/orders", "about:blank", "ftp://parcel.test", "tcp://parcel.test", "http:///orders",
                    "https://parcel.test:", "https://parcel.test:999999999999999999999"] {
            for filter in ["port:80", "port:443", "host:parcel.test:443", "host:parcel.test:80"] {
                XCTAssertFalse(TrafficQuery(filter).matches(TrafficFlow(id: "test", url: url), target: nil), url)
            }
        }
        for url in ["https://user:pass@parcel.test/", "https://[::1]/", "wss://parcel.test"] {
            XCTAssertTrue(TrafficQuery("port:443").matches(TrafficFlow(id: "test", url: url), target: nil), url)
        }
        var cut = TrafficFlow(id: "test", url: "http://localhost:3000", urlTruncated: true)
        XCTAssertFalse(TrafficQuery("port:3000").matches(cut, target: nil))
        XCTAssertFalse(TrafficQuery("host:localhost:3000").matches(cut, target: nil))
        cut.url = "http://localhost:3000/orders"
        XCTAssertTrue(TrafficQuery("port:3000").matches(cut, target: nil))
        cut.url = "http://localhost"
        XCTAssertFalse(TrafficQuery("port:80").matches(cut, target: nil))
        cut.tunnel = FlowTunnel(key: "localhost", port: 80)
        XCTAssertTrue(TrafficQuery("port:80").matches(cut, target: nil))
    }

    func testListeningPortsSeesOnlyReachableListeners() throws {
        func socket(_ address: in_addr_t, listening: Bool) throws -> (fd: Int32, port: UInt16) {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var name = sockaddr_in()
            name.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            name.sin_family = sa_family_t(AF_INET)
            name.sin_addr.s_addr = address.bigEndian
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &name) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, length) == 0 && (!listening || listen(fd, 1) == 0) && getsockname(fd, $0, &length) == 0
                }
            }
            XCTAssertTrue(bound)
            return (fd, UInt16(bigEndian: name.sin_port))
        }
        let loopback = try socket(INADDR_LOOPBACK, listening: true)
        let any = try socket(INADDR_ANY, listening: true)
        let idle = try socket(INADDR_LOOPBACK, listening: false)
        defer { close(any.fd); close(idle.fd) }
        let ports = ListeningPorts.listening(getpid())
        XCTAssertTrue(ports.isSuperset(of: [loopback.port, any.port]))
        XCTAssertFalse(ports.contains(idle.port))
        close(loopback.fd)
        XCTAssertFalse(ListeningPorts.listening(getpid()).contains(loopback.port))

        let listed = ListeningPorts.read(excluding: "/nowhere")
        XCTAssertEqual(listed.map(\.port), listed.map(\.port).sorted())
        XCTAssertTrue(Set(listed.map(\.port)).isDisjoint(with: ListeningPorts.otherProtocols))
        let server = try XCTUnwrap(listed.first { $0.port == any.port })
        XCTAssertFalse(server.process.isEmpty)
        XCTAssertFalse(ListeningPorts.read(excluding: Bundle.main.bundlePath).contains { $0.port == any.port }, "Mitten’s own listener")
    }

    func testTheSheetKeepsWatchedPortsWhoseServerStopped() {
        let node = ListeningPort(port: 5173, process: "node", directory: "parcel-web")
        XCTAssertEqual(WatchPortsSheet.rows(watched: [3000, 5173], listening: [node]),
                       [.init(port: 3000, server: nil), .init(port: 5173, server: node)])
        XCTAssertEqual(WatchPortsSheet.rows(watched: [], listening: [node, node]), [.init(port: 5173, server: node)])
        let player = ListeningPort(port: 4070, process: "Player", isApp: true)
        XCTAssertEqual(WatchPortsSheet.rows(watched: [], listening: [player, node]).map(\.port), [5173, 4070], "servers come first")
    }
}
