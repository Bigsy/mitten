import Foundation
import Observation
import XCTest
@testable import Mitten

@MainActor
final class CLIExpiryTests: XCTestCase {
    private let host = "api.parcel.test"

    private func session() -> CaptureSession {
        let defaults = scratchDefaults()
        defaults.set(true, forKey: CaptureSession.captureOffKey)
        return CaptureSession(defaults: defaults, savedRuleStore: nil)
    }

    private func parcel(lifetime: Duration) throws -> (CaptureSession, CLIInspector) {
        let capture = session()
        try capture.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: capture, host: host, allowsError: true, lifetime: lifetime)
        return (capture, try XCTUnwrap(capture.cliAccess))
    }

    // Deliberately occupy the main actor without adding a thread or letting expiry tasks run.
    // The wait extends past a deadline measured AFTER grant creation, so no exact wake time is assumed.
    private func blockPastLifetime(_ lifetime: Duration) {
        let end = ContinuousClock.now + lifetime
        let parts = lifetime.components
        Thread.sleep(forTimeInterval: Double(parts.seconds) + Double(parts.attoseconds) / 1e18 + 0.01)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now, end)
    }

    private func assertRemoved(_ access: CLIInspector, in capture: CaptureSession,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(capture.cliAccess, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: access.grantPath), file: file, line: line)
        let socket = URL(fileURLWithPath: access.grantPath).deletingLastPathComponent().appending(path: "socket")
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path), file: file, line: line)
    }

    private func status() -> CLIStatus {
        CLIStatus(host: host, state: "live", session: "fixture", mode: "project", field: nil,
                  expiresIn: 1, tlsFailure: nil)
    }

    func testIdleGrantRemovesFileSocketOfferAndReadersWithoutRequests() async throws {
        let (capture, access) = try parcel(lifetime: .seconds(1))
        defer { capture.stop() }
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        XCTAssertNil(access.reply(.init(action: "offer", ids: [alias], operationID: UUID().uuidString)).error)
        let target = try XCTUnwrap(access.offers.pending)
        let readerExpired = expectation(description: "idle offer reader invalidated")
        _ = access.offers.observeReads(for: target, isCurrent: { access.offeredFlow(target) != nil },
                                      invalidate: { readerExpired.fulfill() })
        let grantExpired = expectation(description: "idle grant removed")
        withObservationTracking { _ = capture.cliAccess } onChange: { grantExpired.fulfill() }

        // Completion notifications, with a watchdog only; no requests or polling drive cleanup.
        await fulfillment(of: [grantExpired, readerExpired], timeout: 5)
        assertRemoved(access, in: capture)
        XCTAssertNil(access.offers.pending)
        XCTAssertNil(access.offeredFlow(target))
        XCTAssertEqual(access.reply(.init(action: "status")).error, "staleSession")
    }

    func testEveryReplyClassFailsClosedBeforeDelayedTimerCanRun() throws {
        let alias = UUID().uuidString
        let operation = UUID().uuidString
        let run = UUID().uuidString
        let requests = [
            CLIRequest(action: "status"), .init(action: "list"), .init(action: "watch"),
            .init(action: CLIRequest.FilterAction.list.rawValue, method: "POST"),
            .init(action: CLIRequest.FilterAction.watch.rawValue, method: "POST"),
            .init(action: "show", ids: [alias]), .init(action: "diff", ids: [alias, alias]),
            .init(action: "body", ids: [alias], field: "error"),
            .init(action: "offer", ids: [alias], operationID: operation),
            .init(action: "runBegin", timeoutSeconds: 30), .init(action: "runEnd", runID: run),
            .init(action: "runCancel", runID: run), .init(action: "runList", runID: run),
            .init(action: "captureStart", operationID: operation),
            .init(action: "capturePause", operationID: operation),
            .init(action: "captureResume", operationID: operation),
            .init(action: "captureStop", operationID: operation),
            .init(action: "captureResult", operationID: operation), .init(action: "invalid")
        ]
        // Recreate the grant for each request: the first expired reply revokes it synchronously.
        for request in requests {
            let lifetime = Duration.milliseconds(10)
            let (capture, access) = try parcel(lifetime: lifetime)
            defer { capture.stop() }
            blockPastLifetime(lifetime)
            let reply = access.reply(request)
            XCTAssertEqual(reply.error, "expired", request.action)
            XCTAssertNil(reply.scope, request.action)
            XCTAssertTrue(reply.rows.isEmpty, request.action)
            XCTAssertNil(reply.value, request.action)
            XCTAssertNil(reply.run, request.action)
            XCTAssertNil(reply.operation, request.action)
            XCTAssertNil(reply.offer, request.action)
            assertRemoved(access, in: capture)
        }
    }

    func testExpiredStatusWritesTerminalDenialBeforeClosingTheSocket() async throws {
        let lifetime = Duration.milliseconds(30)
        let (capture, access) = try parcel(lifetime: lifetime)
        defer { capture.stop() }
        access.delayExpiryCleanupForTesting()
        let grant = try CLITransport.readGrant(access.grantPath)
        blockPastLifetime(lifetime)

        let reply = try await offMain { try CLITransport.call(.init(action: "status"), grant: grant) }
        XCTAssertEqual(reply.error, "expired")
        XCTAssertNil(reply.scope)
        XCTAssertTrue(reply.rows.isEmpty)
        assertRemoved(access, in: capture)
    }

    func testStaleWebSocketGrantWritesDenialBeforeClosingTheSocket() async throws {
        let capture = session()
        defer { capture.stop() }
        let socket = try EventSocket()
        let id = capture.startForTesting(socket: socket)
        capture.receiveForTesting([.init(sessionID: id, type: .ready)])
        try CLIInspector.startWebSockets(capture: capture, host: host, permissions: .init())
        let access = try XCTUnwrap(capture.cliAccess)
        let grant = try CLITransport.readGrant(access.grantPath)
        capture.listenerCommandInFlight = true
        XCTAssertTrue(capture.cliAccess === access)

        let reply = try await offMain { try CLITransport.callWebSocket(.init(action: .list), grant: grant) }
        XCTAssertEqual(reply.error, "staleSession")
        XCTAssertNil(reply.scope)
        XCTAssertTrue(reply.connections.isEmpty)
        assertRemoved(access, in: capture)
    }

    func testLiveObservationAndOfferResolutionCutOffWhileMainActorIsBlocked() throws {
        let capture = session()
        defer { capture.stop() }
        let socket = try EventSocket()
        let id = capture.startForTesting(socket: socket)
        capture.receiveForTesting([.init(sessionID: id, type: .ready)])
        XCTAssertEqual(capture.phase, .live)
        let lifetime = Duration.milliseconds(100)
        try CLIInspector.start(capture: capture, host: host, allowsError: false, lifetime: lifetime)
        let access = try XCTUnwrap(capture.cliAccess)
        capture.receiveForTesting([.init(sessionID: id, type: .request, flowID: "before", method: "GET",
                                        url: "https://api.parcel.test/")])
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        XCTAssertNil(access.reply(.init(action: "offer", ids: [alias], operationID: UUID().uuidString)).error)
        let target = try XCTUnwrap(access.offers.pending)
        XCTAssertNotNil(access.offeredFlow(target))
        XCTAssertEqual(access.recordedRowCountForTesting, 1)

        blockPastLifetime(lifetime)
        // No await has allowed timer cleanup. The pending reference may remain, but cannot resolve.
        XCTAssertTrue(capture.cliAccess === access)
        XCTAssertNotNil(access.offers.pending)
        XCTAssertFalse(access.offers.isCurrent(target))
        XCTAssertNil(access.offeredFlow(target))
        capture.receiveForTesting([.init(sessionID: id, type: .request, flowID: "after", method: "GET",
                                        url: "https://api.parcel.test/")])
        XCTAssertNotNil(capture.store.flows["after"]) // The user's capture keeps running.
        XCTAssertEqual(access.recordedRowCountForTesting, 1)
        XCTAssertEqual(access.reply(.init(action: "status")).error, "expired")
        assertRemoved(access, in: capture)
        XCTAssertEqual(capture.phase, .live)
    }

    func testOfferOwnDeadlineCutsOffBeforeItsGrantAndCleansUpOnResumption() async throws {
        let (capture, access) = try parcel(lifetime: .seconds(30))
        defer { capture.stop() }
        let row = try XCTUnwrap(access.reply(.init(action: "list")).rows.first)
        let source = try XCTUnwrap(capture.store.order.first { capture.store.flows[$0]?.status == row.status })
        // An independently short offer exercises the 60-second offer cutoff without waiting a minute.
        let lifetime = Duration.milliseconds(50)
        XCTAssertTrue(access.offers.accept(id: UUID(), alias: row.id, source: source,
                                           window: capture.windowGeneration,
                                           presentation: try XCTUnwrap(capture.store.presentationID),
                                           deadline: .now + lifetime))
        let target = try XCTUnwrap(access.offers.pending)
        XCTAssertNotNil(access.offeredFlow(target))
        let cleared = expectation(description: "offer clears on actor resumption")
        withObservationTracking { _ = access.offers.pending } onChange: { cleared.fulfill() }
        blockPastLifetime(lifetime)
        XCTAssertNotNil(access.offers.pending)
        XCTAssertNil(access.offeredFlow(target))
        XCTAssertNil(access.reply(.init(action: "status")).error)
        await fulfillment(of: [cleared], timeout: 5)
        XCTAssertNil(access.offers.pending)
        XCTAssertTrue(capture.cliAccess === access)
    }

    func testObservationOwnDeadlineFreezesMetadataBeforeDelayedTimerRuns() throws {
        let lifetime = Duration.milliseconds(50)
        let observation = CLIRunObservation(origin: .init(port: 31443), deadline: .now + lifetime)
        let ready = observation.readiness(at: .now)
        let marker = try XCTUnwrap(ready.marker)
        func event(_ id: String) -> FlowEvent {
            .init(sessionID: "fixture", type: .request, flowID: id, method: "GET", url: "https://127.0.0.1:31443/",
                  request: MessageSnapshot(headers: [Header("X-Mitten-Run", marker)]))
        }
        func flow(_ id: String) -> TrafficFlow {
            var flow = TrafficFlow(id: id)
            flow.apply(event(id), origin: nil)
            return flow
        }
        observation.observe(flow("before"), event: event("before"), inserted: true)
        blockPastLifetime(lifetime)
        observation.observe(flow("after"), event: event("after"), inserted: true)
        let frozen = observation.list(scope: status())
        XCTAssertEqual(frozen.rows.count, 1)
        XCTAssertEqual(frozen.run?.matched, 1)
        XCTAssertEqual(frozen.run?.state, "partial")
        XCTAssertTrue(frozen.run?.reasons.contains("timeout") == true)
    }

    func testIdleControlledCaptureExpiresAndRequestsStopWithoutCLIRequests() async throws {
        try await controlledExpiry(blockActor: false, requestAfterDeadline: false)
    }

    func testControlledCaptureStopsOnResumptionAfterBlockedMainActor() async throws {
        try await controlledExpiry(blockActor: true, requestAfterDeadline: false)
    }

    func testExpiredControlRequestRevokesAndStopsBeforeTimerRuns() async throws {
        try await controlledExpiry(blockActor: true, requestAfterDeadline: true)
    }

    private func controlledExpiry(blockActor: Bool, requestAfterDeadline: Bool) async throws {
        let capture = session()
        defer { capture.stop() }
        let socket = try EventSocket()
        // Hold preparation so this fixture never launches an engine. Attach the synthetic engine below.
        var release: CheckedContinuation<(socket: EventSocket, policy: CapturePolicyDocument)?, Never>?
        let preparing = expectation(description: "synthetic preparation entered")
        capture.prepareCLIEngineForTesting = { _ in
            await withCheckedContinuation { release = $0; preparing.fulfill() }
        }
        let lifetime = Duration.seconds(1)
        try CLIInspector.startControl(capture: capture, host: host, allowsError: false, lifetime: lifetime)
        let access = try XCTUnwrap(capture.cliAccess)
        let start = CLIRequest(action: "captureStart", operationID: UUID().uuidString)
        XCTAssertEqual(access.reply(start).operation?.state, "pending")
        let run = try XCTUnwrap(capture.run)
        capture.attachTestEngine(to: run, socket: socket, bodies: nil, policy: .empty())
        capture.receiveForTesting([.init(sessionID: run.id, type: .ready)])
        XCTAssertEqual(access.reply(.init(action: "status")).scope?.state, "live")
        let expired = expectation(description: "control grant removed")
        withObservationTracking { _ = capture.cliAccess } onChange: { expired.fulfill() }
        if blockActor {
            blockPastLifetime(lifetime)
            XCTAssertFalse(run.ended) // Timer cannot stop capture while its actor is occupied.
            XCTAssertFalse(access.canCommitControlStart(run, in: capture))
            if requestAfterDeadline {
                let reply = access.reply(.init(action: "captureStop", operationID: UUID().uuidString))
                XCTAssertEqual(reply.error, "expired")
                XCTAssertNil(reply.operation)
                XCTAssertTrue(run.ended)
            }
        }
        await fulfillment(of: [preparing, expired], timeout: 5)
        assertRemoved(access, in: capture)
        XCTAssertTrue(run.ended)
        XCTAssertNil(capture.currentPolicy)
        XCTAssertEqual(access.reply(start).error, "staleSession")
        // Let the original preparation return late: it must neither attach nor restart.
        release?.resume(returning: (socket, .empty()))
        release = nil
        await capture.waitForStop(run)
        XCTAssertNil(capture.run)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(capture.allAppsStarts.count, 1)
    }
}
