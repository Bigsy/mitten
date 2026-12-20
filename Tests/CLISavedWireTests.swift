import Foundation
import XCTest
@testable import Mitten

final class CLISavedWireTests: XCTestCase {
    static let first = "217C92F7-9879-4CA8-824C-59569A7474E9"
    static let second = "ECDA28B7-F866-4469-977A-B8365CD3143F"
    static let scope = CLISavedScope(host: "example.test", state: "offline", session: first,
                                    mode: "savedCapture", expiresIn: 300)
    static let raw = """
        {"version":1,"scope":{"host":"example.test","state":"offline","session":"217C92F7-9879-4CA8-824C-59569A7474E9","mode":"savedCapture","expiresIn":300},"rows":[{"id":"217C92F7-9879-4CA8-824C-59569A7474E9","method":"POST","state":"decoded","status":422,"milliseconds":12.5,"sequence":1}],"truncated":false}
        """

    func testSavedRequestRawAndTypedValidation() throws {
        let request = CLIRequest(action: "savedList", status: "4xx", method: "POST", state: "failed", limit: 100)
        XCTAssertTrue(CLISavedWire.valid(request))
        XCTAssertEqual(try CLISavedWire.decodeRequest(JSONEncoder().encode(request)).method, "POST")
        for action in ["savedStatus", "savedList", "savedShow", "savedDiff"] {
            let ids = action == "savedShow" ? [Self.first] : action == "savedDiff" ? [Self.first, Self.second] : []
            let value = CLIRequest(action: action, ids: ids)
            XCTAssertTrue(CLISavedWire.valid(value))
            let data = try JSONEncoder().encode(value)
            let base = try XCTUnwrap(String(data: data, encoding: .utf8))
            for suffix in [",\"version\":1", ",\"action\":\"\(action)\"", ",\"limit\":20", ",\"ids\":[]",
                           ",\"unknown\":true", ",\"field\":null", ",\"cursor\":0", ",\"flag\":\"mocked\"",
                           ",\"runID\":\"\(Self.first)\"", ",\"timeoutSeconds\":1", ",\"operationID\":\"\(Self.first)\""] {
                XCTAssertThrowsError(try CLISavedWire.decodeRequest(Data((String(base.dropLast()) + suffix + "}").utf8)))
            }
        }
        let base = "{\"version\":1,\"action\":\"savedList\",\"ids\":[],\"limit\":20}"
        for (token, replacement) in [("\"version\":1", "\"version\":true"), ("\"limit\":20", "\"limit\":true"),
                                     ("\"limit\":20", "\"limit\":1.5"), ("\"limit\":20", "\"limit\":0"),
                                     ("\"limit\":20", "\"limit\":101"), ("\"ids\":[]", "\"ids\":[null]"),
                                     ("\"ids\":[]", "\"ids\":[true]"), ("\"ids\":[]", "\"ids\":null"),
                                     ("\"action\":\"savedList\"", "\"action\":null"),
                                     ("\"version\":1", "\"version\":1,\"vers\\u0069on\":1")] {
            XCTAssertThrowsError(try CLISavedWire.decodeRequest(Data(base.replacingOccurrences(of: token, with: replacement).utf8)))
        }
        for status in ["100", "599", "1xx", "5xx"] { XCTAssertTrue(CLISavedWire.validStatus(status)) }
        for status in ["600", "999", "6xx", "099", "+422", "422 ", "４２２"] { XCTAssertFalse(CLISavedWire.validStatus(status)) }
        for action in ["savedStatus", "savedShow", "savedDiff"] {
            var value = CLIRequest(action: action)
            value.status = "4xx"
            XCTAssertFalse(CLISavedWire.valid(value))
        }
    }

    func testClosedReplyRejectsDuplicatesNullsUnknownKeysAndWrongTypes() throws {
        let request = CLIRequest(action: "savedShow", ids: [Self.first])
        func validate(_ raw: String) throws { _ = try CLISavedWire.validateReply(Data(raw.utf8), for: request) }
        try validate(Self.raw)
        for token in ["\"version\":1", "\"host\":\"example.test\"", "\"status\":422"] {
            XCTAssertThrowsError(try validate(Self.raw.replacingOccurrences(of: token, with: token + "," + token)))
            XCTAssertThrowsError(try validate(Self.raw.replacingOccurrences(of: token, with: token + ",\"PRIVATE-UNKNOWN\":\"PRIVATE-CANARY\"")))
            let key = String(token.prefix(through: token.firstIndex(of: ":")!))
            XCTAssertThrowsError(try validate(Self.raw.replacingOccurrences(of: token, with: key + "null")))
        }
        for (token, replacement) in [("\"version\":1", "\"version\":true"), ("\"version\":1", "\"version\":2"),
                                     ("\"truncated\":false", "\"truncated\":0"), ("\"expiresIn\":300", "\"expiresIn\":true"),
                                     ("\"expiresIn\":300", "\"expiresIn\":301"), ("\"expiresIn\":300", "\"expiresIn\":1.5"),
                                     ("\"status\":422", "\"status\":true"), ("\"status\":422", "\"status\":99"),
                                     ("\"sequence\":1", "\"sequence\":false"), ("\"sequence\":1", "\"sequence\":5001"),
                                     ("\"milliseconds\":12.5", "\"milliseconds\":true"), ("\"milliseconds\":12.5", "\"milliseconds\":-1"),
                                     ("\"milliseconds\":12.5", "\"milliseconds\":1e999"), ("\"host\":\"example.test\"", "\"host\":\"EXAMPLE.test\""),
                                     ("\"mode\":\"savedCapture\"", "\"mode\":\"parcel\""), ("\"state\":\"offline\"", "\"state\":\"live\""),
                                     ("\"method\":\"POST\"", "\"method\":\"PRIVATE-METHOD\""), ("\"method\":\"POST\"", "\"method\":\"TLS\""),
                                     ("\"state\":\"decoded\"", "\"state\":\"pending\""), ("\"state\":\"decoded\"", "\"state\":\"interrupted\""),
                                     ("\"version\":1", "\"version\":1,\"vers\\u0069on\":1")] {
            XCTAssertThrowsError(try validate(Self.raw.replacingOccurrences(of: token, with: replacement)))
        }
        for field in ["app", "mocked", "mapped", "streamed", "replayOf", "timestamp", "reason"] {
            XCTAssertThrowsError(try validate(Self.raw.replacingOccurrences(of: "\"sequence\":1", with: "\"sequence\":1,\"\(field)\":null")))
        }
        for field in ["field", "tlsFailure", "hostInspectionActive", "runOrigin", "captureControl", "source"] {
            XCTAssertThrowsError(try validate(Self.raw.replacingOccurrences(of: "\"expiresIn\":300", with: "\"expiresIn\":300,\"\(field)\":null")))
        }
        for field in ["cursor", "value", "explanation", "offer", "operation", "diagnostics", "run", "error"] {
            XCTAssertThrowsError(try validate(String(Self.raw.dropLast()) + ",\"\(field)\":null}"))
        }
    }

    func testOutcomesCardinalityAliasesOrderFiltersAndErrors() throws {
        func row(_ id: String = Self.first, _ sequence: Int = 1, method: String = "POST", state: String = "decoded",
                 status: Int? = 422, milliseconds: Double? = 1) -> CLISavedRow {
            CLISavedRow(id: id, method: method, state: state, status: status, milliseconds: milliseconds, sequence: sequence)
        }
        func check(_ rows: [CLISavedRow], _ request: CLIRequest = CLIRequest(action: "savedList"),
                   truncated: Bool = false, valid: Bool = true) throws {
            let data = try JSONEncoder().encode(CLISavedReply(scope: Self.scope, rows: rows, truncated: truncated))
            if valid { XCTAssertNoThrow(try CLISavedWire.validateReply(data, for: request)) }
            else { XCTAssertThrowsError(try CLISavedWire.validateReply(data, for: request)) }
        }
        for status in [100, 599, 600, 999] { try check([row(status: status)]) }
        for state in ["decoded", "failed", "interrupted"] {
            try check([row(state: state, milliseconds: state == "interrupted" ? nil : 1)])
        }
        for state in ["opaqueEnded", "opaqueClosed", "opaqueError"] {
            try check([row(method: "TLS", state: state, status: nil, milliseconds: state == "opaqueEnded" ? nil : 1)])
            try check([row(method: "TLS", state: state)], valid: false)
        }
        try check([row(status: nil)], valid: false)
        try check([row(state: "failed", status: nil)])
        try check([row(state: "interrupted", status: nil, milliseconds: nil)])
        try check([row(), row(Self.second, 2)], valid: false)
        try check([row(Self.second, 2), row()])
        try check([row(), row(Self.first.lowercased(), 2)], valid: false)
        try check([row(), row(Self.second)], valid: false)
        try check([row()], CLIRequest(action: "savedList", method: "GET"), valid: false)
        try check([row()], CLIRequest(action: "savedList", status: "5xx"), valid: false)
        try check([row()], CLIRequest(action: "savedList", state: "failed"), valid: false)
        try check([row()], CLIRequest(action: "savedList", status: "4xx", method: "POST", state: "decoded"))
        try check([], CLIRequest(action: "savedList", limit: 1), truncated: true, valid: false)
        try check([row()], CLIRequest(action: "savedList", limit: 1), truncated: true, valid: false)
        try check([row(Self.second, 2)], CLIRequest(action: "savedList", limit: 1), truncated: true)
        try check([row(Self.second, 2)], valid: false)
        try check([row(Self.second, 3), row()], valid: false)
        try check([row(Self.second, 5), row(Self.first, 2)], CLIRequest(action: "savedList", method: "POST"))
        try check([row(Self.second, 5), row(Self.first, 2)], CLIRequest(action: "savedList", method: "POST", limit: 2), truncated: true)
        try check([row()], CLIRequest(action: "savedList", method: "POST", limit: 1), truncated: true, valid: false)
        try check([row(), row(Self.second, 2)], CLIRequest(action: "savedDiff", ids: [Self.first.lowercased(), Self.second]))
        try check([row(), row(Self.second, 2)], CLIRequest(action: "savedDiff", ids: [Self.second, Self.first]), valid: false)
        try check([row(), row()], CLIRequest(action: "savedDiff", ids: [Self.first, Self.first]))
        try check([row()], CLIRequest(action: "savedStatus"), valid: false)
        try check([], CLIRequest(action: "savedStatus"))
        try check([], CLIRequest(action: "savedShow", ids: [Self.first]), valid: false)
        let show = CLIRequest(action: "savedShow", ids: [Self.first])
        for error in ["denied", "expired", "staleSession", "notFound", "invalidRequest", "unsupportedVersion", "oversized"] {
            let data = try JSONEncoder().encode(CLISavedReply(error: error))
            XCTAssertEqual(try CLISavedWire.validateReply(data, for: show).error, error)
            XCTAssertThrowsError(try CLISavedWire.validateReply(JSONEncoder().encode(CLISavedReply(error: error, scope: Self.scope)), for: show))
        }
        for error in ["PRIVATE-ERROR", "cursorLost", "staleRun", "captureUnavailable"] {
            XCTAssertThrowsError(try CLISavedWire.validateReply(JSONEncoder().encode(CLISavedReply(error: error)), for: show))
        }
    }
}
