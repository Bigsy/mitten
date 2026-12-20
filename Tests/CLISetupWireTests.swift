import Foundation
import XCTest
@testable import Mitten

final class CLISetupWireTests: XCTestCase {
    private let request = CLIRequest(action: "clientSetupPlan", setupOrigin: "https://localhost:18443", setupRuntime: "curl")
    private let runID = "9E2A2864-AA59-4499-BCB7-D275DF07BB3C"
    private let marker = "ECCDDA2F-D1D4-4FD4-ABC1-D96BE622590E"
    private let success = """
        {"version":1,"scope":{"host":"localhost","state":"live","session":"6D578158-90FA-47AA-B269-9B049A700977","mode":"proxyListener","expiresIn":300,"hostInspectionActive":true},"clientSetup":{"origin":"https://localhost:18443","runtime":"curl","port":9191,"requiresPassword":true,"publicCASHA256":"0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF"}}
        """

    private var observe: CLIRequest {
        .init(action: "clientSetupObserve", runID: runID, setupOrigin: request.setupOrigin, setupRuntime: request.setupRuntime)
    }

    private var check: CLIRequest { .init(action: "clientCheck", runID: runID) }

    private func withFields(_ fields: String) -> String { success.dropLast() + "," + fields + "}" }

    func testOnlyCanonicalUnambiguousSetupRequestPasses() throws {
        let raw = try JSONEncoder().encode(request)
        XCTAssertEqual(try CLISetupWire.decodeRequest(raw).setupOrigin, request.setupOrigin)
        let base = String(decoding: raw, as: UTF8.self)
        for extra in [#""setup\u0052untime":"curl""#, #""limit":20"#, #""method":null"#,
                      #""body":"PRIVATE""#, #""command":"PRIVATE""#, #""extra":{}"#] {
            XCTAssertThrowsError(try CLISetupWire.decodeRequest(Data((base.dropLast() + "," + extra + "}").utf8)))
        }
        for value in ["https://127.0.0.1", "https://[::1]", "https://localhost:443", "https://LOCALHOST",
                      "https://localhost/", "https://localhost:0", "https://host?private", "https://user:pw@localhost"] {
            var invalid = request
            invalid.setupOrigin = value
            XCTAssertThrowsError(try CLISetupWire.decodeRequest(JSONEncoder().encode(invalid)))
        }
        for action in ["status", "captureStop", "savedShow", "watch", "flowExplain", "runBegin", "clientRun"] {
            var invalid = request
            invalid.action = action
            XCTAssertFalse(CLISetupWire.valid(invalid))
            XCTAssertFalse(CLISavedWire.valid(invalid))
        }
    }

    func testReplyRejectsAdditionalDuplicateMixedOrContradictoryEvidence() throws {
        func decode(_ value: String) throws -> CLISetupReply {
            try CLISetupWire.decodeReply(Data(value.utf8), for: request)
        }
        XCTAssertEqual(try decode(success).clientSetup?.port, 9191)
        for (old, new) in [
            (#""version":1"#, #""version":1,"vers\u0069on":1"#),
            (#""version":1"#, #""version":1,"rows":[]"#),
            (#""version":1"#, #""version":1,"error":"denied""#),
            (#""version":1"#, #""version":true"#),
            (#""port":9191"#, #""port":9191,"p\u006frt":9191"#),
            (#""port":9191"#, #""port":9191,"password":"PRIVATE""#),
            (#""port":9191"#, #""port":null"#),
            (#""port":9191"#, #""port":65536"#),
            (#""port":9191"#, #""port":9191.5"#),
            (#""requiresPassword":true"#, #""requiresPassword":1"#),
            (#""host":"localhost""#, #""host":"localhost","host":"localhost""#),
            (#""host":"localhost""#, #""host":"other.test""#),
            (#""state":"live""#, #""state":"paused""#),
            (#""expiresIn":300"#, #""expiresIn":0"#),
            (#""expiresIn":300"#, #""expiresIn":301"#),
            (#""expiresIn":300"#, #""expiresIn":300,"field":null"#),
            (#""expiresIn":300"#, #""expiresIn":300,"captureControl":true"#),
            (#""hostInspectionActive":true"#, #""hostInspectionActive":false"#),
            ("proxyListener", "allApps"), ("6D578158", "INVALID!"),
            (":18443", ":18444"), ("curl", "node"), ("ABCDEF", "abcdef")
        ] {
            let invalid = success.replacingOccurrences(of: old, with: new)
            XCTAssertNotEqual(invalid, success)
            XCTAssertThrowsError(try decode(invalid), old)
        }
        XCTAssertThrowsError(try decode(success + String(repeating: " ", count: 4096)))
        let denied = #"{"version":1,"error":"denied","rows":[],"truncated":false}"#
        XCTAssertEqual(try decode(denied).error, "denied")
        XCTAssertThrowsError(try decode(denied.replacingOccurrences(of: "false", with: "true")))
        XCTAssertThrowsError(try decode(denied.replacingOccurrences(of: "denied", with: "PRIVATE")))
        XCTAssertThrowsError(try decode(denied.replacingOccurrences(of: "[]", with: "[{}]")))
    }

    func testObservationRequestShapesRequireExplicitOptIn() throws {
        let plan = try JSONEncoder().encode(request)
        XCTAssertEqual(try CLISetupWire.decodeRequest(plan, allowsClientChecks: true).action, request.action)
        for action in [observe, check] {
            let data = try JSONEncoder().encode(action)
            XCTAssertFalse(CLISetupWire.valid(action))
            XCTAssertThrowsError(try CLISetupWire.decodeRequest(data))
            XCTAssertTrue(CLISetupWire.valid(action, allowsClientChecks: true))
            XCTAssertEqual(try CLISetupWire.decodeRequest(data, allowsClientChecks: true).runID, runID)

            let frame = String(decoding: data, as: UTF8.self)
            for extra in [#""run\u0049D":"\#(runID)""#, #""method":null"#, #""field":"body""#, #""url":"PRIVATE""#] {
                let malformed = Data((frame.dropLast() + "," + extra + "}").utf8)
                XCTAssertThrowsError(try CLISetupWire.decodeRequest(malformed, allowsClientChecks: true), extra)
            }
            for id in [nil, runID.lowercased(), "INVALID", "{\(runID)}"] {
                var invalid = action
                invalid.runID = id
                XCTAssertFalse(CLISetupWire.valid(invalid, allowsClientChecks: true))
            }
        }
        var invalidPlan = request
        invalidPlan.runID = runID
        var invalidObserve = observe
        invalidObserve.setupRuntime = nil
        var invalidCheck = check
        invalidCheck.setupOrigin = request.setupOrigin
        for invalid in [invalidPlan, invalidObserve, invalidCheck,
                        .init(action: "clientCheck", ids: [runID], runID: runID),
                        .init(action: "clientCheck", limit: 21, runID: runID)] {
            XCTAssertThrowsError(try CLISetupWire.decodeRequest(JSONEncoder().encode(invalid), allowsClientChecks: true))
        }
    }

    func testObservationReplyRequiresDistinctCanonicalMarkerOnlyForObserve() throws {
        let frame = withFields(#""clientMarker":"\#(marker)""#)
        XCTAssertEqual(try CLISetupWire.decodeReply(Data(frame.utf8), for: observe).clientMarker, marker)
        XCTAssertThrowsError(try CLISetupWire.decodeReply(Data(frame.utf8), for: request))
        XCTAssertThrowsError(try CLISetupWire.decodeReply(Data(frame.utf8), for: check))
        XCTAssertThrowsError(try CLISetupWire.decodeReply(Data(success.utf8), for: observe))
        for change in [#""clientMarker":null"#, #""clientMarker":"\#(runID)""#, #""clientMarker":"\#(marker.lowercased())""#,
                       #""clientMarker":"\#(marker)","client\u004darker":"\#(marker)""#,
                       #""clientMarker":"\#(marker)","clientCheck":null"#] {
            XCTAssertThrowsError(try CLISetupWire.decodeReply(Data(withFields(change).utf8), for: observe), change)
        }
        let denied = #"{"version":1,"error":"denied","rows":[],"truncated":false}"#
        for action in [observe, check] {
            XCTAssertEqual(try CLISetupWire.decodeReply(Data(denied.utf8), for: action).error, "denied")
            let mixed = denied.dropLast() + #","clientCheck":null}"#
            XCTAssertThrowsError(try CLISetupWire.decodeReply(Data(mixed.utf8), for: action))
        }
    }

    func testCheckReplyUsesClosedStateSpecificEvidence() throws {
        func frame(_ fields: String) -> String { withFields(#""clientCheck":{\#(fields)}"#) }
        func decode(_ frame: String) throws -> CLIClientCheck {
            let reply = try CLISetupWire.decodeReply(Data(frame.utf8), for: check)
            return try XCTUnwrap(reply.clientCheck)
        }
        let id = #""id":"\#(runID)""#
        for state in ["unobserved", "pending", "ambiguous", "incomplete", "opaque", "failed"] {
            let fields = id + #","state":"\#(state)""#
            XCTAssertEqual(try decode(frame(fields)), CLIClientCheck(id: runID, state: state))
            XCTAssertThrowsError(try decode(frame(fields + #","mocked":false"#)), state)
            XCTAssertThrowsError(try decode(frame(fields + #","status":null"#)), state)
        }
        let decoded = frame(id + #","state":"decoded","status":422,"mocked":true,"mapped":false,"streamed":false"#)
        XCTAssertEqual(try decode(decoded), CLIClientCheck(id: runID, state: "decoded", status: 422,
                                                          mocked: true, mapped: false, streamed: false))
        XCTAssertThrowsError(try decode(success))
        XCTAssertThrowsError(try CLISetupWire.decodeReply(Data(decoded.utf8), for: request))
        XCTAssertThrowsError(try CLISetupWire.decodeReply(Data(decoded.utf8), for: observe))
        for (old, new) in [
            (runID, marker), (runID, runID.lowercased()), ("decoded", "opaque"), ("decoded", "other"),
            (#","status":422"#, ""), ("422", "99"), ("422", "600"), ("422", "422.5"),
            (#""mocked":true"#, #""mocked":1"#), (#""mocked":true"#, #""mocked":null"#),
            (#""mocked":true"#, #""mocked":true,"moc\u006bed":true"#),
            (#","mapped":false"#, ""), (#","streamed":false"#, ""),
            (#""streamed":false"#, #""streamed":false,"body":"PRIVATE""#),
            (#""version":1"#, #""version":1,"clientMarker":null"#),
            ("https://localhost:18443", "https://other.test"), ("https://localhost:18443", "https://LOCALHOST:18443"),
            (#""runtime":"curl""#, #""runtime":"other""#)
        ] {
            XCTAssertThrowsError(try decode(decoded.replacingOccurrences(of: old, with: new)), old)
        }
    }

    @MainActor
    func testTransportEnforcesObservationOptInBeforeDispatch() async throws {
        let base = try CLISetupWire.decodeReply(Data(success.utf8), for: request)
        let checkID = runID
        let expectedMarker = marker
        for enabled in [false, true] {
            var dispatched: [String] = []
            let transport = try CLITransport(allowsClientChecks: enabled, setupHandler: { action in
                dispatched.append(action.action)
                var reply = base
                if action.action == "clientSetupObserve" { reply.clientMarker = expectedMarker }
                if action.action == "clientCheck" { reply.clientCheck = .init(id: checkID, state: "pending") }
                return reply
            })
            defer { transport.stop() }
            let grant = try CLITransport.readGrant(transport.grantPath)
            for action in [request, observe, check] {
                let reply = try await Task.detached { try CLITransport.callSetup(action, grant: grant) }.value
                let allowed = enabled || action.action == request.action
                XCTAssertEqual(reply.error, allowed ? nil : "denied")
                XCTAssertEqual(reply.clientMarker, enabled && action.action == observe.action ? marker : nil)
                XCTAssertEqual(reply.clientCheck?.id, enabled && action.action == check.action ? runID : nil)
            }
            XCTAssertEqual(dispatched, enabled ? [request.action, observe.action, check.action] : [request.action])
        }
    }
}
