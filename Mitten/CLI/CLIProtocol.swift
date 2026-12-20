import Foundation

/// Existing grants are read-only. Only a separate, single-session grant can
/// control capture. Engine identifiers and raw flows stay inside the app.
struct CLIRequest: Codable, Sendable {
    var version = 1
    var action: String
    var ids: [String] = []
    var status: String? = nil
    var method: String? = nil
    var state: String? = nil
    var flag: String? = nil
    var limit: Int = 20
    var cursor: Int? = nil
    var field: String? = nil
    var runID: String? = nil
    var timeoutSeconds: Int? = nil
    var operationID: String? = nil
    var setupOrigin: String? = nil
    var setupRuntime: String? = nil

    // An older v1 decoder can ignore optional fields. Distinct actions make it reject these queries.
    enum FilterAction: String {
        case list = "listFiltered"
        case watch = "watchFiltered"
        case flagList = "listFlagged"
        case flagWatch = "watchFlagged"

        var isWatch: Bool { self == .watch || self == .flagWatch }
        var requiresFlag: Bool { self == .flagList || self == .flagWatch }
    }

    var filterAction: FilterAction? { FilterAction(rawValue: action) }

    func matches(_ row: CLIRow) -> Bool {
        guard method == nil || method == row.method, state == nil || state == row.state else { return false }
        switch flag {
        case nil: break
        case "mocked": guard row.mocked else { return false }
        case "mapped": guard row.mapped else { return false }
        case "streamed": guard row.streamed else { return false }
        default: return false
        }
        guard let status else { return true }
        guard let code = row.status else { return false }
        return status == String(code) || status == "\(code / 100)xx"
    }
}

struct CLIReply: Codable, Sendable {
    static let journalCapacity = 256
    var version = 1
    var error: String? = nil
    var scope: CLIStatus? = nil
    var rows: [CLIRow] = []
    var cursor: Int? = nil
    var value: String? = nil
    var truncated = false
    var run: CLIRunSummary? = nil
    var operation: CLICaptureOperation? = nil
    var offer: CLIOfferReceipt? = nil
    var explanation: CLIExplanation? = nil
}

/// Fixed classifications only. Conversion from retained capture evidence belongs to the server.
struct CLIExplanation: Codable, Equatable, Sendable {
    enum Phase: String, Codable, CaseIterable, Sendable { case request, response }
    enum Action: String, Codable, CaseIterable, Sendable { case mock, mapRemote, breakpoint, rewrite }
    enum Outcome: String, Codable, CaseIterable, Sendable {
        case prepared, unavailable, routed, rejected, failed
        case held, continued, aborted, timedOut, revoked, clientClosed, stopped, stoppedAborted
        case rewritten, skipped
    }

    struct Decision: Codable, Equatable, Sendable {
        let phase: Phase
        let action: Action
        let outcome: Outcome

        var isValid: Bool {
            switch outcome {
            case .rewritten, .skipped: return action == .rewrite
            case .prepared, .unavailable: return action == .mock && phase == .request
            case .routed, .rejected, .failed: return action == .mapRemote && phase == .request
            case .held, .continued, .aborted, .timedOut, .revoked, .clientClosed, .stopped, .stoppedAborted:
                return action == .breakpoint
            }
        }
    }

    struct HoldQueue: Codable, Equatable, Sendable {
        enum State: String, Codable, Sendable { case observed, unavailable }
        let state: State
        let phases: [Phase]?
    }

    let decisions: [Decision]
    let holdQueue: HoldQueue

    var isValid: Bool {
        guard decisions.count <= 2, decisions.allSatisfy(\.isValid),
              Self.ordered(decisions.map(\.phase)) else { return false }
        switch holdQueue.state {
        case .observed: return holdQueue.phases.map(Self.ordered) ?? false
        case .unavailable: return holdQueue.phases == nil
        }
    }

    private static func ordered(_ phases: [Phase]) -> Bool {
        phases.isEmpty || phases == [.request] || phases == [.response] || phases == [.request, .response]
    }
}

struct CLIStatus: Codable, Sendable {
    var supportsCaptureControl: Bool { mode == "allApps" || mode == "proxyListener" }
    let host: String
    let state: String
    let session: String
    let mode: String
    let field: String?
    let expiresIn: Int
    let tlsFailure: String?
    var hostInspectionActive: Bool? = nil
    var runOrigin: String? = nil
    var captureControl: Bool? = nil
}

struct CLIRow: Codable, Equatable, Sendable {
    static let httpMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "CONNECT", "TRACE"]
    static let filterMethods = httpMethods.union(["TLS", "OTHER"])
    static let listStates: Set<String> = ["pending", "decoded", "failed", "opaque", "opaqueClosed", "opaqueError"]
    static let filterFlags: Set<String> = ["mocked", "mapped", "streamed"]

    let id: String
    let method: String
    var state: String
    let status: Int?
    let milliseconds: Double?
    let app: String?
    let mocked: Bool
    let mapped: Bool
    let streamed: Bool
    var sequence: Int = 0
    var replayOf: String? = nil
}

struct CLIRunSummary: Codable, Equatable, Sendable {
    let id: String
    let state: String
    var marker: String? = nil
    var expiresIn: Int? = nil
    var matched: Int = 0
    var pending: Int = 0
    var reasons: [String] = []
}

struct CLICaptureOperation: Codable, Equatable, Sendable {
    let id: String
    let action: String
    let state: String
}

/// Acknowledges an offer, never whether the user opened it.
struct CLIOfferReceipt: Codable, Equatable, Sendable {
    let id: String
    let state: String
}
