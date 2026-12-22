import Foundation
import XCTest
@testable import Mitten

@MainActor
final class EngineControlTests: XCTestCase {
    private let session = "control-session"

    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = []
        func append(_ frame: Data) { lock.withLock { frames.append(frame) } }
        var written: [Data] { lock.withLock { frames } }
    }

    private func object(_ line: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
    }

    private func command(_ frame: Data) throws -> [String: Any] {
        XCTAssertEqual(frame.last, 10)
        XCTAssertEqual(frame.filter { $0 == 10 }.count, 1, "One command per line")
        return try object(frame)
    }

    private func answer(_ id: String?, ok: Bool = true, error: String? = nil, session: String? = nil) -> EventFrame {
        .event(FlowEvent(sessionID: session ?? self.session, type: .answer, id: id, ok: ok, error: error))
    }

    private func waitForWrites(_ wire: Wire, _ count: Int) async throws {
        await eventually("\(count) writes", timeout: .seconds(1)) { wire.written.count >= count }
        XCTAssertEqual(wire.written.count, count)
    }

    func testQueueObservationRequiresOpenSameSessionChannelAndExactHoldIdentities() {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        XCTAssertEqual(control.observedQueuePhases(for: "one", in: session), [])
        XCTAssertNil(control.observedQueuePhases(for: "one", in: "other"))
        let message = BreakpointMessage(method: "POST", url: "https://private.test/DO-NOT-LEAK",
                                        headers: [Header("Private", "DO-NOT-LEAK")])
        control.receive([
            .event(.init(sessionID: session, type: .paused, flowID: "one", phase: .response, expires: 0, hold: message)),
            .event(.init(sessionID: session, type: .paused, flowID: "one", phase: .request, expires: 0, hold: message)),
            .event(.init(sessionID: session, type: .paused, flowID: "one", phase: .request, expires: 0, hold: message)),
            .event(.init(sessionID: session, type: .paused, flowID: "unlisted", phase: .request)),
            .event(.init(sessionID: "other", type: .released, flowID: "one", phase: .request))
        ])
        XCTAssertEqual(control.observedQueuePhases(for: "one", in: session), [.request, .response])
        XCTAssertEqual(control.observedQueuePhases(for: "unlisted", in: session), [])
        XCTAssertEqual(control.paused["unlisted"], .request)
        control.receive([.event(.init(sessionID: session, type: .released, flowID: "one", phase: .request))])
        XCTAssertEqual(control.observedQueuePhases(for: "one", in: session), [.response])
        XCTAssertTrue(wire.written.isEmpty)
        control.close()
        XCTAssertNil(control.observedQueuePhases(for: "one", in: session))
        XCTAssertTrue(wire.written.isEmpty)
    }

    func testCommandLimitMatchesTheEngineFrameLimit() {
        // Engine/mitten_events.py sets COMMAND_LIMIT = FRAME_LIMIT so slice 2 mock bodies fit in setRules.
        XCTAssertEqual(EngineControl.commandLimit, FrameReader.limit)
    }

    func testLargeRewritesUseTheExistingRulesFrameBudget() throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let value = "\"" + String(repeating: "a", count: RewriteEdit.bodyLimit - 2) + "\""
        let edit = RewriteEdit(phase: .request, kind: .json, name: "/flag", value: value, remove: false)
        try edit.validate()
        let rules = (0..<8).map { _ in
            var rule = SavedRule(anyAppMatch: .pattern(host: "parcel.test", path: "/orders/*"), action: .rewrite(edit))
            rule.enabled = true
            return rule
        }
        XCTAssertNoThrow(try control.prepareRules(Array(rules.prefix(1)), policyRevision: 1))
        XCTAssertThrowsError(try control.prepareRules(rules, policyRevision: 1)) {
            XCTAssertEqual($0 as? ControlError, .oversized)
        }
        XCTAssertTrue(wire.written.isEmpty)
    }

    func testListenerControlEncodesCredentialOnlyOnEnableAndHandlesConflict() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let password = String(repeating: "a", count: 64)
        let enable = Task { try await control.setListener(.init(port: 9191, access: .password(password))) }
        try await waitForWrites(wire, 1)
        let first = try command(wire.written[0])
        XCTAssertEqual(first["type"] as? String, "setListener")
        XCTAssertEqual(first["port"] as? Int, 9191)
        XCTAssertEqual(first["password"] as? String, password)
        XCTAssertNil(first["authentication"])
        control.receive([answer(first["id"] as? String, ok: false, error: "addressInUse")])
        do { try await enable.value; XCTFail("Expected conflict") }
        catch { XCTAssertEqual(error as? ControlError, .rejected("addressInUse")) }

        let disable = Task { try await control.setListener(nil) }
        try await waitForWrites(wire, 2)
        let second = try command(wire.written[1])
        XCTAssertTrue(second["port"] is NSNull)
        XCTAssertNil(second["password"])
        XCTAssertNil(second["authentication"])
        control.receive([answer(second["id"] as? String)])
        try await disable.value
    }

    func testSharedLimitsMatchTheEngine() throws {
        // Tests/test_vectors.py checks the engine's constants against the same values.
        let app = [
            "mockEditableBytes": SavedMockBodyStore.editableLimit,
            "mockBodyBytes": SavedMockBodyStore.bodyLimit,
            "rules": SavedMockBodyStore.ruleLimit,
            "commandBytes": EngineControl.commandLimit,
            "policyIdentities": CapturePolicyDocument.identityLimit,
            "policyRoots": CapturePolicyDocument.rootLimit,
            "policyDomains": CapturePolicyDocument.domainLimit,
            "policyWatchedPorts": CapturePolicyDocument.watchedPortLimit,
            "routingBytes": CapturePolicyDocument.routingLimit,
        ]
        XCTAssertEqual(try XCTUnwrap(vectors("limits.json")["limits"] as? [String: Int]), app)
    }

    func testCommandsAreVersionedLinesMatchedByIDInAnyOrder() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let setRules = Task { try await control.setRules([], policyRevision: 3) }
        let resume = Task { try await control.resume("flow-1", phase: .request) }
        let abort = Task { try await control.abort("flow-2", phase: .response) }
        try await waitForWrites(wire, 3)

        let commands = try wire.written.map(command)
        let byType = Dictionary(uniqueKeysWithValues: commands.map { ($0["type"] as? String ?? "", $0) })
        XCTAssertEqual(Set(commands.compactMap { $0["id"] as? String }).count, 3)
        XCTAssertTrue(commands.allSatisfy { $0["v"] as? Int == 1 })
        let rules = try XCTUnwrap(byType["setRules"])
        XCTAssertEqual(Set(rules.keys), ["v", "id", "type", "rules", "policyRevision"])
        XCTAssertEqual(rules["policyRevision"] as? Int, 3)
        XCTAssertEqual((rules["rules"] as? [Any])?.count, 0)
        let resumed = try XCTUnwrap(byType["resume"])
        XCTAssertEqual(Set(resumed.keys), ["v", "id", "type", "flowID", "phase"])
        XCTAssertEqual(resumed["flowID"] as? String, "flow-1")
        XCTAssertEqual(resumed["phase"] as? String, "request")
        let aborted = try XCTUnwrap(byType["abort"])
        XCTAssertEqual(aborted["phase"] as? String, "response")

        // Answers arrive in a different order from the commands.
        let id = { (type: String) in byType[type]?["id"] as? String }
        control.receive([answer(id("abort"), ok: false, error: "notPaused"), answer(id("resume"))])
        control.receive([answer(id("setRules"))])
        try await setRules.value
        try await resume.value
        do {
            try await abort.value
            XCTFail("The engine refused the abort")
        } catch {
            XCTAssertEqual(error as? ControlError, .rejected("notPaused"))
        }
        XCTAssertEqual(control.unmatchedAnswers, 0)
    }

    /// setPolicy sends every field of the policy document at the top level of the command. These are
    /// the exact bytes the engine has always received, for a policy with every field and for the empty one.
    func testSetPolicyFramesKeepTheirExactBytes() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let grant = PolicyGrant(app: "bundle:com.example.Parcel", roots: ["/Applications/Parcel.app"], binding: "ABCDE12345",
                                developmentCode: .init(path: "/Applications/Parcel.app/Contents/MacOS/Parcel",
                                                       cdHash: String(repeating: "a", count: 40)))
        let inspected = PolicyGrant(app: "path:/usr/bin/curl", executable: "/usr/bin/curl", binding: "apple")
        let service = DevelopmentServiceGrant(domain: "api.example.test", endpoint: "192.0.2.10:8443",
                                              leafSHA256: String(repeating: "b", count: 64))
        let full = CapturePolicyDocument(revision: 4, apps: [grant], httpsApps: [grant.app], httpsDomains: ["api.example.test"],
                                         system: true, paused: true, development: true, httpsServices: [service],
                                         inspectionApps: [inspected], localhostPorts: [grant.app: 8787], localhostHTTPS: true)
        for (index, policy) in [full, .empty(revision: 2)].enumerated() {
            let sending = Task { try await control.setPolicy(policy) }
            try await waitForWrites(wire, index + 1)
            control.receive([answer(String(index + 1))])
            try await sending.value
        }
        // JSONEncoder's key order varies from run to run, so compare sorted keys and the frame's length.
        func sorted(_ frame: Data) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: command(frame), options: [.sortedKeys, .withoutEscapingSlashes]),
                   as: UTF8.self)
        }
        XCTAssertEqual(try sorted(wire.written[0]), #"{"apps":[{"app":"bundle:com.example.Parcel","binding":"ABCDE12345","developmentCode":{"cdHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","path":"/Applications/Parcel.app/Contents/MacOS/Parcel"},"roots":["/Applications/Parcel.app"]}],"development":true,"httpsApps":["bundle:com.example.Parcel"],"httpsDomains":["api.example.test"],"httpsServices":[{"domain":"api.example.test","endpoint":"192.0.2.10:8443","leafSHA256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}],"id":"1","inspectionApps":[{"app":"path:/usr/bin/curl","binding":"apple","executable":"/usr/bin/curl"}],"localhostHTTPS":true,"localhostPorts":{"bundle:com.example.Parcel":8787},"paused":true,"revision":4,"system":true,"type":"setPolicy","v":1}"#)
        XCTAssertEqual(wire.written[0].count, 746)
        XCTAssertEqual(try sorted(wire.written[1]), #"{"apps":[],"httpsApps":[],"httpsDomains":[],"id":"2","paused":false,"revision":2,"system":false,"type":"setPolicy","v":1}"#)
        XCTAssertEqual(wire.written[1].count, 122)
    }

    func testSavedRuleReplacementEncodesEnabledRulesInOrder() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let url = "https://API.Example.test:443/v1/orders?quantity=0&escape=%2F&name=cafe\u{0301}"
        let reply = ResponseMock.Reply(status: 500, headers: [Header("Set-Cookie", "a=1"), Header("Set-Cookie", "b=2")],
                                       body: "é\n", delayMs: 0)
        var exact = SavedRule(id: try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000001")),
                              app: "bundle:com.example.Parcel", match: .exact(method: "POST", url: url),
                              action: .mock(reply: reply))
        let disabled = SavedRule(app: try XCTUnwrap(exact.app), match: exact.match, action: exact.action)
        exact.rememberDestination("192.0.2.11:443")
        exact.enabled = true
        var breakpoint = SavedRule(id: try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000002")),
                                   app: "bundle:com.example.Parcel",
                                   match: .pattern(method: "GET", scheme: .https, host: "api.example.test", port: 8443, path: "/v1/a%2F*"),
                                   action: .mock(reply: reply))
        breakpoint.rememberDestination("192.0.2.10:8443")
        breakpoint.action = .breakpoint(phases: [.request, .response])
        breakpoint.enabled = true
        var patternMock = SavedRule(id: try XCTUnwrap(UUID(uuidString: "00000000-0000-4000-8000-000000000003")),
                                    app: "path:/usr/bin/curl", match: .pattern(host: "api.example.test", path: "/orders"),
                                    action: .mock(reply: reply))
        patternMock.rememberDestination("192.0.2.10:443")
        patternMock.rememberDestination("[2001:db8::1]:8443")
        patternMock.enabled = true
        let rules = [breakpoint, disabled, exact, patternMock]

        let sending = Task { try await control.setRules(rules, policyRevision: 7) }
        try await waitForWrites(wire, 1)
        let frame = try command(wire.written[0])
        // The offline engine tests feed this captured command through the Python framer and parser.
        let expected = try command(Data(contentsOf: vectorURL("set-rules-command.json")))
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: frame, options: .sortedKeys),
                       try JSONSerialization.data(withJSONObject: expected, options: .sortedKeys))
        XCTAssertEqual(Set(frame.keys), ["v", "id", "type", "policyRevision", "rules"])
        XCTAssertEqual(frame["v"] as? Int, 1)
        XCTAssertEqual(frame["type"] as? String, "setRules")
        XCTAssertEqual(frame["policyRevision"] as? Int, 7)
        let rows = try XCTUnwrap(frame["rules"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [breakpoint, exact, patternMock].map { $0.id.uuidString })
        XCTAssertTrue(rows.allSatisfy { $0["enabled"] as? Bool == true })
        XCTAssertEqual(rows.compactMap { $0["app"] as? String }, [breakpoint.app, exact.app, patternMock.app])
        let stop = try XCTUnwrap(rows.first)
        let mock = try XCTUnwrap(rows.dropFirst().first)
        let pattern = try XCTUnwrap(rows.dropFirst(2).first)

        XCTAssertEqual(stop["match"] as? NSDictionary,
                       ["kind": "pattern", "method": "GET", "scheme": "https", "host": "api.example.test", "port": 8443, "path": "/v1/a%2F*"])
        XCTAssertEqual(stop["action"] as? [String: [String]], ["break": ["request", "response"]])
        XCTAssertNil(stop["route"])
        let exactMatch = try XCTUnwrap(mock["match"] as? [String: String])
        XCTAssertEqual(Set(exactMatch.keys), ["kind", "method", "url"])
        XCTAssertEqual(exactMatch["kind"], "exact")
        XCTAssertEqual(exactMatch["method"], "POST")
        XCTAssertEqual(Data(try XCTUnwrap(exactMatch["url"]).utf8), Data(url.utf8))
        let mockAction = try XCTUnwrap(mock["action"] as? [String: [String: Any]])
        XCTAssertEqual(Set(mockAction.keys), ["mock"])
        let encodedReply = try XCTUnwrap(mockAction["mock"])
        XCTAssertEqual(Set(encodedReply.keys), ["status", "headers", "body"])
        XCTAssertEqual(encodedReply["status"] as? Int, 500)
        XCTAssertEqual(encodedReply["headers"] as? [[String]], [["Set-Cookie", "a=1"], ["Set-Cookie", "b=2"]])
        XCTAssertEqual(encodedReply["body"] as? String, "é\n")
        XCTAssertEqual(mock["route"] as? [String: [String]], ["addresses": ["192.0.2.11:443"]])
        XCTAssertEqual(pattern["match"] as? [String: String], ["kind": "pattern", "host": "api.example.test", "path": "/orders"])
        XCTAssertEqual(pattern["route"] as? [String: [String]], ["addresses": ["[2001:db8::1]:8443", "192.0.2.10:443"]])

        control.receive([answer(frame["id"] as? String)])
        try await sending.value

    }

    func testScopedMockDelayInTextAndFileTransferPayloads() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let app = "bundle:com.example.Parcel"
        let match = SavedRule.Match.exact(method: "POST", url: "http://localhost:8787/orders")
        var rule = SavedRule(app: app, localhostPort: 8787, match: match,
                             action: .mock(reply: .init(status: 500, headers: [], body: "")))
        var draft = try SavedMockDraft(rule: rule, appTitle: "Parcel")
        draft.delay = "2000"
        draft.body = "edited"
        draft.enabled = true
        rule = try draft.savedRule()
        let file = SavedMockBodyStore.Reference(name: UUID().uuidString.lowercased(), bytes: 6,
                                               sha256: String(repeating: "a", count: 64), mode: .editable)
        let inline = try control.prepareRules([rule], policyRevision: 7)
        let transfer = try control.prepareRules([rule], policyRevision: 7, bodyFiles: [rule.id: file])
        for (index, replacement) in [inline, transfer].enumerated() {
            let sending = Task { try await control.sendRules(replacement) }
            try await waitForWrites(wire, index + 1)
            let frame = try command(wire.written[index])
            let rows = try XCTUnwrap(frame["rules"] as? [[String: Any]])
            let action = try XCTUnwrap(rows.first?["action"] as? [String: [String: Any]])
            let encoded = try XCTUnwrap(action["mock"])
            let decoded = try JSONDecoder().decode(ResponseMock.Reply.self,
                                                   from: JSONSerialization.data(withJSONObject: encoded))
            XCTAssertEqual(decoded.delayMs, 2000)
            XCTAssertEqual(decoded.body, index == 0 ? "edited" : nil)
            XCTAssertEqual(decoded.bodyFile, index == 0 ? nil : file)
            control.receive([answer(frame["id"] as? String)])
            try await sending.value
        }
    }

    func testRemoteDelayedMockPayloadKeepsAllScopesAndFileTransfers() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let match = SavedRule.Match.pattern(method: "POST", scheme: .https, host: "*.example.test", path: "/orders*")
        let reply = ResponseMock.Reply(status: 569, headers: [], body: "saved", delayMs: 5000)
        var rules = [SavedRule(app: "bundle:com.example.Parcel", match: match, action: .mock(reply: reply)),
                     SavedRule(anyAppMatch: match, action: .mock(reply: reply)),
                     SavedRule(executablePath: "/opt/parcel", match: match, action: .mock(reply: reply))]
        for index in rules.indices { rules[index].enabled = true }
        let transfers = Dictionary(uniqueKeysWithValues: rules.map { rule in
            (rule.id, SavedMockBodyStore.Reference(name: UUID().uuidString.lowercased(), bytes: 5,
                                                  sha256: String(repeating: "a", count: 64), mode: .readOnly))
        })
        for index in 0..<2 {
            let files = index == 0 ? [:] : transfers
            let replacement = try control.prepareRules(rules, policyRevision: 7, bodyFiles: files)
            let sending = Task { try await control.sendRules(replacement) }
            try await waitForWrites(wire, index + 1)
            let frame = try command(wire.written[index])
            let rows = try XCTUnwrap(frame["rules"] as? [[String: Any]])
            XCTAssertEqual(rows.count, 3)
            XCTAssertEqual(rows[0]["app"] as? String, rules[0].app)
            XCTAssertEqual(rows[1]["scope"] as? String, "anyApp")
            XCTAssertEqual(rows[2]["scope"] as? String, "appPath")
            XCTAssertEqual(rows[2]["executablePath"] as? String, "/opt/parcel")
            for (ordinal, row) in rows.enumerated() {
                XCTAssertNil(row["localhostPort"])
                let action = try XCTUnwrap(row["action"] as? [String: [String: Any]])
                let encoded = try XCTUnwrap(action["mock"])
                let decoded = try JSONDecoder().decode(ResponseMock.Reply.self,
                                                       from: JSONSerialization.data(withJSONObject: encoded))
                XCTAssertEqual(decoded.delayMs, 5000)
                XCTAssertEqual(decoded.body, index == 0 ? "saved" : nil)
                XCTAssertEqual(decoded.bodyFile, index == 0 ? nil : transfers[rules[ordinal].id])
            }
            control.receive([answer(frame["id"] as? String)])
            try await sending.value
        }
    }

    func testSavedRuleReplacementCanClearRulesAndSharesCommandIDs() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let resume = Task { try await control.resume("flow", phase: .request) }
        try await waitForWrites(wire, 1)
        let resumeFrame = try command(wire.written[0])
        XCTAssertEqual(resumeFrame["id"] as? String, "1")
        XCTAssertEqual(resumeFrame["type"] as? String, "resume")
        control.receive([answer("1")])
        try await resume.value

        let clearing = Task { try await control.setRules([], policyRevision: 8) }
        try await waitForWrites(wire, 2)
        let frame = try command(wire.written[1])
        XCTAssertEqual(frame["id"] as? String, "2")
        XCTAssertEqual(frame["type"] as? String, "setRules")
        XCTAssertEqual(frame["policyRevision"] as? Int, 8)
        XCTAssertEqual((frame["rules"] as? [Any])?.count, 0)
        control.receive([answer("2")])
        try await clearing.value
    }

    func testMapRemoteUsesScopedExactActionInTheRuleTransaction() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let url = "http://localhost:31005/v1/a%2Fb?"
        let destination = try XCTUnwrap(MapRemoteOrigin("https://[::1]:41005"))
        var rule = SavedRule(app: "bundle:com.example.Parcel", localhostPort: 31005,
                             match: .exact(method: "POST", url: url), action: .mapRemote(origin: destination))
        rule.enabled = true
        let enabled = rule
        let sending = Task { try await control.setRules([enabled], policyRevision: 7) }
        try await waitForWrites(wire, 1)
        let frame = try command(wire.written[0])
        let row = try XCTUnwrap((frame["rules"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["localhostPort"] as? Int, 31005)
        XCTAssertEqual(row["match"] as? [String: String], ["kind": "exact", "method": "POST", "url": url])
        XCTAssertEqual(row["action"] as? [String: String], ["mapRemote": destination.url])
        XCTAssertNil(row["route"])
        control.receive([answer(frame["id"] as? String)])
        try await sending.value
        let path = try XCTUnwrap(MapRemotePath("/dev/a%2Fb/%3f/%23/%25/%C3%A9/"))
        rule.action = .mapRemote(origin: destination, destinationPath: path)
        let rewritten = rule
        let replacing = Task { try await control.setRules([rewritten], policyRevision: 7) }
        try await waitForWrites(wire, 2)
        let replacement = try command(wire.written[1])
        let edited = try XCTUnwrap((replacement["rules"] as? [[String: Any]])?.first)
        XCTAssertEqual(replacement["v"] as? Int, 1)
        XCTAssertEqual(edited["id"] as? String, row["id"] as? String)
        XCTAssertEqual(edited["localhostPort"] as? Int, 31005)
        XCTAssertEqual(edited["match"] as? [String: String], row["match"] as? [String: String])
        XCTAssertEqual(edited["action"] as? [String: String], ["mapRemote": destination.url, "destinationPath": path.escaped])
        XCTAssertNil(edited["route"])
        control.receive([answer(replacement["id"] as? String)])
        try await replacing.value
    }

    func testSavedRuleReplacementPropagatesEngineRefusal() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let sending = Task { try await control.setRules([], policyRevision: 8) }
        try await waitForWrites(wire, 1)
        let frame = try command(wire.written[0])
        let id = try XCTUnwrap(frame["id"] as? String)
        control.receive([answer(id, ok: false, error: "policyNotInstalled")])

        do {
            try await sending.value
            XCTFail("The engine refused the replacement")
        } catch {
            XCTAssertEqual(error as? ControlError, .rejected("policyNotInstalled"))
        }
    }

    func testSavedRuleReplacementCountsNewlineBeforeFileStaging() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        func mock(_ body: String) -> SavedRule {
            var rule = SavedRule(app: "bundle:com.example.Parcel", match: .exact(method: "GET", url: "https://example.test/café"),
                                 action: .mock(reply: .init(status: 200, headers: [], body: body)))
            rule.enabled = true
            return rule
        }
        let fullBody = String(repeating: "x", count: BodyPreview.limit)
        let prefix = (0..<7).map { _ in mock(fullBody) }
        var file = mock("")
        let reference = SavedMockBodyStore.Reference(name: UUID().uuidString.lowercased(), bytes: 16 << 20,
                                                     sha256: String(repeating: "a", count: 64), mode: .readOnly)
        let files = [file.id: reference]
        let baseline = try control.prepareRules(prefix + [file], policyRevision: 7, bodyFiles: files)
        let baselineSend = Task { try await control.sendRules(baseline) }
        try await waitForWrites(wire, 1)
        let baselineFrame = wire.written[0]
        let rows = try XCTUnwrap(try command(baselineFrame)["rules"] as? [[String: Any]])
        let action = try XCTUnwrap(rows.last?["action"] as? [String: [String: Any]])
        XCTAssertNil(action["mock"]?["body"])
        XCTAssertEqual((action["mock"]?["bodyFile"] as? [String: Any])?["name"] as? String, reference.name)
        let remainingBytes = EngineControl.commandLimit - baselineFrame.count
        control.receive([answer("1")])
        try await baselineSend.value
        guard (0..<BodyPreview.limit).contains(remainingBytes) else {
            return XCTFail("The fixture needs room for the final rule's URL.")
        }

        let url = "https://example.test/café" + String(repeating: "x", count: remainingBytes)
        file.match = .exact(method: "GET", url: url)
        let exact = try control.prepareRules(prefix + [file], policyRevision: 7, bodyFiles: files)
        let sending = Task { try await control.sendRules(exact) }
        try await waitForWrites(wire, 2)
        XCTAssertEqual(wire.written[1].count, EngineControl.commandLimit)
        XCTAssertEqual(wire.written[1].last, 10)
        control.receive([answer("2")])
        try await sending.value

        file.match = .exact(method: "GET", url: url + "x")
        XCTAssertThrowsError(try control.prepareRules(prefix + [file], policyRevision: 7, bodyFiles: files)) {
            XCTAssertEqual($0 as? ControlError, .oversized)
        }
        XCTAssertEqual(wire.written.count, 2)
    }

    func testLateForeignAndUnidentifiedAnswersAreIgnored() async throws {
        let wire = Wire()
        let hasty = EngineControl(session: session, timeout: .milliseconds(50)) { frame, done in wire.append(frame); done(nil) }
        do {
            try await hasty.resume("flow", phase: .request)
            XCTFail("No answer arrived")
        } catch {
            XCTAssertEqual(error as? ControlError, .timedOut)
        }
        let late = try XCTUnwrap(try command(wire.written[0])["id"] as? String)
        hasty.receive([answer(late)])
        XCTAssertEqual(hasty.unmatchedAnswers, 1)

        let patient = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let waiting = Task { try await patient.setRules([], policyRevision: 1) }
        try await waitForWrites(wire, 2)
        let id = try XCTUnwrap(try command(wire.written[1])["id"] as? String)
        // Another session's answer, an unidentified error report and an unknown ID change nothing.
        patient.receive([answer(id, ok: false, error: "notPaused", session: "other"),
                         answer(nil, ok: false, error: "malformedCommand"), answer("999")])
        XCTAssertEqual(patient.unmatchedAnswers, 2)
        patient.receive([answer(id)])
        try await waiting.value
        // A duplicate answer for a settled command is late as well.
        patient.receive([answer(id, ok: false, error: "notPaused")])
        XCTAssertEqual(patient.unmatchedAnswers, 3)
    }

    func testPausedFlowsFollowEventsAndCloseFailsWaitingCommands() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        func event(_ type: FlowEvent.Kind, _ flowID: String, _ phase: PausePhase, reason: String? = nil) -> EventFrame {
            .event(FlowEvent(sessionID: session, type: type, flowID: flowID, reason: reason, phase: phase, expires: 1))
        }
        control.receive([event(.paused, "a", .request), event(.paused, "b", .response),
                         .event(FlowEvent(sessionID: "other", type: .paused, flowID: "c", phase: .request))])
        XCTAssertEqual(control.paused, ["a": .request, "b": .response])
        control.receive([event(.released, "a", .request, reason: "timeout"), event(.released, "b", .request, reason: "resume")])
        XCTAssertEqual(control.paused, ["b": .response], "A release for another phase leaves the pause in place")

        let waiting = Task { try await control.resume("b", phase: .response) }
        try await waitForWrites(wire, 1)
        control.close()
        do {
            try await waiting.value
            XCTFail("The channel closed")
        } catch {
            XCTAssertEqual(error as? ControlError, .closed)
        }
        XCTAssertTrue(control.paused.isEmpty)
        do {
            try await control.abort("b", phase: .response)
            XCTFail("The channel closed")
        } catch {
            XCTAssertEqual(error as? ControlError, .closed)
        }
        XCTAssertEqual(wire.written.count, 1)
    }

    func testControlEventsDecodeStrictlyAndNeverBecomeRows() {
        let valid = [
            #"{"v":1,"type":"paused","sessionID":"s","flowID":"f","phase":"request","expires":1.5}"#,
            #"{"v":1,"type":"released","sessionID":"s","flowID":"f","phase":"request","reason":"timeout"}"#,
            #"{"v":1,"type":"answer","sessionID":"s","id":"7","ok":false,"error":"notPaused"}"#,
            #"{"v":1,"type":"answer","sessionID":"s","id":null,"ok":false,"error":"malformedCommand"}"#,
        ]
        let invalid = [
            #"{"v":1,"type":"paused","sessionID":"s","flowID":"f","phase":"headers"}"#,
            #"{"v":1,"type":"paused","sessionID":"s","flowID":"f"}"#,
            #"{"v":1,"type":"paused","sessionID":"s","phase":"request"}"#,
            #"{"v":1,"type":"released","sessionID":"s","flowID":"f","phase":"request"}"#,
            #"{"v":1,"type":"answer","sessionID":"s","ok":true}"#,
            #"{"v":1,"type":"answer","sessionID":"s","id":"7"}"#,
            #"{"v":1,"type":"answer","sessionID":"s","id":"","ok":true}"#,
            #"{"v":2,"type":"answer","sessionID":"s","id":"7","ok":true}"#,
            #"{"v":1,"type":"resumed","sessionID":"s","flowID":"f"}"#,
        ]
        var reader = FrameReader()
        let frames = reader.feed(Data(((valid + invalid).joined(separator: "\n") + "\n").utf8))
        XCTAssertEqual(frames.count, valid.count + invalid.count)
        let decoded = frames.prefix(valid.count).compactMap { frame -> FlowEvent? in
            if case .event(let event) = frame { return event }
            return nil
        }
        XCTAssertEqual(decoded.map(\.type), [.paused, .released, .answer, .answer])
        XCTAssertEqual(decoded[0].phase, .request)
        XCTAssertEqual(decoded[0].expires, 1.5)
        XCTAssertEqual(decoded[2].error, "notPaused")
        XCTAssertNil(decoded[3].id)
        XCTAssertTrue(frames.suffix(invalid.count).allSatisfy { if case .invalid = $0 { true } else { false } })

        let store = FlowStore()
        store.begin("s")
        store.apply(Array(frames.prefix(valid.count)), from: "s")
        XCTAssertTrue(store.order.isEmpty)
        XCTAssertEqual(store.malformed, 0)
    }

    func testBreakpointQueueKeepsHoldsAfterTrafficEvictionAndIgnoresStaleReleases() {
        let control = EngineControl(session: session) { _, _ in }
        let store = FlowStore(rowLimit: 1)
        store.begin(session)
        let message = BreakpointMessage(method: "POST", url: "http://localhost/orders", headers: [], body: "{}")
        let held = FlowEvent(sessionID: session, type: .paused, flowID: "held", phase: .response, expires: 10, hold: message)
        control.receive([.event(held)])
        store.apply([.event(.init(sessionID: session, type: .request, flowID: "held")),
                     .event(.init(sessionID: session, type: .request, flowID: "new"))], from: session)
        XCTAssertEqual(store.order, ["new"])
        control.receive([.event(.init(sessionID: session, type: .released, flowID: "held", phase: .request)),
                         .event(.init(sessionID: "other", type: .released, flowID: "held", phase: .response))])
        XCTAssertEqual(control.breakpointHolds.map(\.message), [message])
        control.close()
        XCTAssertTrue(control.breakpointHolds.isEmpty)
    }

    func testBreakpointEditsRespectEncodedFrameLimitAndSendFullBody() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let url = "http://localhost/orders"
        let headers = [Header("X-Big", String(repeating: "\t", count: 16 * 1024 - 13))]
        // UTF-8 size alone fits, but JSON escapes, headers and the URL still count against the frame.
        let huge = BreakpointEdits(method: "POST", url: url + String(repeating: "/", count: 64 * 1024 - url.utf8.count),
                                   headers: headers, body: String(repeating: "\u{1}", count: 64 * 1024))
        do {
            try await control.resume("held", phase: .request, edits: huge)
            XCTFail("The encoded command is oversized")
        } catch {
            XCTAssertEqual(error as? ControlError, .oversized)
        }
        XCTAssertTrue(wire.written.isEmpty)

        let edits = BreakpointEdits(method: "POST", url: url, headers: [Header("Content-Type", "application/json")],
                                    body: #"{"quantity":12}"#)
        let pending = Task { try await control.resume("held", phase: .request, edits: edits) }
        try await waitForWrites(wire, 1)
        let frame = try command(XCTUnwrap(wire.written.first))
        let payload = try XCTUnwrap(frame["edits"] as? [String: Any])
        XCTAssertEqual(payload["body"] as? String, edits.body)
        XCTAssertEqual(payload["headers"] as? [[String]], [["Content-Type", "application/json"]])
        XCTAssertEqual(frame["phase"] as? String, "request")
        control.receive([answer(try XCTUnwrap(frame["id"] as? String))])
        try await pending.value
    }

    func testCommandsAndAnswersRoundTripOverTheEventSocket() async throws {
        let socket = try EventSocket()
        defer { socket.stop() }
        let control = EngineControl(session: session) { [weak socket] frame, done in
            socket?.write(frame) { done($0 == nil ? nil : .closed) }
        }
        let ready = expectation(description: "engine ready")
        socket.start { frames, _ in
            control.receive(frames)
            if frames.contains(where: { if case .event(let event) = $0 { event.type == .ready } else { false } }) {
                ready.fulfill()
            }
        }
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await fulfillment(of: [ready], timeout: 2)

        let resume = Task { try await control.resume("f1", phase: .request) }
        let firstLine = await engine.nextLine()
        let first = try object(try XCTUnwrap(firstLine))
        XCTAssertEqual(first["type"] as? String, "resume")
        let firstID = try XCTUnwrap(first["id"] as? String)
        engine.send(#"{"v":1,"type":"paused","sessionID":"\#(session)","flowID":"f2","phase":"request","expires":1}"#,
                    WireLine.answer(session, id: firstID))
        try await resume.value
        XCTAssertEqual(control.paused, ["f2": .request])

        let abort = Task { try await control.abort("f2", phase: .request) }
        let secondLine = await engine.nextLine()
        let second = try object(try XCTUnwrap(secondLine))
        XCTAssertEqual(second["flowID"] as? String, "f2")
        let secondID = try XCTUnwrap(second["id"] as? String)
        XCTAssertNotEqual(firstID, secondID)
        engine.send(#"{"v":1,"type":"released","sessionID":"\#(session)","flowID":"f2","phase":"request","reason":"timeout"}"#,
                    WireLine.answer(session, id: secondID, error: "notPaused"))
        do {
            try await abort.value
            XCTFail("The pause had already timed out")
        } catch {
            XCTAssertEqual(error as? ControlError, .rejected("notPaused"))
        }
        XCTAssertTrue(control.paused.isEmpty)

        // Stopping capture closes the engine's connection, its signal to resume paused flows.
        socket.stop()
        let end = await engine.nextLine()
        XCTAssertNil(end)
    }

    func testCommandOfExactlyTheLimitIsSentAndOneByteMoreIsRefused() async throws {
        let wire = Wire()
        let control = EngineControl(session: session) { frame, done in wire.append(frame); done(nil) }
        let probe = Task { try await control.resume("", phase: .request) }
        try await waitForWrites(wire, 1)
        let overhead = wire.written[0].count - 1
        control.receive([answer("1")])
        try await probe.value

        let exact = Task { try await control.resume(String(repeating: "x", count: EngineControl.commandLimit - overhead), phase: .request) }
        try await waitForWrites(wire, 2)
        XCTAssertEqual(wire.written[1].count, EngineControl.commandLimit + 1, "The limit excludes the newline")
        XCTAssertEqual(wire.written[1].last, 10)
        control.receive([answer("2")])
        try await exact.value
        do {
            try await control.resume(String(repeating: "x", count: EngineControl.commandLimit - overhead + 1), phase: .request)
            XCTFail("One byte over the limit")
        } catch {
            XCTAssertEqual(error as? ControlError, .oversized)
        }
        XCTAssertEqual(wire.written.count, 2)
    }

    func testRefusedWritesFailTheirCommandAtOnce() async throws {
        for refusal in [ControlError.queueFull, .closed] {
            let control = EngineControl(session: session, timeout: .seconds(30)) { _, done in done(refusal) }
            let started = ContinuousClock.now
            do {
                try await control.abort("flow", phase: .request)
                XCTFail("The frame was never queued")
            } catch {
                XCTAssertEqual(error as? ControlError, refusal)
            }
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        }
    }

    func testStopGivesTheEngineItsGraceFromClosureBeforeThePauseReachesTheApp() async throws {
        XCTAssertEqual(EngineShutdown.grace(live: false), .milliseconds(400))
        // Engine/mitten_events.py CLOSE_GRACE is 1.5 s; a live run always gets more, paused or not.
        XCTAssertGreaterThan(EngineShutdown.grace(live: true), .milliseconds(1500))

        let socket = try EventSocket()
        let control = EngineControl(session: session) { _, done in done(nil) }
        let ready = expectation(description: "engine ready")
        socket.start { frames, _ in
            control.receive(frames)
            if frames.contains(where: { if case .event(let event) = $0 { event.type == .ready } else { false } }) { ready.fulfill() }
        }
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await fulfillment(of: [ready], timeout: 2)

        // The engine pauses a flow, and Stop comes before that event reaches the main actor.
        engine.send(#"{"v":1,"type":"paused","sessionID":"\#(session)","flowID":"f","phase":"request","expires":1}"#)
        XCTAssertTrue(control.paused.isEmpty)
        async let closedAt = engine.endOfFile()
        socket.stop()
        var signals: [(Int32, ContinuousClock.Instant)] = []
        await EngineShutdown.run(after: socket, grace: .milliseconds(300), killGrace: .milliseconds(100),
                                 isRunning: { true }, signal: { signals.append(($0, .now)) })
        let closure = await closedAt
        XCTAssertEqual(signals.map(\.0), [SIGTERM, SIGKILL])
        XCTAssertGreaterThanOrEqual(signals[0].1 - closure, .milliseconds(290))
        XCTAssertGreaterThanOrEqual(signals[1].1 - signals[0].1, .milliseconds(90))

        var late: [Int32] = []
        await EngineShutdown.run(after: socket, grace: .milliseconds(10), isRunning: { false }, signal: { late.append($0) })
        XCTAssertEqual(late, [], "An engine that stopped by itself gets no signal")
    }
}
