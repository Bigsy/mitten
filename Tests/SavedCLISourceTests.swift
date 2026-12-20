import Foundation
import Observation
import XCTest
@testable import Mitten

@MainActor
final class SavedCLISourceTests: XCTestCase {
    private func session(store: FlowStore? = nil) -> CaptureSession {
        CaptureSession(store: store, defaults: scratchDefaults(), savedRuleStore: nil)
    }

    private func file(_ flows: [TrafficFlow] = [], version: Int = CaptureFile.bodyVersion) -> CaptureFile {
        CaptureFile(version: version, flows: flows, selectedID: flows.first?.id,
                    filter: "", scope: .all, evicted: 0, released: 0)
    }

    private func row(_ id: String = "retained") -> TrafficFlow {
        TrafficFlow(id: id, method: "GET", url: "https://synthetic.example/", started: 1, ended: 2, status: 422)
    }

    private func write(_ capture: CaptureFile) throws -> URL {
        let url = try makeTemporaryDirectory(mode: 0o700).appendingPathComponent("synthetic.mitten")
        try capture.write(to: url)
        return url
    }

    func testOnlySuccessfulNativeOpenCreatesContextIncludingEmptyV1AndV2() async throws {
        for version in [CaptureFile.previewVersion, CaptureFile.bodyVersion] {
            for rows in [[], [row()]] {
                let url = try write(file(rows, version: version))
                let imported = try CaptureFile.read(from: url)
                XCTAssertEqual(imported.source, .native)
                XCTAssertEqual(CaptureFile.Imported(capture: imported.capture).source, .unspecified)
                let capture = session()
                try capture.store.restore(imported, name: url.lastPathComponent)
                XCTAssertNil(capture.savedCLIContext)
                try await capture.openCapture(from: url)
                let context = try XCTUnwrap(capture.savedCLIContext)
                XCTAssertTrue(capture.matchesSavedCLIContext(context))
                XCTAssertEqual(context.window, capture.fileOpenContext.window)
                XCTAssertEqual(context.presentation, capture.store.presentationID)
                XCTAssertEqual(context.revision, capture.store.cliContentRevision)
                XCTAssertNil(session().savedCLIContext)
            }
        }
    }

    func testContextObservationTracksAdoptionAndInvalidation() async throws {
        let capture = session()
        let adopted = expectation(description: "Native adoption updates eligibility")
        withObservationTracking { XCTAssertNil(capture.savedCLIContext) } onChange: { adopted.fulfill() }
        try await capture.openCapture(from: write(file()))
        await fulfillment(of: [adopted], timeout: 1)
        let invalidated = expectation(description: "File work updates eligibility")
        withObservationTracking { XCTAssertNotNil(capture.savedCLIContext) } onChange: { invalidated.fulfill() }
        capture.fileBusy = true
        capture.fileBusy = false
        await fulfillment(of: [invalidated], timeout: 1)
        XCTAssertNil(capture.savedCLIContext)
    }

    func testHARAndUnknownImportsNeverCreateNativeAdoption() async throws {
        let entry = #"{"startedDateTime":"2026-01-01T00:00:00Z","time":1,"request":{"method":"GET","url":"https://synthetic.example/"},"response":{"status":200}}"#
        for entries in ["", entry] {
            let url = try makeTemporaryDirectory(mode: 0o700).appendingPathComponent("synthetic.har")
            try Data("{\"log\":{\"version\":\"1.2\",\"entries\":[\(entries)]}}".utf8).write(to: url)
            let imported = try HARImport.read(from: url, storedLimit: 0)
            XCTAssertEqual(imported.source, .har)
            let capture = session()
            try await capture.openCapture(from: url)
            XCTAssertNil(capture.savedCLIContext)
            let renamed = url.deletingLastPathComponent().appendingPathComponent("renamed.mitten")
            try FileManager.default.copyItem(at: url, to: renamed)
            do { try await capture.openCapture(from: renamed); XCTFail("Native parser accepted HAR") } catch {}
            XCTAssertNil(capture.savedCLIContext)
            // Even a custom reader adopting HAR under a native-looking filename cannot promote it.
            let custom = CaptureSession(readCapture: { _, _, _ in imported }, defaults: scratchDefaults(), savedRuleStore: nil)
            try await custom.openCapture(from: renamed)
            XCTAssertNil(custom.savedCLIContext)
        }
        let unknown = CaptureFile.Imported(capture: file([row()]))
        let capture = CaptureSession(readCapture: { _, _, _ in unknown }, defaults: scratchDefaults(), savedRuleStore: nil)
        try await capture.openCapture(from: URL(fileURLWithPath: "/synthetic-not-read.mitten"))
        XCTAssertNil(capture.savedCLIContext)
        capture.parcelSamplePresentation = capture.store.presentationID
        XCTAssertTrue(capture.isParcelSample)
        XCTAssertNil(capture.savedCLIContext)
    }

    func testReopenReplacementAndFailedOpenInvalidateOldContext() async throws {
        let capture = session()
        let url = try write(file([row()]))
        try await capture.openCapture(from: url)
        let first = try XCTUnwrap(capture.savedCLIContext)
        try await capture.openCapture(from: url)
        let second = try XCTUnwrap(capture.savedCLIContext)
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(capture.matchesSavedCLIContext(first))
        let retained = capture.store.flows
        let invalid = url.deletingLastPathComponent().appendingPathComponent("invalid.mitten")
        try Data("invalid synthetic input".utf8).write(to: invalid)
        do { try await capture.openCapture(from: invalid); XCTFail("Accepted malformed native file") } catch {}
        XCTAssertEqual(capture.store.flows, retained)
        XCTAssertNil(capture.savedCLIContext)
        XCTAssertFalse(capture.matchesSavedCLIContext(second))
        try await capture.openCapture(from: url)
        try capture.store.restore(CaptureFile.read(from: url), name: "same-name.mitten")
        XCTAssertNil(capture.savedCLIContext)
    }

    func testFileWorkCancellationAndFailedSaveCannotRestoreEligibility() async throws {
        let capture = session()
        let url = try write(file([row()]))
        try await capture.openCapture(from: url)
        let context = try XCTUnwrap(capture.savedCLIContext)
        // This is the same operation lock Open, Save and Export set before suspension.
        capture.fileBusy = true
        XCTAssertNil(capture.savedCLIContext)
        capture.fileBusy = false
        XCTAssertFalse(capture.matchesSavedCLIContext(context))
        try await capture.openCapture(from: url)
        let cancelled = Task { try await capture.openCapture(from: url) }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled Open adopted a file") } catch is CancellationError {}
        XCTAssertNil(capture.savedCLIContext)
        XCTAssertEqual(capture.store.order, ["retained"])
        try await capture.openCapture(from: url)
        do { try await capture.saveCapture(to: url.appendingPathComponent("missing")); XCTFail("Saved into a regular file") } catch {}
        XCTAssertNil(capture.savedCLIContext)
        XCTAssertFalse(capture.fileBusy)
    }

    func testValidatedNativeFileThatCannotBeAdoptedDoesNotKeepOldToken() async throws {
        let capture = session(store: FlowStore(rowLimit: 1))
        try await capture.openCapture(from: write(file([row()])))
        XCTAssertNotNil(capture.savedCLIContext)
        let tooMany = try write(file([row(), row("second")]))
        XCTAssertEqual(try CaptureFile.read(from: tooMany).source, .native)
        do { try await capture.openCapture(from: tooMany); XCTFail("Exceeded store retention") } catch {}
        XCTAssertEqual(capture.store.order, ["retained"])
        XCTAssertNil(capture.savedCLIContext)
    }

    func testBrowsingAndBaselinesPreserveContextAndLoadedSnapshot() async throws {
        let capture = session()
        let url = try write(file([row(), row("other")]))
        try await capture.openCapture(from: url)
        let context = try XCTUnwrap(capture.savedCLIContext)
        let retained = capture.store.flows
        capture.store.selectedID = "other"
        let reference = try XCTUnwrap(capture.store.selectedResponseReference)
        capture.store.setResponseBaseline(reference)
        capture.store.setFilter("status:422")
        capture.store.setScope(try XCTUnwrap(TrafficScope.domain("https://synthetic.example/")))
        capture.store.selectedID = "retained"
        capture.store.resetResponseBaseline()
        capture.store.refreshRows()
        capture.store.refreshSelection()
        // Disk changes do not change the loaded snapshot and must never trigger a reopen.
        try Data("changed source bytes".utf8).write(to: url)
        XCTAssertEqual(capture.store.flows, retained)
        XCTAssertTrue(capture.matchesSavedCLIContext(context))
    }

    func testNoteEntryAndApplicationEachAdvanceRevision() async throws {
        let capture = session()
        let url = try write(file([row()]))
        try await capture.openCapture(from: url)
        let context = try XCTUnwrap(capture.savedCLIContext)
        let target = try XCTUnwrap(capture.store.noteTarget(for: "retained"))
        XCTAssertTrue(capture.store.beginNoteEditing(target))
        XCTAssertFalse(capture.store.savedCLIWorkIsIdle)
        XCTAssertNotEqual(capture.store.cliContentRevision, context.revision)
        capture.store.endNoteEditing(target)
        XCTAssertTrue(capture.store.savedCLIWorkIsIdle)
        XCTAssertNil(capture.savedCLIContext)
        try await capture.openCapture(from: url)
        let revision = capture.store.cliContentRevision
        try capture.store.applyNote("synthetic note", to: XCTUnwrap(capture.store.noteTarget(for: "retained")))
        XCTAssertNotEqual(capture.store.cliContentRevision, revision)
        XCTAssertNil(capture.savedCLIContext)
    }

    func testOffSelectionUpsertAndEvictionAdvanceRevision() async throws {
        let capture = session(store: FlowStore(rowLimit: 1))
        try await capture.openCapture(from: write(file([row()])))
        let context = try XCTUnwrap(capture.savedCLIContext)
        _ = capture.store.upsert(.init(sessionID: "offline", type: .response, method: "GET",
                                      url: "https://off-host.example/", status: 503), id: "hidden")
        XCTAssertEqual(capture.store.selectedID, "retained")
        XCTAssertNotEqual(capture.store.cliContentRevision, context.revision)
        XCTAssertNil(capture.savedCLIContext)
        let revision = capture.store.cliContentRevision
        capture.store.enforceLimits()
        XCTAssertNil(capture.store.flows["hidden"])
        XCTAssertNotEqual(capture.store.cliContentRevision, revision)
    }

    func testPreviewReleaseAndSameSizeStoredEvidenceChangesAdvanceRevision() throws {
        let store = FlowStore(previewLimit: 1)
        _ = store.upsert(.init(sessionID: "offline", type: .response, status: 200,
                              response: .init(body: .init(kind: .text, text: "synthetic preview"))), id: "row")
        var revision = store.cliContentRevision
        store.enforceLimits()
        XCTAssertEqual(store.flows["row"]?.response.body?.kind, .released)
        XCTAssertNotEqual(store.cliContentRevision, revision)
        _ = store.store(.init(flowID: "row", side: .response, bytes: 0, complete: false, reason: .unavailable))
        revision = store.cliContentRevision
        XCTAssertFalse(store.store(.init(flowID: "row", side: .response, bytes: 0, complete: false, reason: .writeFailed)))
        XCTAssertEqual(store.flows["row"]?.response.stored?.reason, .writeFailed)
        XCTAssertNotEqual(store.cliContentRevision, revision)
    }

    func testNativeBodiesReplayWorkAndReleaseInvalidateContext() async throws {
        let folder = try makeTemporaryDirectory(mode: 0o700)
        let root = folder.appendingPathComponent("bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        defer { spool.discardNow() }
        let bytes = Data("synthetic body".utf8)
        _ = try spool.write("retained.response", contents: bytes)
        var flow = row()
        flow.response.stored = StoredBody(bytes: bytes.count, complete: true)
        let url = folder.appendingPathComponent("with-body.mitten")
        try file([flow]).write(to: url, bodyReader: { try spool.open($0) })
        let capture = session(store: FlowStore(storedLimit: BodyFormat.diskSize(bytes.count), replaySpoolRoot: root))
        defer { capture.store.discardBodiesNow() }
        try await capture.openCapture(from: url)
        let context = try XCTUnwrap(capture.savedCLIContext)
        XCTAssertEqual(capture.store.storedBytes, BodyFormat.diskSize(bytes.count))
        capture.store.replayJobs["synthetic-job"] = .init(responseBudget: capture.store.storedLimit)
        XCTAssertFalse(capture.store.savedCLIWorkIsIdle)
        XCTAssertNil(capture.savedCLIContext)
        capture.store.enforceLimits()
        XCTAssertEqual(capture.store.flows[flow.id]?.response.stored?.released, true)
        XCTAssertNotEqual(capture.store.cliContentRevision, context.revision)
        capture.store.replayJobs.removeAll()
        XCTAssertNil(capture.savedCLIContext)
    }

    func testStartCloseQuitAndPresentationReplacementInvalidateContext() async throws {
        let url = try write(file([row()]))
        let starting = session()
        try await starting.openCapture(from: url)
        _ = starting.beginRun()
        XCTAssertNil(starting.savedCLIContext)
        starting.closeWindow() // No engine or socket was started.
        let capture = session()
        try await capture.openCapture(from: url)
        let context = try XCTUnwrap(capture.savedCLIContext)
        capture.closeWindow()
        XCTAssertFalse(capture.matchesSavedCLIContext(context))
        try await capture.openCapture(from: url)
        let reopened = try XCTUnwrap(capture.savedCLIContext)
        capture.store.presentationID = "replacement"
        capture.store.presentationID = reopened.presentation
        XCTAssertNil(capture.savedCLIContext)
        try await capture.openCapture(from: url)
        capture.quit()
        XCTAssertNil(capture.savedCLIContext)
        let live = session()
        live.store.begin("synthetic-live")
        _ = live.store.upsert(.init(sessionID: "synthetic-live", type: .response, status: 200), id: "live")
        live.store.end()
        XCTAssertNil(live.savedCLIContext)
    }
}
