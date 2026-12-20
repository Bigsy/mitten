import Darwin
import Foundation
import XCTest
@testable import Mitten

/// Run the app's real group publication path through the bundled engine. Both the proxy
/// and the two marked Parcel origins listen on loopback only, with private scratch state.
@MainActor
final class RuleGroupOriginTests: LiveCaptureTestCase {
    func testGroupsReachOnlyTheReviewedOriginAndKeepRetainedAttemptCounts() async throws {
        let source = try startReplayOrigin()
        let alternate = try startReplayOrigin()
        let marker = "groups-" + UUID().uuidString.prefix(8).lowercased()
        let target = source + "/v1/orders"
        let exact = SavedRule.Match.exact(method: "POST", url: target)
        let failure = SavedRule(anyAppMatch: exact, action: .simulation(.init(mode: .offline, attemptLimit: 2)))
        let unrelated = SavedRule(anyAppMatch: .exact(method: "GET", url: source + "/health"),
                                  action: .mock(reply: .init(status: 503, headers: [], body: "")))
        let sourcePort = try XCTUnwrap(URL(string: source)?.port)
        let match = SavedRule.Match.pattern(method: "POST", scheme: .http, host: "127.0.0.1",
                                            port: sourcePort, path: "/v1/*")
        let mapping = SavedRule(anyAppMatch: match, action: .mapRemote(origin: try XCTUnwrap(MapRemoteOrigin(alternate))))
        let filtered = SavedRule(anyAppMatch: match,
            action: .simulation(.init(mode: .offline, attemptLimit: 1)),
            conditions: RuleConditions(mode: .all, items: [
                .init(source: .header, name: "X-Mitten-Test", comparison: .contains, value: marker),
                .init(source: .query, name: "region", comparison: .equals, value: "eu"),
                .init(source: .json, name: "$.quantity", comparison: .greaterThan, value: "100")
            ]))
        let conditional = SavedRuleGroup(name: "Conditional", memberIDs: [filtered.id])
        let failing = SavedRuleGroup(name: "Failing", memberIDs: [failure.id])
        let extended = SavedRuleGroup(name: "Extended", memberIDs: [failure.id, unrelated.id])
        let mapped = SavedRuleGroup(name: "Staging", memberIDs: [mapping.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        let storage = temporaryRuleStore()
        try storage.save([failure, unrelated, mapping, filtered], basedOn: storage.bodies.load(),
                         groups: [failing, extended, mapped, healthy, conditional])
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: storage)
        let password = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let engine = Bundle.main.bundleURL.appending(path: "Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump")
        var policy = CapturePolicyDocument.empty()
        policy.development = true
        defer { capture.closeWindow() }
        // Another test may claim an ephemeral port between the probe and the engine's bind.
        // Retry only an explicit bind conflict, never an engine or policy failure.
        var boundPort: Int?
        for _ in 0..<3 {
            let candidate = try localPort()
            let run = capture.beginRun(mode: .proxyListener(port: candidate))
            capture.mode = .proxyListener
            capture.listenerState = .starting
            run.listener = .init(port: candidate, access: .password(password))
            run.policy = policy
            try capture.launch(run, executable: engine, directory: directory)
            guard await eventually("private listener", timeout: .seconds(20), until: {
                capture.phase == .idle || (capture.phase == .live && capture.ruleStatus == .confirmed)
            }) else { return }
            if capture.phase == .live { boundPort = candidate; break }
            if capture.issue?.message != CaptureSession.listenerProblem("addressInUse").message { break }
        }
        let port = try XCTUnwrap(boundPort, capture.issue?.message ?? "The test listener did not start.")
        let run = try XCTUnwrap(capture.run)

        func apply(_ group: SavedRuleGroup, approvals: Set<UUID> = []) async throws {
            let review = try capture.reviewRuleGroup(group.id)
            XCTAssertTrue(review.blockers.isEmpty)
            try capture.applyRuleGroup(review.id, approvedForwarding: approvals)
            await eventually("complete reviewed replacement", timeout: .seconds(5)) {
                capture.ruleStatus == .confirmed && run.rulePublication == nil &&
                    capture.activeRules.map(\.id) == review.target.map(\.id)
            }
        }

        func send(_ suffix: String, expected: Int, rule: UUID? = nil, attempt: Int? = nil,
                  query: String = "", quantity: Int = 2) async throws {
            let tag = marker + "-" + suffix
            let status = try await Self.post(target + query, port: port, password: password, marker: tag, quantity: quantity)
            XCTAssertEqual(status, expected, tag)
            await eventually("recorded Parcel request " + tag) {
                capture.store.flows.values.contains { flow in
                    flow.request.headers?.last(named: "X-Mitten-Test")?.value == tag && flow.status == expected
                        && flow.ruleDecisions?.request?.id == rule && flow.simulationAttempt == attempt
                }
            }
        }

        try await send("baseline", expected: 201)
        try await apply(failing)
        try await send("first", expected: 503, rule: failure.id, attempt: 1)
        try await apply(extended)
        try await send("second", expected: 503, rule: failure.id, attempt: 2)
        let canceled = try capture.reviewRuleGroup(mapped.id)
        capture.cancelRuleGroupReview(canceled.id)
        XCTAssertThrowsError(try capture.applyRuleGroup(canceled.id, approvedForwarding: [mapping.id]))
        try await send("recovered", expected: 201, rule: failure.id, attempt: 3)
        let notApproved = try capture.reviewRuleGroup(mapped.id)
        XCTAssertThrowsError(try capture.applyRuleGroup(notApproved.id, approvedForwarding: []))
        try await send("declined", expected: 201, rule: failure.id, attempt: 3)
        try await apply(mapped, approvals: [mapping.id])
        try await send("staging", expected: 201, rule: mapping.id)
        try await apply(healthy)
        try await send("healthy", expected: 201)
        try await apply(failing)
        try await send("reset", expected: 503, rule: failure.id, attempt: 1)
        try await apply(healthy)
        // These rules were serialized to version 7, reopened disabled and sent through EngineControl.
        try await apply(conditional)
        try await send("wrong-query", expected: 201, query: "?region=us", quantity: 101)
        try await send("boundary", expected: 201, query: "?region=eu", quantity: 100)
        try await send("over", expected: 503, rule: filtered.id, attempt: 1, query: "?region=eu", quantity: 101)
        try await send("retry", expected: 201, rule: filtered.id, attempt: 2, query: "?region=eu", quantity: 101)
        try await apply(healthy)
        XCTAssertEqual(capture.currentPolicy, policy)
        capture.stop()
        await eventually("private listener exit", timeout: .seconds(10)) { capture.phase == .idle }

        let direct = try await originJSON([[String: String]].self, source + "/requests")
        let redirected = try await originJSON([[String: String]].self, alternate + "/requests")
        XCTAssertEqual(direct.compactMap { $0["marker"] }, ["baseline", "recovered", "declined", "healthy", "wrong-query", "boundary", "retry"].map { marker + "-" + $0 })
        XCTAssertEqual(redirected.compactMap { $0["marker"] }, [marker + "-staging"])
        XCTAssertTrue((direct + redirected).allSatisfy { $0["method"] == "POST" })
        XCTAssertTrue((Array(direct.prefix(4)) + redirected).allSatisfy { $0["path"] == "/v1/orders" })
        XCTAssertEqual(direct.suffix(3).compactMap { $0["path"] },
                       ["/v1/orders?region=us", "/v1/orders?region=eu", "/v1/orders?region=eu"])
        print("Parcel group check \(marker) · source \(direct.count), staging \(redirected.count)")
    }

    private func localPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(address.sin_len)
        try withUnsafeMutablePointer(to: &address) { storage in
            try storage.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                guard Darwin.bind(fd, pointer, size) == 0, getsockname(fd, pointer, &size) == 0 else {
                    throw POSIXError(.EADDRNOTAVAIL)
                }
            }
        }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private nonisolated static func post(_ target: String, port: Int, password: String, marker: String, quantity: Int) async throws -> Int {
        try await Task.detached {
            let client = Process()
            client.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            client.environment = ["LC_ALL": "C"]
            client.arguments = ["-q", "--silent", "--show-error", "--max-time", "8", "--noproxy", "",
                                "--proxy", "http://127.0.0.1:\(port)", "--config", "-",
                                "--header", "X-Mitten-Test: \(marker)", "--header", "Content-Type: application/json",
                                "--data-binary", #"{"quantity":\#(quantity)}"#, "--output", "/dev/null", "--write-out", "%{http_code}", target]
            let input = Pipe(), output = Pipe()
            client.standardInput = input
            client.standardOutput = output
            try client.run()
            input.fileHandleForWriting.write(Data("proxy-user = \"mitten:\(password)\"\n".utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            client.waitUntilExit()
            guard client.terminationStatus == 0, let code = Int(String(decoding: data, as: UTF8.self)) else {
                throw POSIXError(.EIO)
            }
            return code
        }.value
    }
}
