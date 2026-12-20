import Foundation
import Security
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class CLIRunObservationTests: LiveCaptureTestCase {
    func testAbruptExitDeliversHeldMarkedPrefixBeforeRevokingObservation() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        _ = try await ready(capture, engine, session)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let run = try runSummary(grant)
        let marker = try XCTUnwrap(run.marker)
        let socket = try XCTUnwrap(capture.run?.socket)
        let current = try XCTUnwrap(capture.run)
        let prefix = try wire([request(session, "final", marker: marker), response(session, "final")])
        let probe = try await holdDelivery(on: socket, engine: engine, session: session, prefix: prefix)
        _ = try runSummary(grant, "runEnd", id: run.id)
        await eventually { socket.isInputFenceSuspendedForTesting }
        var final: CLIReply?
        // The first delivery keeps its captured ACK hook. This hook observes the final prefix
        // after its fence completion and deliberately never acknowledges that final delivery.
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: { _ in
            final = grant.reply(.init(action: "runList", runID: run.id))
        }, observe: { _ in }))
        await capture.childExited(current)
        await eventually { capture.phase == .idle }
        XCTAssertNil(final?.error)
        XCTAssertEqual(final?.rows.map(\.status), [422])
        XCTAssertEqual(final?.run?.matched, 1)
        XCTAssertEqual(final?.run?.pending, 0)
        XCTAssertNil(capture.cliAccess)
        XCTAssertEqual(grant.reply(.init(action: "status")).error, "staleSession")
        probe.acknowledge?()
    }

    private let origin = "https://127.0.0.1:31443"
    private let secret = "DO-NOT-LEAK"

    private func project(store: FlowStore? = nil, https: Bool = true, compose: Bool = false)
        throws -> (CaptureSession, FakeEngine, String) {
        let capture = CaptureSession(store: store, defaults: scratchDefaults(), savedRuleStore: nil)
        let ca: URL?
        if https {
            var anchors: CFArray?
            XCTAssertEqual(SecTrustCopyAnchorCertificates(&anchors), errSecSuccess)
            let certificate = try XCTUnwrap((anchors as? [SecCertificate])?.first)
            let path = try makeTemporaryDirectory(mode: 0o700).appending(path: "upstream.der")
            try (SecCertificateCopyData(certificate) as Data).write(to: path)
            ca = path
        } else { ca = nil }
        let loopback = try LocalProjectRequest(name: "Parcel", http: "31015", https: https ? "31443" : "", upstreamCA: ca)
        let files = try LocalProjectFiles.prepare(loopback, engine: capture.executable, audit: false)
        // Test the real session transition without starting an OrbStack relay on the host.
        let request = compose ? try LocalProjectRequest(name: "Parcel", http: "31015", https: "31443", upstreamCA: ca,
                                                        networkID: String(repeating: "a", count: 64), origin: "parcel") : loopback
        let socket = try EventSocket()
        let id = capture.startForTesting(.localProject(request, files: files), socket: socket)
        let engine = try FakeEngine(path: socket.path)
        return (capture, engine, id)
    }

    private func ready(_ capture: CaptureSession, _ engine: FakeEngine, _ id: String) async throws -> LocalProjectDetails {
        engine.send(WireLine.ready(id, #","mode":"localProject","listenerPort":40222"#))
        await eventually("project readiness") { capture.phase == .live }
        return try XCTUnwrap(capture.localProjectDetails)
    }

    private func request(_ session: String, _ id: String, marker: String? = nil, url: String? = nil,
                         started: Double = 1) -> FlowEvent {
        let headers = [Header("Authorization", secret)] + (marker.map { [Header("x-MiTtEn-RuN", $0)] } ?? [])
        return FlowEvent(sessionID: session, type: .request, flowID: id, method: "POST",
                         url: url ?? "\(origin)/\(secret)?token=\(secret)", started: started,
                         request: MessageSnapshot(headers: headers, body: BodyPreview(kind: .text, text: secret)))
    }

    private func response(_ session: String, _ id: String, status: Int = 422, marker: String? = nil) -> FlowEvent {
        FlowEvent(sessionID: session, type: .response, flowID: id, ended: 2, status: status, statusReason: secret,
                  response: MessageSnapshot(headers: marker.map { [Header("X-Mitten-Run", $0)] },
                                            body: BodyPreview(kind: .text, text: secret)))
    }

    private func runSummary(_ grant: CLIInspector, _ action: String = "runBegin", id: String? = nil,
                            seconds: Int? = nil) throws -> CLIRunSummary {
        let reply = grant.reply(.init(action: action, runID: id, timeoutSeconds: action == "runBegin" ? seconds ?? 30 : nil))
        XCTAssertNil(reply.error)
        XCTAssertTrue(reply.rows.isEmpty)
        let summary = try XCTUnwrap(reply.run)
        if action != "runBegin" { XCTAssertNil(summary.marker); XCTAssertNil(summary.expiresIn) }
        return summary
    }

    private func endAfterPrefix(_ grant: CLIInspector, id: String) async throws -> CLIRunSummary {
        _ = try runSummary(grant, "runEnd", id: id)
        await eventually("marked run's input fence to complete") { !grant.isDeliveringRunPrefixForTesting }
        return try runSummary(grant, "runEnd", id: id)
    }

    private final class FenceProbe: Sendable {
        let samples = Mutex<[Int]>([])
        let admissions = Mutex(0)
        @MainActor var acknowledge: (@Sendable () -> Void)?
    }

    private func wire(_ events: [FlowEvent]) throws -> Data {
        var bytes = Data()
        for event in events {
            bytes.append(try JSONEncoder().encode(event))
            bytes.append(10)
        }
        return bytes
    }

    private func holdDelivery(on socket: EventSocket, engine: FakeEngine, session: String,
                              prefix: Data, suffix: Data = Data()) async throws -> FenceProbe {
        let probe = FenceProbe()
        await eventually("readiness delivery acknowledged") { !socket.hasPendingDeliveryForTesting }
        socket.observePreview(.init(automaticFlush: false, holdAcknowledgement: { acknowledge in
            if probe.acknowledge == nil { probe.acknowledge = acknowledge }
            else { acknowledge() }
        }, beforeInputFenceSample: {
            if probe.samples.withLock({ $0.isEmpty }) {
                XCTAssertEqual(engine.sendAvailable(prefix), prefix.count)
            }
        }, didSampleInputFence: { count in
            let isFirst = probe.samples.withLock { samples in
                samples.append(count)
                return samples.count == 1
            }
            if isFirst && !suffix.isEmpty { XCTAssertEqual(engine.sendAvailable(suffix), suffix.count) }
        }) { observation in
            if case .admitted = observation { probe.admissions.withLock { $0 += 1 } }
        })
        engine.send(WireLine.diagnostic(session, "holdDelivery"))
        await eventually("first batch parsed") { probe.admissions.withLock { $0 == 1 } }
        socket.flushPreviewForTesting()
        await eventually("first delivery is held") { probe.acknowledge != nil }
        return probe
    }

    func testRepeatedEndClosesAdmissionAtOneCutAndDrainsAdmittedResponse() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        _ = try await ready(capture, engine, session)
        let socket = try XCTUnwrap(capture.run?.socket)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let run = try runSummary(grant)
        let marker = try XCTUnwrap(run.marker)
        let prefix = try wire([request(session, "early", marker: marker)])
        let suffix = try wire([request(session, "late", marker: marker), response(session, "early"), response(session, "late", status: 201)])
        let probe = try await holdDelivery(on: socket, engine: engine, session: session, prefix: prefix, suffix: suffix)

        let first = try runSummary(grant, "runEnd", id: run.id)
        await eventually("prefix is buffered behind the ACK") { socket.isInputFenceSuspendedForTesting }
        XCTAssertEqual(first.state, "draining")
        XCTAssertEqual(try runSummary(grant, "runEnd", id: run.id), first)
        XCTAssertEqual(grant.reply(.init(action: "runBegin", timeoutSeconds: 10)).error, "runBusy")
        XCTAssertEqual(grant.reply(.init(action: "runList", runID: run.id)).error, "runBusy")
        XCTAssertNil(capture.store.flows["early"])
        try XCTUnwrap(probe.acknowledge)()

        await eventually("only the admitted head reaches the store and drain begins") {
            !grant.isDeliveringRunPrefixForTesting && capture.store.flows["early"] != nil
        }
        let draining = try runSummary(grant, "runEnd", id: run.id)
        XCTAssertEqual(draining.state, "draining")
        XCTAssertEqual(draining.matched, 1)
        XCTAssertEqual(draining.pending, 1)
        XCTAssertNil(capture.store.flows["late"])
        await eventually("post-cut response and request parsed") { probe.admissions.withLock { $0 == 5 } }
        await eventually("prefix delivery is acknowledged") { !socket.hasPendingDeliveryForTesting }
        socket.flushPreviewForTesting()
        await eventually("post-cut traffic reaches the inspector") { capture.store.flows["late"]?.status == 201 }

        let end = try runSummary(grant, "runEnd", id: run.id)
        let list = grant.reply(.init(action: "runList", runID: run.id))
        XCTAssertEqual(end.state, "observed")
        XCTAssertEqual(end.matched, 1)
        XCTAssertEqual(end.pending, 0)
        XCTAssertEqual(list.run, end)
        XCTAssertEqual(list.rows.map(\.status), [422])
        XCTAssertEqual(probe.samples.withLock { $0 }, [prefix.count])
    }

    func testDrainUsesTheTimeRemainingAfterAHeldPrefix() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        _ = try await ready(capture, engine, session)
        let socket = try XCTUnwrap(capture.run?.socket)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let run = try runSummary(grant)
        let prefix = try wire([request(session, "pending", marker: try XCTUnwrap(run.marker))])
        let probe = try await holdDelivery(on: socket, engine: engine, session: session, prefix: prefix)

        let started = ContinuousClock.now
        XCTAssertEqual(try runSummary(grant, "runEnd", id: run.id).state, "draining")
        await eventually("prefix waits for its ACK") { socket.isInputFenceSuspendedForTesting }
        // Release well into the original budget, leaving a gap that a restarted drain would exceed.
        try await Task.sleep(until: started + .milliseconds(2500), clock: .continuous)
        try XCTUnwrap(probe.acknowledge)()
        let draining = try await endAfterPrefix(grant, id: run.id)
        XCTAssertEqual(draining.state, "draining")
        XCTAssertEqual(draining.pending, 1)

        let latest = started + .milliseconds(6500)
        await eventually("drain finishes within the original budget", timeout: ContinuousClock.now.duration(to: latest)) {
            grant.reply(.init(action: "runList", runID: run.id)).run?.state == "partial"
        }
        XCTAssertLessThan(ContinuousClock.now, latest)
        let frozen = grant.reply(.init(action: "runList", runID: run.id))
        XCTAssertEqual(frozen.run?.reasons, ["pending"])
        XCTAssertEqual(frozen.rows.map(\.state), ["pending"])
        capture.receiveForTesting([response(session, "pending")])
        XCTAssertEqual(grant.reply(.init(action: "runList", runID: run.id)).rows, frozen.rows)
    }

    func testHeldPrefixReleasesOnCancelExpiryOrGrantReplacement() async throws {
        enum Interruption: CaseIterable { case cancel, expire, replaceGrant }
        for interruption in Interruption.allCases {
            let (capture, engine, session) = try project()
            defer { capture.stop(); engine.close() }
            let details = try await ready(capture, engine, session)
            let socket = try XCTUnwrap(capture.run?.socket)
            try CLIInspector.startMarkedRuns(capture: capture)
            let grant = try XCTUnwrap(capture.cliAccess)
            let prefixID = "held"
            let run = try runSummary(grant, seconds: interruption == .expire ? 1 : 30)
            let marker = try XCTUnwrap(run.marker)
            let prefix = try wire([request(session, prefixID, marker: marker), response(session, prefixID)])
            let probe = try await holdDelivery(on: socket, engine: engine, session: session, prefix: prefix)

            XCTAssertEqual(try runSummary(grant, "runEnd", id: run.id).state, "draining")
            await eventually("held prefix for \(interruption)") { socket.isInputFenceSuspendedForTesting }
            let replacement: CLIInspector
            switch interruption {
            case .cancel:
                XCTAssertEqual(try runSummary(grant, "runCancel", id: run.id).state, "cancelled")
                replacement = grant
            case .expire:
                await eventually("the unresolved prefix expires", timeout: .seconds(2)) {
                    grant.reply(.init(action: "runList", runID: run.id)).run?.state == "partial"
                }
                let frozen = grant.reply(.init(action: "runList", runID: run.id))
                XCTAssertEqual(frozen.run?.reasons, ["timeout", "loss"])
                XCTAssertTrue(frozen.rows.isEmpty)
                replacement = grant
            case .replaceGrant:
                // Post the completion while main is still in this test, then replace its owner.
                try XCTUnwrap(probe.acknowledge)()
                spin("old completion is queued on main") { !socket.isInputFenceSuspendedForTesting }
                grant.revoke()
                try CLIInspector.startMarkedRuns(capture: capture)
                replacement = try XCTUnwrap(capture.cliAccess)
                XCTAssertEqual(grant.reply(.init(action: "runEnd", runID: run.id)).error, "staleSession")
            }
            await eventually("reader is released for \(interruption)") { !socket.isInputFenceSuspendedForTesting }
            let next = try runSummary(replacement)
            if interruption != .replaceGrant { try XCTUnwrap(probe.acknowledge)() }
            let after = try wire([request(session, "after"), response(session, "after", status: 201)])
            XCTAssertEqual(engine.sendAvailable(after), after.count)
            await eventually("reader keeps later project traffic") { probe.admissions.withLock { $0 == 5 } }
            await eventually("first delivery is acknowledged") { !socket.hasPendingDeliveryForTesting }
            socket.flushPreviewForTesting()
            await eventually("later rows reach the project") { capture.store.flows["after"]?.status == 201 }
            XCTAssertEqual(capture.store.flows[prefixID]?.status, 422)
            XCTAssertEqual(capture.localProjectDetails, details)
            let nextResult = try await endAfterPrefix(replacement, id: next.id)
            XCTAssertEqual(nextResult.state, "empty")
            XCTAssertEqual(probe.samples.withLock { $0 }, [prefix.count, 0])
        }
    }

    func testMalformedFrameInPrefixFreezesPartialEvidenceAndLeavesProjectLive() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        _ = try await ready(capture, engine, session)
        let socket = try XCTUnwrap(capture.run?.socket)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let run = try runSummary(grant)
        let marker = try XCTUnwrap(run.marker)
        var prefix = try wire([request(session, "before", marker: marker)])
        prefix.append(Data("malformed\n".utf8))
        let suffix = try wire([response(session, "before"), request(session, "after", marker: marker)])
        let probe = try await holdDelivery(on: socket, engine: engine, session: session, prefix: prefix, suffix: suffix)

        XCTAssertEqual(try runSummary(grant, "runEnd", id: run.id).state, "draining")
        await eventually("malformed prefix is held") { socket.isInputFenceSuspendedForTesting }
        try XCTUnwrap(probe.acknowledge)()
        await eventually("post-cut traffic is parsed") { probe.admissions.withLock { $0 == 5 } }
        await eventually("prefix delivery is acknowledged") { !socket.hasPendingDeliveryForTesting }
        socket.flushPreviewForTesting()
        await eventually("later response and request reach the live project") {
            capture.store.flows["before"]?.status == 422 && capture.store.flows["after"] != nil
        }
        let frozen = grant.reply(.init(action: "runList", runID: run.id))
        XCTAssertEqual(frozen.run?.state, "partial")
        XCTAssertEqual(frozen.run?.reasons, ["pending", "loss"])
        XCTAssertEqual(frozen.rows.map(\.state), ["pending"])
        XCTAssertEqual(try runSummary(grant, "runEnd", id: run.id), frozen.run)
        XCTAssertEqual(capture.phase, .live)
    }

    func testMarkedFailureAndCorrectedRerunThroughRealExecutableAndProjectSocket() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        let details = try await ready(capture, engine, session)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grantPath = try XCTUnwrap(capture.cliAccess?.grantPath)
        let cli = try cliCommand(grant: grantPath)
        let invoke = try cliInvocation(grant: grantPath)
        let status = try await cli(["status"])
        let scope = try XCTUnwrap(status.scope)
        XCTAssertEqual(scope.runOrigin, origin)
        let socket = try XCTUnwrap(capture.run?.socket)
        let parsedResponses = Mutex<Set<String>>([])
        socket.observePreview(.init(automaticFlush: false) { observation in
            guard case .admitted(.event(let event), _, _) = observation, event.type == .response,
                  let id = event.flowID else { return }
            parsedResponses.withLock { _ = $0.insert(id) }
        })

        func begin() async throws -> CLIRunSummary {
            let reply = try await cli(["runs", "begin", "--timeout", "30s", "--json"])
            let run = try XCTUnwrap(reply.run)
            XCTAssertEqual(run.state, "ready")
            return run
        }

        func observeOrder(_ run: CLIRunSummary, status: Int, controlStatus: Int) async throws -> CLIReply {
            let marker = try XCTUnwrap(run.marker)
            let marked = "\(secret)-\(run.id)"
            let control = "unmarked-\(run.id)"
            let events = [request(session, control), request(session, marked, marker: marker),
                          response(session, control, status: controlStatus), response(session, marked, status: status)]
            engine.send(contentsOf: try events.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) })
            await eventually("the reader parses both responses") {
                parsedResponses.withLock { $0.contains(control) && $0.contains(marked) }
            }
            if status == 422 {
                // Only the End fence can deliver this buffered batch.
                XCTAssertNil(capture.store.flows[marked])
            } else {
                await eventually("the first delivery is acknowledged") { !socket.hasPendingDeliveryForTesting }
                socket.flushPreviewForTesting()
                await eventually("both order responses reach the inspector") {
                    capture.store.flows[control]?.status == controlStatus && capture.store.flows[marked]?.status == status
                }
            }

            let end = try await cli(["runs", "end", run.id, "--json"])
            let output = try await invoke(["flows", "list", "--run", run.id, "--json"])
            XCTAssertEqual(output.exit, 0)
            let snapshot = try JSONDecoder().decode(CLIReply.self, from: output.stdout)
            XCTAssertEqual(snapshot.scope?.session, scope.session)
            XCTAssertEqual(snapshot.scope?.runOrigin, origin)
            XCTAssertNil(snapshot.scope?.field)
            XCTAssertEqual(snapshot.run, end.run)
            XCTAssertEqual(snapshot.run?.id, run.id)
            XCTAssertEqual(snapshot.run?.state, "observed")
            XCTAssertEqual(snapshot.run?.matched, 1)
            XCTAssertEqual(snapshot.run?.pending, 0)
            XCTAssertEqual(snapshot.run?.reasons, [])
            XCTAssertFalse(snapshot.truncated)
            XCTAssertNil(snapshot.cursor)
            XCTAssertNil(snapshot.value)
            XCTAssertEqual(snapshot.rows.count, 1)
            let row = try XCTUnwrap(snapshot.rows.first)
            XCTAssertEqual(row.method, "POST")
            XCTAssertEqual(row.state, "decoded")
            XCTAssertEqual(row.status, status)
            XCTAssertEqual(row.milliseconds, 1_000)
            XCTAssertEqual(row.sequence, 1)
            XCTAssertNotNil(UUID(uuidString: row.id))
            XCTAssertNil(row.app)
            XCTAssertNil(row.replayOf)

            let json = String(decoding: output.stdout, as: UTF8.self)
            for withheld in [secret, marker, session, grantPath, details.file.path] {
                XCTAssertFalse(json.contains(withheld))
            }
            XCTAssertNil(snapshot.run?.marker)
            return snapshot
        }

        let first = try await begin()
        let before = try await observeOrder(first, status: 422, controlStatus: 201)
        let retry = try await begin()
        XCTAssertNotEqual(first.id, retry.id)
        XCTAssertNotEqual(first.marker, retry.marker)
        let stale = try await invoke(["flows", "list", "--run", first.id, "--json"])
        XCTAssertEqual(stale.exit, 6)
        XCTAssertTrue(stale.stdout.isEmpty)
        let after = try await observeOrder(retry, status: 201, controlStatus: 422)
        XCTAssertEqual(before.rows.map(\.status), [422])
        XCTAssertEqual(after.rows.map(\.status), [201])
        XCTAssertNotEqual(before.rows.map(\.id), after.rows.map(\.id))

        let abandoned = try await begin()
        let cancelled = try await cli(["runs", "cancel", abandoned.id])
        XCTAssertEqual(cancelled.run?.state, "cancelled")
        XCTAssertEqual(capture.localProjectDetails, details)
        XCTAssertEqual(capture.phase, .live)
    }

    func testReadyProjectScopesGrantAndRefusesOtherActions() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        XCTAssertEqual(capture.phase, .starting)
        XCTAssertNil(capture.cliRunOrigin)
        XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: capture))
        let details = try await ready(capture, engine, session)
        try CLIInspector.start(capture: capture, host: "127.0.0.1", allowsError: true)
        let hostGrant = try XCTUnwrap(capture.cliAccess)
        XCTAssertNil(hostGrant.reply(.init(action: "status")).scope?.runOrigin)
        XCTAssertEqual(hostGrant.reply(.init(action: "runBegin", timeoutSeconds: 20)).error, "denied")
        XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: capture))
        hostGrant.revoke()

        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        XCTAssertThrowsError(try CLIInspector.start(capture: capture, host: "127.0.0.1", allowsError: false))
        let path = grant.grantPath
        let (status, ready) = try await Task.detached {
            let credential = try CLITransport.readGrant(path)
            let status = try CLITransport.call(.init(action: "status"), grant: credential)
            let ready = try CLITransport.call(.init(action: "runBegin", timeoutSeconds: 20), grant: credential)
            return (status, ready)
        }.value
        XCTAssertEqual(status.scope?.runOrigin, origin)
        XCTAssertEqual(status.scope?.mode, "project")
        XCTAssertEqual(status.scope?.state, "live")
        XCTAssertEqual(status.scope?.host, "127.0.0.1")
        XCTAssertNil(status.scope?.field)
        XCTAssertEqual(ready.run?.state, "ready")
        XCTAssertEqual(ready.run?.expiresIn, 20)
        let runID = try XCTUnwrap(ready.run?.id)
        XCTAssertNotNil(UUID(uuidString: runID))
        let marker = try XCTUnwrap(ready.run?.marker)
        XCTAssertNotNil(UUID(uuidString: marker))
        XCTAssertNotEqual(runID, marker)
        XCTAssertNil(status.run)
        let json = String(decoding: try JSONEncoder().encode(ready), as: UTF8.self)
        XCTAssertFalse(json.contains(path))
        XCTAssertFalse(json.contains(details.file.path))
        let client = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: details.file)) as? [String: Any])
        XCTAssertFalse(json.contains(try XCTUnwrap(client["password"] as? String)))
        for command in [CLIRequest(action: "list"), .init(action: "watch"), .init(action: "show", ids: [runID]),
                        .init(action: "diff", ids: [runID, runID]), .init(action: "body", ids: [runID], field: "error")] {
            XCTAssertEqual(grant.reply(command).error, "denied", command.action)
        }
        for command in [CLIRequest(action: "runBegin"), .init(action: "runBegin", timeoutSeconds: 0),
                        .init(action: "runBegin", timeoutSeconds: 61), .init(action: "runBegin", limit: 21, timeoutSeconds: 20),
                        .init(action: "runBegin", runID: runID, timeoutSeconds: 20), .init(action: "runEnd", runID: "bad"),
                        .init(action: "runEnd", runID: runID, timeoutSeconds: 20), .init(action: "runList", status: "422", runID: runID),
                        .init(action: "runCancel", ids: [runID], runID: runID), .init(action: "status", runID: runID)] {
            XCTAssertEqual(grant.reply(command).error, "invalidRequest", command.action)
        }
        XCTAssertEqual(grant.reply(.init(version: 2, action: "status")).error, "unsupportedVersion")
        XCTAssertEqual(grant.reply(.init(action: "runBegin", timeoutSeconds: 20)).error, "runBusy")
        XCTAssertEqual(grant.reply(.init(action: "runList", runID: runID)).error, "runBusy")
        XCTAssertEqual(grant.reply(.init(action: "runCancel", runID: UUID().uuidString)).error, "staleRun")
        capture.receiveForTesting([.init(sessionID: session, type: .diagnostic, category: "clientTLS", host: "127.0.0.1")])
        XCTAssertNil(grant.reply(.init(action: "status")).scope?.tlsFailure)
        let empty = try await endAfterPrefix(grant, id: runID.lowercased())
        XCTAssertEqual(empty.state, "empty")
        XCTAssertEqual(capture.localProjectDetails, details)
        XCTAssertNil(capture.currentPolicy)
        capture.stop()
        XCTAssertNil(capture.cliAccess)
        XCTAssertEqual(grant.reply(.init(action: "runList", runID: runID)).error, "staleSession")
    }

    func testUnavailableSessionModesAndQueuedProjectDisconnectRefuseGrant() async throws {
        let offline = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: offline))
        try offline.openParcelSample(rememberFirstUse: false)
        XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: offline))
        let (native, nativeEngine, _, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { native.stop(); nativeEngine.close() }
        XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: native))
        XCTAssertEqual(native.phase, .live)
        for compose in [false, true] {
            let (capture, engine, session) = try project(https: compose, compose: compose)
            defer { capture.stop(); engine.close() }
            _ = try await ready(capture, engine, session)
            XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: capture), compose ? "Compose" : "HTTP only")
            XCTAssertEqual(capture.phase, .live)
        }
        let (capture, engine, session) = try project()
        defer { capture.stop() }
        _ = try await ready(capture, engine, session)
        let socket = try XCTUnwrap(capture.run?.socket)
        engine.close()
        spin("transport to observe the disconnect") { !socket.claimProjectReadiness() }
        XCTAssertEqual(capture.phase, .live)
        XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: capture))
        await eventually("disconnected project stops") { capture.phase == .idle }
    }

    func testFirstAdmissionAndDrainKeepOnlyRedactedMarkedRows() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        let details = try await ready(capture, engine, session)
        let underlyingRun = try XCTUnwrap(capture.run)
        capture.receiveForTesting([request(session, "pre-window")])
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let run = try runSummary(grant)
        let marker = try XCTUnwrap(run.marker)
        var events = [request(session, "pre-window", marker: marker), request(session, "unmarked"),
                      request(session, "wrong-marker", marker: marker.lowercased() + " "),
                      response(session, "response-only", marker: marker), request(session, "response-only", marker: marker),
                      request("wrong-session", "wrong-session", marker: marker)]
        let invalid = ["http://127.0.0.1:31443/x", "https://localhost:31443/x", "https://127.0.0.1/x",
                       "https://127.0.0.1:443/x", "https://127.0.0.1:031443/x", "https://127.1:31443/x",
                       "https://127.0.0.1.:31443/x", "https://127.0.0.%31:31443/x",
                       "https://user@127.0.0.1:31443/x", "https://127.0.0.1:31443@evil.test/x",
                       "https://127.0.0.1:31443\\evil.test/x", "https://127.0.0.1:31443/%zz"]
        events += invalid.enumerated().map { request(session, "invalid-\($0.offset)", marker: marker, url: $0.element) }
        var duplicate = request(session, "duplicates", marker: marker)
        duplicate.request?.headers?.append(Header("X-Mitten-Run", marker))
        var shortHeaders = request(session, "short-headers", marker: marker)
        shortHeaders.request?.headersTruncated = true
        var shortURL = request(session, "short-url", marker: marker)
        shortURL.urlTruncated = true
        let replay = TrafficFlow(id: "local-replay", isLocallySent: true, replayOf: "pre-window")
        _ = capture.store.upsert(request(session, replay.id, marker: marker), id: replay.id, initial: replay)
        events += [duplicate, shortHeaders, shortURL,
                   request(session, "\(secret)-first", marker: marker, started: 3),
                   request(session, "\(secret)-second", marker: marker, started: 1),
                   response(session, "\(secret)-second", status: 201)]
        engine.send(contentsOf: try events.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) })
        await eventually("admissions and response are applied") { capture.store.flows["\(secret)-second"]?.status == 201 }
        capture.store.selectedID = "\(secret)-first"
        capture.store.setFilter("status:5xx")
        let firstEnd = try runSummary(grant, "runEnd", id: run.id)
        XCTAssertEqual(firstEnd.state, "draining")
        XCTAssertEqual(firstEnd.matched, 2)
        XCTAssertEqual(firstEnd.pending, 1)
        XCTAssertEqual(try runSummary(grant, "runEnd", id: run.id), firstEnd)
        XCTAssertEqual(grant.reply(.init(action: "runList", runID: run.id)).error, "runBusy")
        let afterPrefix = try await endAfterPrefix(grant, id: run.id)
        XCTAssertEqual(afterPrefix, firstEnd)
        capture.receiveForTesting([request(session, "too-late", marker: marker),
                                  .init(sessionID: session, type: .error, flowID: "\(secret)-first", ended: 4, reason: secret)])
        let end = try runSummary(grant, "runEnd", id: run.id)
        XCTAssertEqual(end.state, "observed")
        XCTAssertEqual(end.pending, 0)
        XCTAssertEqual(try runSummary(grant, "runCancel", id: run.id), end)
        let list = grant.reply(.init(action: "runList", runID: run.id))
        XCTAssertEqual(list.run, end)
        XCTAssertEqual(list.rows.map(\.sequence), [1, 2])
        XCTAssertEqual(list.rows.map(\.state), ["failed", "decoded"])
        XCTAssertEqual(list.rows.map(\.method), ["POST", "POST"])
        XCTAssertEqual(list.rows.map(\.status), [nil, 201])
        XCTAssertEqual(list.rows.map(\.milliseconds), [1000, 1000])
        XCTAssertTrue(list.rows.allSatisfy { UUID(uuidString: $0.id) != nil && $0.app == nil && $0.replayOf == nil })
        let json = String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
        XCTAssertFalse(json.contains(secret))
        XCTAssertFalse(json.contains(marker))
        XCTAssertFalse(json.contains(session))
        XCTAssertNil(list.cursor)
        XCTAssertNil(list.value)
        XCTAssertTrue(capture.run === underlyingRun)
        XCTAssertEqual(capture.store.presentationID, session)
        XCTAssertEqual(capture.store.selectedID, "\(secret)-first")
        XCTAssertEqual(capture.store.filter, "status:5xx")
        XCTAssertEqual(capture.localProjectDetails, details)
        XCTAssertNil(capture.currentPolicy)
    }

    func testDefaultHTTPSPortAllowsImplicitAndExplicitAuthority() {
        let defaultPort = CLIRunObservation.Origin(port: 443)
        XCTAssertTrue(defaultPort.matches(request("session", "implicit", url: "https://127.0.0.1/v1/orders?item=%2F")))
        XCTAssertTrue(defaultPort.matches(request("session", "explicit", url: "https://127.0.0.1:443/v1/orders")))
        XCTAssertFalse(defaultPort.matches(request("session", "leading-zero", url: "https://127.0.0.1:0443/v1/orders")))
        XCTAssertFalse(defaultPort.matches(request("session", "fragment", url: "https://127.0.0.1/v1/orders#item")))
    }

    func testDrainUsesEarlierOfFiveSecondsAndRunDeadline() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        _ = try await ready(capture, engine, session)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        for (seconds, budget) in [(1, Duration.seconds(2)), (30, .seconds(6))] {
            let run = try runSummary(grant, seconds: seconds)
            capture.receiveForTesting([request(session, run.id, marker: try XCTUnwrap(run.marker))])
            XCTAssertEqual(try runSummary(grant, "runEnd", id: run.id).state, "draining")
            XCTAssertEqual(grant.reply(.init(action: "runBegin", timeoutSeconds: 10)).error, "runBusy")
            let draining = try await endAfterPrefix(grant, id: run.id)
            XCTAssertEqual(draining.state, "draining")
            try await eventually("bounded drain to finish", timeout: budget) {
                try runSummary(grant, "runEnd", id: run.id).state == "partial"
            }
            capture.receiveForTesting([response(session, run.id)])
            let result = grant.reply(.init(action: "runList", runID: run.id))
            XCTAssertEqual(result.run?.matched, 1)
            XCTAssertEqual(result.run?.pending, 1)
            XCTAssertEqual(result.run?.reasons, ["pending"])
            XCTAssertEqual(result.rows.first?.state, "pending")
        }
    }

    func testTimeoutAndCancellationReleaseSlotAndPreserveCapture() async throws {
        let (capture, engine, session) = try project()
        defer { capture.stop(); engine.close() }
        let details = try await ready(capture, engine, session)
        let underlyingRun = try XCTUnwrap(capture.run)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let short = try runSummary(grant, seconds: 1)
        await eventually("an unended observation times out", timeout: .seconds(2)) {
            grant.reply(.init(action: "runList", runID: short.id)).run?.state == "partial"
        }
        XCTAssertEqual(try runSummary(grant, "runEnd", id: short.id).reasons, ["timeout"])
        let next = try runSummary(grant)
        XCTAssertNotEqual(next.id, short.id)
        XCTAssertNotEqual(next.marker, short.marker)
        XCTAssertEqual(grant.reply(.init(action: "runList", runID: short.id)).error, "staleRun")
        capture.receiveForTesting([request(session, "matched", marker: try XCTUnwrap(next.marker))])
        capture.store.selectedID = "matched"
        XCTAssertEqual(try runSummary(grant, "runEnd", id: next.id).state, "draining")
        let cancelled = try runSummary(grant, "runCancel", id: next.id)
        XCTAssertEqual(cancelled.state, "cancelled")
        XCTAssertEqual(cancelled.matched, 1)
        XCTAssertEqual(cancelled.pending, 0)
        XCTAssertEqual(try runSummary(grant, "runEnd", id: next.id), cancelled)
        XCTAssertTrue(grant.reply(.init(action: "runList", runID: next.id)).rows.isEmpty)
        XCTAssertTrue(capture.run === underlyingRun)
        XCTAssertEqual(capture.store.presentationID, session)
        XCTAssertEqual(capture.store.selectedID, "matched")
        XCTAssertEqual(capture.localProjectDetails, details)
        XCTAssertNil(capture.currentPolicy)
        _ = try runSummary(grant)
        grant.revoke()
        XCTAssertNil(capture.cliAccess)
        XCTAssertEqual(grant.reply(.init(action: "status")).error, "staleSession")
        XCTAssertFalse(FileManager.default.fileExists(atPath: grant.grantPath))
        XCTAssertEqual(capture.localProjectDetails, details)

        try CLIInspector.startMarkedRuns(capture: capture, lifetime: .milliseconds(500))
        let expiring = try XCTUnwrap(capture.cliAccess)
        let bounded = try runSummary(expiring, seconds: 60)
        XCTAssertEqual(bounded.expiresIn, 0)
        await eventually("sharing expires") { capture.cliAccess == nil }
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiring.grantPath))
        XCTAssertEqual(capture.phase, .live)
        try CLIInspector.startMarkedRuns(capture: capture)
        let replacement = try XCTUnwrap(capture.cliAccess)
        _ = try runSummary(replacement)
        capture.store.presentationID = UUID().uuidString
        XCTAssertNil(capture.cliAccess)
        XCTAssertEqual(replacement.reply(.init(action: "status")).error, "staleSession")
    }

    func testCapEvictionAndLossKeepPartialEvidenceBounded() async throws {
        let (capture, engine, session) = try project(store: FlowStore(rowLimit: 4))
        defer { capture.stop(); engine.close() }
        _ = try await ready(capture, engine, session)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let run = try runSummary(grant)
        let marker = try XCTUnwrap(run.marker)
        var events = [request(session, "pending-evicted", marker: marker)]
        for index in 1...101 {
            events += [request(session, "row-\(index)", marker: marker, started: Double(index + 1)),
                       response(session, "row-\(index)", status: index == 99 ? 201 : 422)]
        }
        capture.receiveForTesting(events)
        XCTAssertNil(capture.store.flows["pending-evicted"])
        capture.receiveForTesting([response(session, "pending-evicted")])
        let end = try await endAfterPrefix(grant, id: run.id)
        XCTAssertEqual(end.state, "partial")
        XCTAssertEqual(end.matched, 102)
        XCTAssertEqual(end.pending, 1)
        XCTAssertEqual(Set(end.reasons), ["pending", "limit", "evicted"])
        let list = grant.reply(.init(action: "runList", runID: run.id))
        XCTAssertEqual(list.rows.map(\.sequence), Array(1...100))
        XCTAssertEqual(list.rows.last?.status, 201)
        XCTAssertTrue(list.truncated)

        let lost = try runSummary(grant)
        let lostMarker = try XCTUnwrap(lost.marker)
        capture.receiveForTesting([request(session, "before-loss", marker: lostMarker, started: 500)])
        engine.send("invalid frame")
        await eventually("invalid event reaches the live store") { capture.store.malformed == 1 }
        capture.receiveForTesting([response(session, "before-loss"), request(session, "after-loss", marker: lostMarker)])
        let loss = grant.reply(.init(action: "runList", runID: lost.id))
        XCTAssertEqual(loss.run?.state, "partial")
        XCTAssertEqual(loss.run?.matched, 1)
        XCTAssertEqual(loss.run?.pending, 1)
        XCTAssertEqual(Set(loss.run?.reasons ?? []), ["pending", "loss"])
        XCTAssertEqual(loss.rows.first?.state, "pending")
        let oversized = try runSummary(grant)
        capture.receiveForTesting([.init(sessionID: session, type: .diagnostic, category: "oversizedSnapshot")])
        XCTAssertEqual(try runSummary(grant, "runEnd", id: oversized.id).reasons, ["loss"])
        XCTAssertEqual(capture.phase, .live)
    }

    func testTerminalOffersUseOnlyLatestAdmittedAliasesWithoutLaterEvictionOracle() async throws {
        let (capture, engine, session) = try project(store: FlowStore(rowLimit: 2))
        defer { capture.stop(); engine.close() }
        _ = try await ready(capture, engine, session)
        try CLIInspector.startMarkedRuns(capture: capture)
        let grant = try XCTUnwrap(capture.cliAccess)
        let run = try runSummary(grant)
        let marker = try XCTUnwrap(run.marker)
        capture.receiveForTesting([request(session, "marked", marker: marker), response(session, "marked"),
                                   request(session, "unmarked"), response(session, "unmarked")])
        let ended = try await endAfterPrefix(grant, id: run.id)
        XCTAssertEqual(ended.state, "observed")
        let listed = grant.reply(.init(action: "runList", runID: run.id))
        XCTAssertEqual(listed.rows.count, 1)
        let alias = try XCTUnwrap(listed.rows.first?.id)
        let cli = try cliCommand(grant: grant.grantPath)
        let first = try await cli(["flows", "offer", alias])
        XCTAssertEqual(first.offer?.state, "offered")
        let target = try XCTUnwrap(grant.offers.pending)
        XCTAssertEqual(grant.offeredFlow(target)?.id, "marked")
        capture.store.selectedID = nil
        capture.receiveForTesting([request(session, "background-1"), response(session, "background-1"),
                                   request(session, "background-2"), response(session, "background-2")])
        XCTAssertNil(capture.store.flows["marked"])
        XCTAssertNil(grant.offeredFlow(target))
        // Reusing a removed engine ID for unmarked traffic cannot make that row the offered request.
        capture.receiveForTesting([request(session, "marked"), response(session, "marked", status: 201)])
        XCTAssertNotNil(capture.store.flows["marked"])
        XCTAssertNil(grant.offeredFlow(target))
        try await Task.sleep(for: .milliseconds(1050))
        let afterEviction = try await cli(["flows", "offer", alias])
        XCTAssertEqual(afterEviction.offer?.state, "offered")
        XCTAssertTrue(afterEviction.rows.isEmpty)
        XCTAssertEqual(grant.reply(.init(action: "runList", runID: run.id)).rows, listed.rows)
        XCTAssertEqual(grant.reply(.init(action: "offer", ids: [UUID().uuidString], operationID: UUID().uuidString)).error,
                       "notFound")
        _ = try runSummary(grant)
        XCTAssertNil(grant.offers.pending)
        XCTAssertNil(grant.offeredFlow(target))
        XCTAssertEqual(grant.reply(.init(action: "offer", ids: [alias], operationID: UUID().uuidString)).error, "notFound")
    }
}
