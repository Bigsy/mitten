import AppKit
import XCTest
@testable import Mitten

@MainActor
final class RedactedReportRoutingTests: LiveCaptureTestCase {
    private final class SheetWindow: NSWindow {
        var simulatedSheet: NSWindow?
        var simulatedVisible = true
        override var attachedSheet: NSWindow? { simulatedSheet }
        override var isVisible: Bool { simulatedVisible }
    }

    func testColdReportDeliverySuppressesStartupAndNeverRoutesAsCapture() throws {
        let url = URL(fileURLWithPath: "/tmp/Review.MITTENREPORT")
        let launch = MittenLaunch(preview: false)
        launch.application(NSApplication.shared, open: [url])
        XCTAssertNil(launch.document)
        XCTAssertNil(launch.reportDocument?.window)
        XCTAssertTrue(launch.launchedForDocument)
        XCTAssertTrue(launch.windowOpenedForDocument)
        launch.finishLaunching(openApplication: true)

        var startup = TrafficStartup()
        startup.offerFirstUse(eligible: true, ordinaryOpening: launch.ordinaryOpening,
                              documentOpening: launch.windowOpenedForDocument)
        XCTAssertFalse(startup.showingInvitation)
        XCTAssertFalse(startup.shouldStart(launched: launch.finished, launchedForDocument: launch.launchedForDocument,
            preview: false, openingDocument: launch.windowOpenedForDocument, captureOff: false, canStart: true))

        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        launch.windowAppeared(capture)
        var delivered: [TrafficWindow.ReportOpen] = []
        func deliver(canOpen: Bool = true, nativeModal: Bool = false) -> Bool {
            TrafficWindow.ReportOpen.deliverDocument(from: launch, capture: capture, canOpen: canOpen,
                                                     nativeModal: nativeModal) { delivered.append($0) }
        }
        XCTAssertTrue(deliver(canOpen: false))
        XCTAssertTrue(deliver(nativeModal: true))
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertTrue(deliver())
        XCTAssertEqual(delivered.first?.url, url)
        XCTAssertEqual(delivered.first?.window, capture.windowGeneration)
        XCTAssertFalse(deliver())
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.store.openedFileName)
        XCTAssertTrue(capture.allAppsStarts.isEmpty)
    }

    func testMixedFinderDeliveryKeepsFirstCaptureAndQueuesBoundedReports() {
        let launch = MittenLaunch(preview: false)
        let first = URL(fileURLWithPath: "/tmp/first.mitten")
        let second = URL(fileURLWithPath: "/tmp/second.har")
        let reports = (0...MittenLaunch.reportDocumentLimit).map {
            URL(fileURLWithPath: "/tmp/report-\($0).mittenreport")
        }
        launch.application(NSApplication.shared, open: [reports[0], first, second] + Array(reports.dropFirst()))
        XCTAssertEqual(launch.takeDocument()?.url, first)
        XCTAssertNil(launch.takeDocument())
        XCTAssertEqual(launch.reportDocuments.map(\.url), Array(reports.prefix(MittenLaunch.reportDocumentLimit)))
        XCTAssertTrue(launch.reportOverflow)
        for url in reports.prefix(MittenLaunch.reportDocumentLimit) {
            XCTAssertEqual(launch.takeReportDocument()?.url, url)
        }
        XCTAssertNil(launch.takeReportDocument())
        XCTAssertTrue(launch.takeReportOverflow())
        XCTAssertFalse(launch.takeReportOverflow())

        let preview = MittenLaunch(preview: true)
        preview.application(NSApplication.shared, open: [reports[0], first])
        XCTAssertNil(preview.document)
        XCTAssertNil(preview.reportDocument)
        XCTAssertFalse(preview.windowOpenedForDocument)
    }

    func testReportQueuedForClosedWindowIsCancelled() {
        let launch = MittenLaunch(preview: false)
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        launch.finishLaunching(openApplication: true)
        launch.windowAppeared(capture)
        let report = URL(fileURLWithPath: "/tmp/synthetic.mittenreport")
        launch.receive(report)
        XCTAssertEqual(launch.reportDocument?.window, capture.windowGeneration)
        XCTAssertFalse(launch.windowOpenedForDocument, "A warm report leaves startup and guide state intact.")
        launch.windowClosed()
        capture.closeWindow()
        XCTAssertNil(launch.reportDocument)
        // Even if a window generation changes before launch observes its close, stale delivery is dropped.
        launch.windowAppeared(capture)
        launch.receive(report)
        capture.closeWindow()
        XCTAssertTrue(TrafficWindow.ReportOpen.deliverDocument(from: launch, capture: capture, canOpen: true,
            nativeModal: false) { _ in XCTFail("A stale report was delivered") })
        XCTAssertNil(launch.reportDocument)
    }

    func testSceneDeliveryAfterClosingInspectorSuppressesStartupBeforeFirstURL() {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let launch = MittenLaunch(preview: false)
        launch.finishLaunching(openApplication: true)
        var startup = TrafficStartup()
        launch.windowAppeared(capture)
        launch.windowClosed()
        startup.windowClosed()
        capture.closeWindow()
        launch.windowAppeared(capture, openingDocument: true)
        XCTAssertTrue(launch.windowOpenedForDocument)
        XCTAssertFalse(startup.shouldStart(launched: launch.finished, launchedForDocument: launch.launchedForDocument,
            preview: false, openingDocument: launch.windowOpenedForDocument, captureOff: false, canStart: true))
        let report = URL(fileURLWithPath: "/tmp/first.mittenreport")
        launch.receiveExternalDocuments([report], event: nil)
        launch.application(NSApplication.shared, open: [])
        XCTAssertEqual(launch.reportDocuments.map(\.url), [report])
        XCTAssertEqual(launch.reportDocument?.window, capture.windowGeneration)
        XCTAssertNil(launch.document)
        XCTAssertTrue(capture.allAppsStarts.isEmpty)
    }

    func testSceneAndDelegateShareOnePendingCaptureAndBoundedReportQueue() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let launch = MittenLaunch(preview: false)
        launch.finishLaunching(openApplication: true)
        launch.windowAppeared(capture)
        let first = URL(fileURLWithPath: "/tmp/first.MITTEN")
        let report = URL(fileURLWithPath: "/tmp/review.mittenreport")
        let next = URL(fileURLWithPath: "/tmp/another.har")
        let second = URL(fileURLWithPath: "/tmp/second.MITTENREPORT")
        let remote = try XCTUnwrap(URL(string: "https://parcel.test/ignored.mittenreport"))
        let incoming = [remote, URL(fileURLWithPath: "/tmp/ignored.json"), report, first, next]
        let event = NSAppleEventDescriptor(string: "batch")
        for url in incoming { launch.receiveExternalDocuments([url], event: event) }
        launch.receiveExternalDocuments([next, second], event: event)
        XCTAssertEqual(launch.takeDocument()?.url, first)
        XCTAssertNil(launch.document)
        XCTAssertEqual(launch.reportDocuments.map(\.url), [report, second])
        launch.receiveExternalDocuments([next], event: nil)
        XCTAssertEqual(launch.takeDocument()?.url, next)
        let preview = MittenLaunch(preview: true)
        for url in incoming { preview.receiveExternalDocuments([url], event: event) }
        XCTAssertTrue(preview.reportDocuments.isEmpty)
        XCTAssertNil(preview.document)
    }

    func testLaterFinderChoiceReplacesThePendingCaptureWhileAReportWaits() async {
        let launch = MittenLaunch(preview: false)
        let first = URL(fileURLWithPath: "/tmp/first.mitten")
        let second = URL(fileURLWithPath: "/tmp/second.har")
        let report = URL(fileURLWithPath: "/tmp/review.mittenreport")
        launch.setWindowHasModal(true)
        launch.application(NSApplication.shared, open: [first, second, report])
        XCTAssertEqual(launch.document?.url, first)
        launch.application(NSApplication.shared, open: [second, first])
        XCTAssertEqual(launch.document?.url, second)
        let event = NSAppleEventDescriptor(string: "choose")
        launch.receiveExternalDocuments([first], event: event)
        await Task.yield()
        launch.receiveExternalDocuments([second], event: event)
        XCTAssertEqual(launch.document?.url, first)
        let laterEvent = NSAppleEventDescriptor(string: "choose")
        launch.receiveExternalDocuments([second], event: laterEvent)
        XCTAssertEqual(launch.document?.url, second)
        XCTAssertEqual(launch.reportDocuments.map(\.url), [report])
    }

    func testOpeningAndReviewingReportDuringLiveCapturePreservesExistingCLIAccess() async throws {
        let folder = try makeTemporaryDirectory(mode: 0o700)
        let (capture, engine, session, _) = try await liveAllApps(
            store: FlowStore(replaySpoolRoot: folder.appendingPathComponent("spool")),
            ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close(); capture.store.discardBodiesNow() }
        capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "live",
                                         method: "GET", url: "https://example.test/live", started: 1)])
        try CLIInspector.start(capture: capture, host: "example.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        let credential = access.grantPath
        XCTAssertFalse(credential.isEmpty)
        let context = capture.fileOpenContext
        let before = capture.store.snapshot()

        let report = try RedactedReport.project(
            [TrafficFlow(id: "other", method: "GET", url: "https://parcel.test/orders", status: 200)], scope: .filtered)
        let url = folder.appendingPathComponent("review.mittenreport")
        try RedactedReportFile.stage(report, to: url).commitNew()
        let launch = MittenLaunch(preview: false)
        launch.finishLaunching(openApplication: true)
        launch.windowAppeared(capture)
        launch.receiveExternalDocuments([url], event: nil)
        launch.application(NSApplication.shared, open: [])
        XCTAssertNil(launch.document)
        var review: RedactedReportSession?
        XCTAssertTrue(TrafficWindow.ReportOpen.deliverDocument(from: launch, capture: capture, canOpen: true,
            nativeModal: false) { delivered in
                let viewer = RedactedReportSession(window: delivered.window, isPreview: false)
                viewer.prepare(make: { try RedactedReportFile.read(from: delivered.url) }) { true }
                review = viewer
            })
        let viewer = try XCTUnwrap(review)
        await eventually("read-only report to load") { !viewer.busy }
        XCTAssertEqual(viewer.report, report)
        XCTAssertFalse(viewer.isPreview)
        XCTAssertEqual(capture.fileOpenContext, context)
        XCTAssertEqual(capture.store.snapshot().flows, before.flows)
        XCTAssertEqual(capture.store.selectedID, before.selectedID)
        XCTAssertEqual(capture.phase, .live)
        XCTAssertIdentical(capture.cliAccess, access)
        XCTAssertTrue(FileManager.default.fileExists(atPath: credential))
        XCTAssertNil(capture.store.openedFileName)
    }

    func testCommandsAndSnapshotsRequireSettledSelectionAndFilter() async throws {
        let store = FlowStore()
        let session = "report-commands"
        XCTAssertFalse(RedactedReportCommands(store: store, available: true).canCreate)
        XCTAssertTrue(RedactedReportCommands(store: store, available: true).canOpen)
        store.begin(session)
        store.apply((0..<150).map { index in
            .event(FlowEvent(sessionID: session, type: .response, flowID: String(index), method: "GET",
                             url: "https://parcel.test/orders", status: 200,
                             response: .init(headers: [Header("Content-Type", "application/json")])))
        }, from: session)
        store.selectedID = "4"
        XCTAssertTrue(RedactedReportCommands(store: store, available: true).selection)
        XCTAssertTrue(RedactedReportCommands(store: store, available: true).filtered)
        XCTAssertFalse(RedactedReportCommands(store: store, available: false).canCreate)
        XCTAssertEqual(RedactedReportCommands.snapshot(.selection, in: store)?.map(\.id), ["4"])
        XCTAssertEqual(RedactedReportCommands.snapshot(.filtered, in: store)?.map(\.id), store.visibleRows.map(\.id))
        store.toggleContentFilter(.json)
        XCTAssertTrue(store.awaitingContentResults)
        let pending = RedactedReportCommands(store: store, available: true)
        XCTAssertFalse(pending.selection)
        XCTAssertFalse(pending.filtered)
        XCTAssertNil(RedactedReportCommands.snapshot(.selection, in: store))
        XCTAssertNil(RedactedReportCommands.snapshot(.filtered, in: store))
        await eventually("content filter to settle") {
            RedactedReportCommands(store: store, available: true).selection
        }
    }

    func testFilteredReviewFreezesMixedTrafficAndPublishesOnlyTheReviewedEvidence() async throws {
        let store = FlowStore()
        let session = "private-parcel-session"
        let marker = "private-parcel-token-4821"
        let secret = Data(marker.utf8)
        let host = "private-parcel.test"
        let url = "https://\(host)/\(marker)?auth=\(marker)"
        store.begin(session)
        let order = FlowEvent(sessionID: session, type: .response, flowID: "order", method: "POST",
                              url: url, started: 1, ended: 1.05, status: 422,
                              request: .init(headers: [Header("Authorization", marker)],
                                             body: .init(kind: .text, text: marker)),
                              response: .init(body: .init(kind: .text, text: "private-☃")))
        let message = WebSocketEvent(kind: .text, sequence: 1, timestamp: 3, fromClient: true,
                                     byteCount: secret.count, payload: secret)
        store.apply([
            .event(order),
            .event(.init(sessionID: session, type: .response, flowID: "socket", method: "GET",
                         url: url, started: 2, status: 101)),
            .event(.init(sessionID: session, type: .websocket, flowID: "socket",
                         webSocket: .init(kind: .open, sequence: 0, timestamp: 2))),
            .event(.init(sessionID: session, type: .websocket, flowID: "socket", webSocket: message)),
            .event(.init(sessionID: session, type: .tunnel, flowID: "tunnel", started: 3.5,
                         state: "open", key: host, sni: host)),
            .event(.init(sessionID: session, type: .request, flowID: "interrupted", method: "GET",
                         url: url, started: 4))
        ], from: session)
        store.selectedID = "order"
        try store.applyNote("private-note-\(marker)", to: XCTUnwrap(store.noteTarget(for: "order")))
        store.end()
        store.setFilter("status:422")
        XCTAssertEqual(RedactedReportCommands.snapshot(.filtered, in: store)?.map(\.id), ["order"])
        store.setFilter("")
        let original = store.snapshot()
        let flows = try XCTUnwrap(RedactedReportCommands.snapshot(.filtered, in: store))
        XCTAssertEqual(flows.map(\.id), store.visibleRows.map(\.id))
        let review = RedactedReportSession(window: UUID(), isPreview: true)
        review.prepare(make: { try RedactedReport.project(flows, scope: .filtered) }) { true }
        await eventually("filtered review to finish") { !review.busy }
        let frozen = try XCTUnwrap(review.report)
        XCTAssertEqual(frozen.rows.count, 4)
        let entries = Dictionary(uniqueKeysWithValues: zip(flows.map(\.id), frozen.rows))
        XCTAssertEqual(entries["order"]?.kind, .http)
        XCTAssertEqual(entries["order"]?.notePresent, true)
        XCTAssertEqual(entries["socket"]?.kind, .webSocket)
        XCTAssertEqual(entries["socket"]?.webSocket?.retainedMessages, .one)
        XCTAssertEqual(entries["tunnel"]?.kind, .opaque)
        XCTAssertNil(entries["tunnel"]?.endpointGroup)
        XCTAssertEqual(entries["interrupted"]?.outcome, .interrupted)
        XCTAssertEqual(frozen.rows.compactMap(\.endpointGroup), [1, 1, 1])
        XCTAssertEqual(store.snapshot().flows, original.flows)
        XCTAssertEqual(store.selectedID, original.selectedID)

        // A replacement session can reuse an ID without changing the already reviewed report.
        store.begin("new")
        store.apply([.event(.init(sessionID: "new", type: .response, flowID: "order", status: 201))], from: "new")
        let folder = try makeTemporaryDirectory(mode: 0o700)
        let file = folder.appendingPathComponent("Parcel.mittenreport")
        try RedactedReportSession.publish(RedactedReportFile.stage(frozen, to: file), current: { true })
        let reopened = try RedactedReportFile.read(from: file)
        XCTAssertEqual(reopened, frozen)
        XCTAssertEqual(reopened.rows.first?.status, 422)
        let text = try String(contentsOf: file, encoding: .utf8)
        for token in [marker, secret.base64EncodedString(), host, session, "private-", "Authorization", "☃"] {
            XCTAssertFalse(text.contains(token), token)
        }
        let spool = folder.appendingPathComponent("spool")
        XCTAssertThrowsError(try CaptureFile.read(from: file, spoolRoot: spool))
        XCTAssertThrowsError(try HARImport.read(from: file, spoolRoot: spool))
        XCTAssertEqual(store.flows["order"]?.status, 201)
    }

    func testStaleAndCancelledPublicationNeverWritesDestination() async throws {
        let report = try RedactedReport.project([TrafficFlow(id: "r", method: "GET", status: 200)], scope: .selection)
        let url = try makeTemporaryDirectory(mode: 0o700).appendingPathComponent("new.mittenreport")
        let staged = try RedactedReportFile.stage(report, to: url)
        XCTAssertThrowsError(try RedactedReportSession.publish(staged, current: { false })) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let task = Task { @MainActor in
            try RedactedReportSession.publish(staged, current: { true })
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("Cancelled export wrote a file")
        } catch is CancellationError { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try RedactedReportSession.publish(staged, current: { true })
        XCTAssertEqual(try RedactedReportFile.read(from: url), report)
    }

    func testSaveAdmissionChecksNativePanelAndWindowIdentity() {
        let parent = SheetWindow()
        let sheet = SheetWindow()
        let window = UUID()
        let session = UUID()
        parent.simulatedSheet = sheet
        let admission = RedactedReportSaveAdmission(window: window, session: session, parent: parent, sheet: sheet)
        XCTAssertTrue(admission.canCommit(window: window, session: session, parent: parent, otherModal: false))
        sheet.simulatedSheet = NSWindow()
        XCTAssertTrue(admission.isCurrent(window: window, session: session, parent: parent))
        XCTAssertFalse(admission.canCommit(window: window, session: session, parent: parent, otherModal: false))
        sheet.simulatedSheet = nil
        XCTAssertFalse(admission.canCommit(window: window, session: session, parent: parent, otherModal: true))
        XCTAssertFalse(admission.canCommit(window: UUID(), session: session, parent: parent, otherModal: false))
        XCTAssertFalse(admission.canCommit(window: window, session: UUID(), parent: parent, otherModal: false))
        XCTAssertFalse(admission.canCommit(window: window, session: session, parent: NSWindow(), otherModal: false))
        parent.simulatedSheet = nil
        XCTAssertFalse(admission.isCurrent(window: window, session: session, parent: parent))
    }

    func testAcceptedSaveWaitsForNativePanelDetachment() async throws {
        let sheet = SheetWindow()
        let panel = NSWindow()
        sheet.simulatedSheet = panel
        var finished = false
        let task = Task { @MainActor in
            try await RedactedReportSession.waitForPanelDetachment(panel, from: sheet, current: { true })
            finished = true
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(finished, "Publication must wait while AppKit still attaches the panel.")
        sheet.simulatedSheet = nil
        try await task.value
        XCTAssertTrue(finished)

        sheet.simulatedSheet = panel
        do {
            try await RedactedReportSession.waitForPanelDetachment(panel, from: sheet, current: { false })
            XCTFail("A stale review waited for a panel it no longer owns")
        } catch is CancellationError { }
    }

    func testReportPanelsUseDedicatedTypeAndNeutralNameWithoutTags() {
        let open = CaptureFilePanels.openRedactedReport()
        let save = CaptureFilePanels.saveRedactedReport()
        let identifiers = ["com.hedworth.mitten.redacted-report"]
        XCTAssertEqual(open.allowedContentTypes.map(\.identifier), identifiers)
        XCTAssertEqual(save.allowedContentTypes.map(\.identifier), identifiers)
        XCTAssertFalse(open.allowsMultipleSelection)
        XCTAssertFalse(open.resolvesAliases)
        XCTAssertFalse(save.showsTagField)
        // AppKit can represent the empty tag set as nil with the field hidden.
        XCTAssertEqual(save.tagNames ?? [], [])
        XCTAssertEqual(save.nameFieldStringValue, "Redacted Report.mittenreport")
    }
}
