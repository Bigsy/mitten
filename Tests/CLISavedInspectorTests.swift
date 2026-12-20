import Foundation
import Synchronization
import XCTest
@testable import Mitten

@MainActor
final class CLISavedInspectorTests: XCTestCase {
    private let host = "api.parcel.test"
    private let secret = "PRIVATE-NATIVE-CANARY"
    private final class ReadCount: Sendable { let value = Mutex(0) }

    private func fixtures() -> [TrafficFlow] {
        let failure = TrafficFlow(id: secret, method: "POST", url: "https://api.parcel.test/\(secret)",
                                  started: 10, ended: 10.25, status: 422,
                                  response: .init(body: BodyPreview(kind: .text, text: secret)),
                                  origin: TargetLabel(name: secret, pid: 42), note: secret)
        let broken = TrafficFlow(id: "broken", method: "GET", url: "https://api.parcel.test/broken",
                                 started: 11, ended: 11.5, error: secret)
        let incomplete = TrafficFlow(id: "incomplete", method: "PUT", url: "https://api.parcel.test/incomplete", started: 12)
        let tunnel = TrafficFlow(id: "tunnel", method: "TLS", started: 13,
                                 tunnel: FlowTunnel(key: secret, sni: host, state: "open", destination: "203.0.113.4:443"))
        let other = TrafficFlow(id: "other", method: "GET", url: "https://other.test/\(secret)", status: 503)
        return [other, failure, broken, incomplete, tunnel]
    }

    private func openNative(version: Int = 1) async throws -> (CaptureSession, URL, ReadCount) {
        let directory = try makeTemporaryDirectory(mode: 0o700)
        let url = directory.appendingPathComponent(secret + ".mitten")
        var flows = fixtures()
        if version == 2 {
            let spool = try BodySpool(root: directory, id: UUID().uuidString)
            defer { spool.discardNow() }
            let bytes = Data(secret.utf8)
            let name = BodySpool.bodyName(flowID: secret, side: .response)
            _ = try spool.write(name, contents: bytes)
            flows[1].response.stored = StoredBody(bytes: bytes.count, complete: true)
            try CaptureFile(version: version, flows: flows, selectedID: secret, filter: "", scope: .all,
                            evicted: 2, released: 0).write(to: url, bodyReader: { try spool.open($0) })
        } else {
            try CaptureFile(flows: flows, selectedID: secret, filter: "", scope: .all,
                            evicted: 2, released: 0).write(to: url)
        }
        let reads = ReadCount()
        let defaults = scratchDefaults()
        defaults.set(true, forKey: CaptureSession.captureOffKey)
        let capture = CaptureSession(store: FlowStore(replaySpoolRoot: directory), readCapture: { url, root, limit in
            reads.value.withLock { $0 += 1 }
            return try CaptureFile.read(from: url, spoolRoot: root, storedLimit: limit)
        }, defaults: defaults, savedRuleStore: nil)
        try await capture.openCapture(from: url)
        return (capture, url, reads)
    }

    private func share(_ capture: CaptureSession, lifetime: Duration = .seconds(300)) throws -> CLIInspector {
        let context = try XCTUnwrap(capture.savedCLIContext)
        try CLIInspector.startSaved(capture: capture, context: context, host: host, lifetime: lifetime)
        return try XCTUnwrap(capture.cliAccess)
    }

    func testExplicitSavedApprovalDoesNotEnableLegacyIssuanceOrOptions() async throws {
        let (capture, _, _) = try await openNative()
        defer { capture.closeWindow() }
        XCTAssertFalse(capture.canShareWithCLI)
        let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: true))
        guard case .savedNative = request else { return XCTFail("Expected separate saved consent") }
        XCTAssertFalse(request.offersRuleExplanation(in: capture, markedRuns: false))
        XCTAssertNil(capture.cliAccess)
        for input in ["", "https://api.parcel.test/", "*.parcel.test", "api.parcel.test:443"] {
            XCTAssertThrowsError(try request.shareSaved(in: capture, host: input))
        }
        XCTAssertThrowsError(try request.shareReadOnly(in: capture, host: host, allowsError: true,
                                                     markedRuns: false, consent: .init()))
        XCTAssertThrowsError(try CLIInspector.start(capture: capture, host: host, allowsError: true))
        XCTAssertThrowsError(try CLIInspector.startMarkedRuns(capture: capture))
        XCTAssertThrowsError(try CLIInspector.startControl(capture: capture, host: host, allowsError: true))
        try request.shareSaved(in: capture, host: "API.PARCEL.TEST.")
        let access = try XCTUnwrap(capture.cliAccess)
        XCTAssertTrue(access.isSavedCapture)
        XCTAssertFalse(access.controlsCapture)
        XCTAssertFalse(access.allowsError)
        XCTAssertFalse(access.allowsRuleExplanation)
        XCTAssertEqual(access.host, host)
        XCTAssertEqual(access.cliRevocationTitle(phase: capture.phase), "Stop CLI Sharing")
        XCTAssertFalse(request.canIssue(in: capture, allowsControl: true))
    }

    func testSavedServerFiltersOnlyFrozenMetadataAndDiffIsAtomic() async throws {
        let (capture, _, reads) = try await openNative()
        defer { capture.closeWindow() }
        let selected = capture.store.selectedID
        capture.store.setFilter("status:503")
        let access = try share(capture)
        let status = access.replySaved(.init(action: "savedStatus"))
        XCTAssertEqual(status.scope?.mode, "savedCapture")
        XCTAssertEqual(status.scope?.state, "offline")
        XCTAssertTrue(status.rows.isEmpty)
        let all = access.replySaved(.init(action: "savedList"))
        XCTAssertEqual(all.rows.map(\.state), ["opaqueEnded", "interrupted", "failed", "decoded"])
        XCTAssertEqual(all.rows.map(\.sequence), [4, 3, 2, 1])
        let limited = access.replySaved(.init(action: "savedList", limit: 1))
        XCTAssertEqual(limited.rows.count, 1)
        XCTAssertTrue(limited.truncated)
        let filtered = access.replySaved(.init(action: "savedList", status: "4xx", method: "POST", state: "decoded", limit: 1))
        XCTAssertEqual(filtered.rows.map(\.status), [422])
        XCTAssertFalse(filtered.truncated)
        let aliases = Array(all.rows.prefix(2).map(\.id))
        let reversed = Array(aliases.reversed())
        XCTAssertEqual(access.replySaved(.init(action: "savedDiff", ids: reversed)).rows.map(\.id), reversed)
        let missing = access.replySaved(.init(action: "savedDiff", ids: [aliases[0], UUID().uuidString]))
        XCTAssertEqual(missing.error, "notFound")
        XCTAssertTrue(missing.rows.isEmpty)
        XCTAssertNil(missing.scope)
        XCTAssertEqual(access.replySaved(.init(action: "savedShow", ids: [secret])).error, "invalidRequest")
        XCTAssertNil(access.offers.pending)
        XCTAssertEqual(capture.store.selectedID, selected)
        XCTAssertEqual(capture.store.filter, "status:503")
        XCTAssertEqual(reads.value.withLock { $0 }, 1)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.run)
        let encoded = try JSONEncoder().encode(all)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(secret))
    }

    func testSavedGrantDeniesAllLegacyActionsBeforeAliasLookup() async throws {
        let (capture, _, _) = try await openNative()
        defer { capture.closeWindow() }
        let access = try share(capture)
        let alias = try XCTUnwrap(access.replySaved(.init(action: "savedList")).rows.first?.id)
        for action in ["status", "list", "listFiltered", "listFlagged", "show", "diff", "body", "watch", "watchFiltered",
                       "watchFlagged", "offer", "flowExplain", "runBegin", "runList", "runEnd", "runCancel",
                       "captureStart", "capturePause", "captureResume", "captureStop", "captureResult"] {
            let request = CLIRequest(action: action, ids: [alias], operationID: UUID().uuidString)
            XCTAssertEqual(access.reply(request).error, "denied", action)
            XCTAssertEqual(access.replySaved(request).error, "denied", action)
        }
        XCTAssertNil(access.offers.pending)
        XCTAssertEqual(access.recordedRowCountForTesting, 0, "No source-indexed legacy rows are populated")
    }

    func testWellShapedLegacyRequestsAreDeniedThroughAuthenticatedTransport() async throws {
        let (capture, _, reads) = try await openNative(version: 2)
        defer { capture.closeWindow() }
        capture.prepareCLIEngineForTesting = { _ in XCTFail("Saved grant cannot prepare an engine"); return nil }
        let access = try share(capture)
        let alias = try XCTUnwrap(access.replySaved(.init(action: "savedList")).rows.first?.id)
        let run = UUID().uuidString
        let operation = UUID().uuidString
        let requests: [CLIRequest] = [
            .init(action: "status"), .init(action: "list"), .init(action: "watch"),
            .init(action: "listFiltered", method: "POST"), .init(action: "watchFiltered", method: "POST"),
            .init(action: "listFlagged", flag: "mocked"), .init(action: "watchFlagged", flag: "mocked"),
            .init(action: "show", ids: [alias]), .init(action: "diff", ids: [alias, alias]),
            .init(action: "body", ids: [alias], field: "error"), .init(action: "flowExplain", ids: [alias]),
            .init(action: "offer", ids: [alias], operationID: operation),
            .init(action: "runBegin", timeoutSeconds: 30), .init(action: "runList", runID: run),
            .init(action: "runEnd", runID: run), .init(action: "runCancel", runID: run),
            .init(action: "captureStart", operationID: operation), .init(action: "capturePause", operationID: operation),
            .init(action: "captureResume", operationID: operation), .init(action: "captureStop", operationID: operation),
            .init(action: "captureResult", operationID: operation)
        ]
        let grant = try CLITransport.readGrant(access.grantPath)
        let stored = try XCTUnwrap(capture.store.flows[secret])
        let spool = try XCTUnwrap(capture.store.bodySpool(for: stored))
        let before = spool.openCount
        let retained = capture.store.order.compactMap { capture.store.flows[$0] }
        for request in requests {
            let reply = try await Task.detached { try CLITransport.call(request, grant: grant) }.value
            XCTAssertEqual(reply.error, "denied", request.action)
            XCTAssertNil(reply.scope)
            XCTAssertTrue(reply.rows.isEmpty)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(reply), as: UTF8.self).contains(secret))
        }
        XCTAssertNil(access.offers.pending)
        XCTAssertNil(capture.run)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(spool.openCount, before)
        XCTAssertEqual(reads.value.withLock { $0 }, 1)
        XCTAssertEqual(capture.store.order.compactMap { capture.store.flows[$0] }, retained)
    }

    func testMutationCutsOffAccessAndOldConsentWhileBrowsingDoesNot() async throws {
        let (capture, url, _) = try await openNative()
        defer { capture.closeWindow() }
        let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
        let access = try share(capture)
        let alias = try XCTUnwrap(access.replySaved(.init(action: "savedList")).rows.first?.id)
        capture.store.setFilter("status:503")
        capture.store.scope = .all
        capture.store.selectedID = "other"
        XCTAssertNil(access.replySaved(.init(action: "savedShow", ids: [alias])).error)
        // The note target is off-host: even hidden content changes invalidate this whole snapshot.
        capture.store.setFilter("")
        let target = try XCTUnwrap(capture.store.noteTarget(for: "other"))
        try capture.store.applyNote("changed", to: target)
        XCTAssertNil(capture.cliAccess)
        XCTAssertNil(capture.savedCLIContext)
        XCTAssertFalse(FileManager.default.fileExists(atPath: access.grantPath))
        XCTAssertEqual(access.replySaved(.init(action: "savedShow", ids: [alias])).error, "staleSession")
        XCTAssertThrowsError(try request.shareSaved(in: capture, host: host))
        try await capture.openCapture(from: url)
        let replacement = try share(capture)
        let invoke = try cliInvocation(grant: replacement.grantPath)
        let stale = try await invoke(["saved", "flows", "show", alias])
        XCTAssertEqual(stale.exit, 8)
        XCTAssertTrue(stale.stdout.isEmpty)
    }

    func testReadChecksFileWorkAndExpiryWithoutTimerProgress() async throws {
        let (capture, url, _) = try await openNative()
        defer { capture.closeWindow() }
        for lifetime in [Duration.zero, .seconds(301)] {
            XCTAssertThrowsError(try share(capture, lifetime: lifetime))
        }
        let access = try share(capture)
        capture.fileBusy = true
        XCTAssertEqual(access.replySaved(.init(action: "savedStatus")).error, "staleSession")
        XCTAssertNil(capture.cliAccess)
        capture.fileBusy = false
        try await capture.openCapture(from: url)
        let expired = try share(capture, lifetime: .milliseconds(10))
        blockPastDeadline()
        XCTAssertEqual(expired.replySaved(.init(action: "savedStatus")).error, "expired")
        XCTAssertNil(capture.cliAccess)
    }

    func testNativeV1V2ThroughActualApprovalAndExecutable() async throws {
        for version in [1, 2] {
            let (capture, url, reads) = try await openNative(version: version)
            defer { capture.closeWindow() }
            let bytes = try Data(contentsOf: url)
            let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
            try request.shareSaved(in: capture, host: host)
            let access = try XCTUnwrap(capture.cliAccess)
            capture.prepareCLIEngineForTesting = { _ in XCTFail("Saved commands cannot prepare an engine"); return nil }
            let loaded = try XCTUnwrap(capture.store.flows[secret])
            let spool = capture.store.bodySpool(for: loaded)
            XCTAssertEqual(spool != nil, version == 2)
            let opens = spool?.openCount
            let diagnostics = try makeTemporaryDirectory(mode: 0o700).appendingPathComponent("stderr")
            let invoke = try cliInvocation(grant: access.grantPath, diagnostics: diagnostics)
            for arguments in [["saved", "status"], ["saved", "flows", "list", "--status", "4xx", "--method", "POST"]] {
                let result = try await invoke(arguments + ["--json"])
                XCTAssertEqual(result.exit, 0)
                XCTAssertFalse(String(decoding: result.stdout, as: UTF8.self).contains(secret))
            }
            let listed = try await invoke(["saved", "flows", "list"])
            let rows = try JSONDecoder().decode(CLISavedReply.self, from: listed.stdout).rows
            XCTAssertEqual(rows.count, 4)
            for row in rows {
                let shown = try await invoke(["saved", "flows", "show", row.id])
                XCTAssertEqual(shown.exit, 0)
                XCTAssertEqual(try JSONDecoder().decode(CLISavedReply.self, from: shown.stdout).rows, [row])
            }
            let aliases = Array(rows.prefix(2).map(\.id))
            let compared = try await invoke(["saved", "flows", "diff"] + aliases)
            XCTAssertEqual(compared.exit, 0)
            XCTAssertEqual(try JSONDecoder().decode(CLISavedReply.self, from: compared.stdout).rows.map(\.id), aliases)
            for arguments in [["status"], ["doctor"], ["flows", "offer", rows[0].id],
                              ["flows", "body", rows[0].id, "--field", "error"],
                              ["flows", "explain", rows[0].id], ["flows", "wait", rows[0].id, "--timeout", "1s"],
                              ["flows", "watch", "--timeout", "1s"], ["runs", "begin", "--timeout", "1s"],
                              ["capture", "start"], ["capture", "pause"], ["capture", "resume"], ["capture", "stop"]] {
                let result = try await invoke(arguments)
                XCTAssertEqual(result.exit, 5, arguments.joined(separator: " "))
                XCTAssertTrue(result.stdout.isEmpty)
                let diagnostic = String(decoding: try Data(contentsOf: diagnostics), as: UTF8.self)
                XCTAssertFalse(diagnostic.contains(secret))
            }
            XCTAssertEqual(reads.value.withLock { $0 }, 1, "Commands cannot reopen the source file")
            XCTAssertEqual(spool?.openCount, opens, "Saved reads and denied actions never open stored bodies")
            if let spool, let opens {
                XCTAssertEqual(try spool.open(BodySpool.bodyName(flowID: secret, side: .response)).readAll(), Data(secret.utf8))
                XCTAssertEqual(spool.openCount, opens + 1, "Positive control proves the body-open counter is effective")
            }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            access.revoke()
            let result = try await invoke(["saved", "status"])
            XCTAssertNotEqual(result.exit, 0)
            XCTAssertTrue(result.stdout.isEmpty)
        }
    }

    func testForeignAliasAndWindowCloseDoNotAffectAnotherGrant() async throws {
        let (first, _, _) = try await openNative()
        let (second, _, _) = try await openNative()
        defer { first.closeWindow(); second.closeWindow() }
        let a = try share(first)
        let b = try share(second)
        let alias = try XCTUnwrap(a.replySaved(.init(action: "savedList")).rows.first?.id)
        let invoke = try cliInvocation(grant: b.grantPath)
        let foreign = try await invoke(["saved", "flows", "show", alias])
        XCTAssertEqual(foreign.exit, 8)
        XCTAssertTrue(foreign.stdout.isEmpty)
        first.closeWindow()
        XCTAssertEqual(a.replySaved(.init(action: "savedStatus")).error, "staleSession")
        let usable = try await invoke(["saved", "status"])
        XCTAssertEqual(usable.exit, 0)
    }

    private func blockPastDeadline() { Thread.sleep(forTimeInterval: 0.03) }
}
