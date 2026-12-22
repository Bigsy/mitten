import Foundation
import XCTest
@testable import Mitten

/// Live capture helpers shared by the capture test classes. It holds no tests of its own.
@MainActor
class LiveCaptureTestCase: XCTestCase {
    func liveAllApps(policy: CapturePolicyDocument = .empty(), heartbeat: Bool = false,
                                 store: FlowStore? = nil, bodies: BodySpool? = nil,
                                 ruleStore: SavedRuleStore? = try? SavedRuleStore(),
                                 defaults: UserDefaults = .standard, scopedLocalhost: Bool = false,
                                 watchedPorts: Bool = false)
        async throws -> (CaptureSession, FakeEngine, String, EventSocket) {
        let capture = CaptureSession(store: store, defaults: defaults, savedRuleStore: ruleStore)
        let socket = try EventSocket()
        let id = capture.startForTesting(.allApps(policy: policy, heartbeat: heartbeat), socket: socket, bodies: bodies)
        let engine = try FakeEngine(path: socket.path, receiveTimeout: 12)
        engine.send(WireLine.ready(id, #","spool":2,"scopedLocalhost":\#(scopedLocalhost),"watchedPorts":\#(watchedPorts)"#))
        await eventually("capture to go live", timeout: .seconds(2)) { capture.phase == .live }
        return (capture, engine, id, socket)
    }

    static let parcel = PolicyGrant(app: "bundle:com.example.Parcel",
        roots: ["/Applications/Parcel.app"], binding: "ABCDE12345",
        developmentCode: .init(path: "/Applications/Parcel.app/Contents/MacOS/Parcel", cdHash: String(repeating: "a", count: 40)))

    static func developmentPolicy() -> CapturePolicyDocument {
        CapturePolicyDocument(revision: 1, apps: [parcel], httpsApps: [parcel.app], development: true)
    }

    func temporaryRuleStore() -> SavedRuleStore {
        let directory = FileManager.default.temporaryDirectory.appending(path: "mitten-saved-rules-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try! SavedRuleStore(supportDirectory: directory, keys: ScratchRuleKey())
    }

    func parcelRule() -> SavedRule {
        var rule = SavedRule(app: Self.parcel.app,
            match: .exact(method: "POST", url: "https://localhost:8443/v1/orders?marker=development&escape=%2F"),
            action: .mock(reply: .init(status: 503, headers: [], body: "")))
        rule.enabled = true
        rule.rememberDestination("127.0.0.1:8443")
        return rule
    }
}
