import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class CLIOfferTests: LiveCaptureTestCase {
    private actor ReadGate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var opened = false
        func wait() async {
            if !opened { await withCheckedContinuation { waiters.append($0) } }
        }
        func open() { opened = true; waiters.forEach { $0.resume() }; waiters.removeAll() }
    }

    private final class GatedWire: WireSource, @unchecked Sendable {
        let entered: XCTestExpectation
        let release: DispatchSemaphore
        var length: Int { 16 }
        init(entered: XCTestExpectation, release: DispatchSemaphore) {
            self.entered = entered
            self.release = release
        }
        func read(_ range: Range<Int>) throws -> Data {
            entered.fulfill()
            release.wait()
            return Data(repeating: 7, count: range.count)
        }
    }
    private func offer(_ access: CLIInspector, _ alias: String, id: UUID = UUID()) -> CLIReply {
        access.reply(.init(action: "offer", ids: [alias], operationID: id.uuidString))
    }

    private func cardGrant(control: Bool) async throws -> (CaptureSession, FakeEngine, String, CLIInspector) {
        if !control {
            let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
            try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
            return (capture, engine, session, try XCTUnwrap(capture.cliAccess))
        }
        let defaults = scratchDefaults()
        defaults.set(true, forKey: CaptureSession.captureOffKey)
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        try CLIInspector.startControl(capture: capture, host: "api.parcel.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        let socket = try EventSocket()
        capture.prepareCLIEngineForTesting = { _ in (socket, .empty()) }
        XCTAssertNil(access.reply(.init(action: "captureStart", operationID: UUID().uuidString)).error)
        await eventually("control engine attachment") { capture.run?.socket === socket }
        let session = try XCTUnwrap(capture.run?.id)
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await eventually("live control grant") { access.reply(.init(action: "status")).scope?.state == "live" }
        return (capture, engine, session, access)
    }

    /// A fitting-size change precedes AppKit applying the hosting view's new minimum to its window.
    /// Wait for two matching layout observations, including the actual content bounds. A permanently
    /// clipped window never satisfies this; the test does not resize it to the requested fitting size.
    private func settleAccessSheet<Content: View>(_ host: NSHostingView<Content>, in window: NSWindow,
                                                 _ description: String, summary: String? = nil,
                                                 rendered: () -> [CLIAccessSheet.LayoutElement: CGRect],
                                                 ready: () -> Bool = { true }) async {
        var elements: [CLIAccessSheet.LayoutElement] = [.revokeAccess, .done]
        if let summary { elements += [.offerCard, .offerSummary(summary), .openOffer, .dismissOffer] }
        var previous: [CGFloat]?
        await eventually(description) {
            host.layoutSubtreeIfNeeded()
            let fitting = host.fittingSize
            let bounds = host.bounds.size
            let content = window.contentLayoutRect.size
            let frames = rendered()
            let geometry = [fitting.width, fitting.height, bounds.width, bounds.height, content.width, content.height] +
                elements.flatMap { element -> [CGFloat] in
                    guard let frame = frames[element] else { return [] }
                    return [frame.minX, frame.minY, frame.width, frame.height]
                }
            // AppKit can round the border down by one point. Keep the existing clipping allowance.
            let visible = elements.allSatisfy { element in
                guard let frame = frames[element], !frame.isEmpty else { return false }
                return CGRect(origin: .zero, size: bounds).insetBy(dx: -1, dy: -1).contains(frame) &&
                    CGRect(origin: .zero, size: content).insetBy(dx: -1, dy: -1).contains(frame)
            }
            let settled = ready() && visible && abs(fitting.width - content.width) <= 1 &&
                abs(fitting.height - content.height) <= 1 &&
                abs(fitting.width - bounds.width) <= 1 && abs(fitting.height - bounds.height) <= 1
            defer { previous = settled ? geometry : nil }
            return settled && previous == geometry
        }
        XCTAssertEqual(host.fittingSize.width, 480, accuracy: 1)
        XCTAssertLessThanOrEqual(host.fittingSize.height, 600)
        // The full intrinsic form includes both card actions and the revoke/Done footer.
        XCTAssertLessThanOrEqual(host.fittingSize.height, window.contentLayoutRect.height + 1)
        XCTAssertLessThanOrEqual(host.fittingSize.height, host.bounds.height + 1)
        for element in elements {
            guard let frame = rendered()[element] else {
                XCTFail("Missing rendered CLI access element: \(element)")
                continue
            }
            XCTAssertFalse(frame.isEmpty, "\(element)")
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), "Clipped hosting element: \(element), \(frame)")
            let content = CGRect(origin: .zero, size: window.contentLayoutRect.size).insetBy(dx: -1, dy: -1)
            XCTAssertTrue(content.contains(frame), "Clipped window element: \(element), \(frame)")
        }
    }

    func testPreOpenCardFitsCompactReadOnlyAndControlSheetsWithHostileMetadata() async throws {
        try await checkAccessSheetSizing(offerBeforePresentation: false)
    }

    func testPreOpenCardFitsWhenHostileOfferIsPendingBeforePresentation() async throws {
        try await checkAccessSheetSizing(offerBeforePresentation: true)
    }

    private func checkAccessSheetSizing(offerBeforePresentation: Bool) async throws {
        for control in [false, true] {
            let (capture, engine, session, access) = try await cardGrant(control: control)
            defer { capture.stop(); engine.close() }
            capture.receiveForTesting([
                .init(sessionID: session, type: .request, flowID: "offered", method: "POST", url: "https://api.parcel.test/"),
                .init(sessionID: session, type: .response, flowID: "offered", status: 422, statusReason: "Normal reason")
            ])
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            var renderedFrames: [CLIAccessSheet.LayoutElement: CGRect] = [:]
            func sheet() -> some View {
                CLIAccessSheet(capture: capture, request: .manage, canApproveControl: { false })
                    .overlayPreferenceValue(CLIAccessSheet.LayoutAnchors.self) { anchors in
                        GeometryReader { geometry in
                            let frames = anchors.mapValues { geometry[$0] }
                            Color.clear.onChange(of: frames, initial: true) { _, frames in renderedFrames = frames }
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
            }
            var host = NSHostingView(rootView: sheet())
            window.contentView = host
            await settleAccessSheet(host, in: window, "initial grant form and native content bounds settle",
                                    rendered: { renderedFrames })
            let withoutCard = host.fittingSize.height
            let hostile = String(repeating: "UNTRUSTED\n", count: 10_000)
            func sendHostileMetadata() {
                capture.receiveForTesting([
                    .init(sessionID: session, type: .request, flowID: "offered", method: hostile),
                    .init(sessionID: session, type: .response, flowID: "offered", status: 422, statusReason: hostile)
                ])
            }
            if offerBeforePresentation {
                // Replace the no-card form with a new sheet whose initial onChange receives a pending offer.
                // Preserve the compact window size; only native hosting constraints may grow it.
                window.contentView = nil
                sendHostileMetadata()
            }
            let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
            XCTAssertNil(offer(access, alias).error)
            if offerBeforePresentation {
                renderedFrames = [:]
                host = NSHostingView(rootView: sheet())
                window.contentView = host
            }
            await settleAccessSheet(host, in: window, "offer card grows the compact native content area",
                                    summary: offerBeforePresentation ? "OTHER · 422" : "POST · 422",
                                    rendered: { renderedFrames }) {
                host.fittingSize.height > withoutCard + 50
            }
            let cardHeight = host.fittingSize.height
            if !offerBeforePresentation {
                sendHostileMetadata()
                await settleAccessSheet(host, in: window, "hostile metadata renders without clipping the card or revoke footer",
                                        summary: "OTHER · 422", rendered: { renderedFrames })
                XCTAssertEqual(host.fittingSize.height, cardHeight, accuracy: 1)
            }
            print("CLI offer card control=\(control), pending before presentation=\(offerBeforePresentation): 480 × \(cardHeight)")
            XCTAssertEqual(capture.store.flows["offered"]?.method, hostile)
            XCTAssertEqual(capture.store.flows["offered"]?.statusReason, hostile)
        }
    }

    func testOfferThroughExecutablePreservesSelectionScopeAndBodyQuery() async throws {
        let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        let source = UUID().uuidString
        capture.store.apply([.event(.init(sessionID: session, type: .request, flowID: source, method: "POST",
                                         url: "https://api.parcel.test/private?token=NEVER-OUT",
                                         request: .init(headers: [Header("Authorization", "NEVER-OUT")])) )], from: session)
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        capture.store.selectedID = source
        let otherScope = try XCTUnwrap(TrafficScope.domain("https://other.test/"))
        capture.store.setScope(otherScope)
        capture.store.setFilter("body:NEVER-OUT")
        let selected = capture.store.selectedID
        let selectionRevision = capture.store.selectionRevision
        let navigation = capture.store.explicitNavigationRevision
        let queryRevision = capture.store.filterApplication.id
        let cli = try cliCommand(grant: access.grantPath)
        let reply = try await cli(["flows", "offer", alias, "--json"])
        XCTAssertEqual(reply.offer?.state, "offered")
        XCTAssertTrue(reply.rows.isEmpty)
        XCTAssertNil(reply.value)
        XCTAssertNil(reply.cursor)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(reply), as: UTF8.self).contains("NEVER-OUT"))
        let card = try XCTUnwrap(access.offers.pending)
        XCTAssertEqual(access.offeredFlow(card)?.id, source)
        XCTAssertEqual(capture.store.selectedID, selected)
        XCTAssertEqual(capture.store.selectionRevision, selectionRevision)
        XCTAssertEqual(capture.store.explicitNavigationRevision, navigation)
        XCTAssertEqual(capture.store.filterApplication.id, queryRevision)
        XCTAssertEqual(capture.store.filter, "body:NEVER-OUT")
        XCTAssertEqual(capture.store.scope, otherScope)
        XCTAssertEqual(offer(access, source).error, "notFound")
        XCTAssertEqual(offer(access, UUID().uuidString).error, "notFound")
        capture.stop()
        XCTAssertNil(access.offers.pending)
        XCTAssertNil(access.offeredFlow(card))
    }

    func testReceiptIsIndependentOfDismissalFiltersAndSourceEviction() throws {
        let store = FlowStore(rowLimit: 2)
        let capture = CaptureSession(store: store, defaults: scratchDefaults(), savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        defer { capture.cliAccess?.revoke() }
        let access = try XCTUnwrap(capture.cliAccess)
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        let id = UUID()
        let first = offer(access, alias, id: id)
        let card = try XCTUnwrap(access.offers.pending)
        access.offers.dismiss(card)
        store.setFilter("header:secret")
        let repeated = offer(access, alias, id: id)
        XCTAssertEqual(repeated.offer, first.offer)
        XCTAssertTrue(repeated.rows.isEmpty)
        XCTAssertNil(access.offers.pending)
        XCTAssertEqual(offer(access, UUID().uuidString, id: id).error, "invalidRequest")
        // A duplicate cannot resurrect a consumed offer even after its local authority is invalidated.
        access.offers.invalidate()
        XCTAssertEqual(offer(access, alias, id: id).offer, first.offer)
        XCTAssertNil(access.offeredFlow(card))
        XCTAssertNil(access.offers.pending)
        XCTAssertEqual(offer(access, alias).error, "offerLimit")
    }

    func testOfferDeadlineExpiresInBackgroundAndRevocationInvalidatesReaders() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false, lifetime: .milliseconds(100))
        let access = try XCTUnwrap(capture.cliAccess)
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        XCTAssertNil(offer(access, alias).error)
        let card = try XCTUnwrap(access.offers.pending)
        XCTAssertNotNil(access.offeredFlow(card))
        await eventually("grant and offer expire without UI or a CLI poll") { capture.cliAccess == nil }
        XCTAssertNil(access.offers.pending)
        XCTAssertNil(access.offeredFlow(card))
    }

    func testOfferGrammarFailsClosed() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        defer { capture.cliAccess?.revoke() }
        let access = try XCTUnwrap(capture.cliAccess)
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        let operation = UUID().uuidString
        let invalid = [CLIRequest(action: "offer", ids: [alias]),
                       CLIRequest(action: "offer", ids: [alias, alias], operationID: operation),
                       CLIRequest(action: "offer", ids: [alias], method: "POST", operationID: operation),
                       CLIRequest(action: "offer", ids: [alias], cursor: 1, operationID: operation),
                       CLIRequest(action: "offer", ids: [alias], runID: operation, operationID: operation),
                       CLIRequest(action: "offer", ids: [alias], timeoutSeconds: 1, operationID: operation),
                       CLIRequest(action: "offer", ids: [alias], operationID: "bad")]
        for request in invalid { XCTAssertEqual(access.reply(request).error, "invalidRequest") }
        XCTAssertNil(access.offers.pending)
    }

    func testBoundedOfferHistoryAndPerOfferDeadlineDoNotDependOnUserActions() async throws {
        let offers = CLIOffers()
        let now = ContinuousClock.now
        let window = UUID()
        func accept(_ index: Int) -> Bool {
            offers.accept(id: UUID(), alias: "alias-\(index)", source: "source-\(index)", window: window,
                          presentation: "fixture", deadline: now + .seconds(300), now: now + .seconds(index))
        }
        XCTAssertTrue(accept(0))
        let original = try XCTUnwrap(offers.pending)
        XCTAssertEqual(original.deadline, now + .seconds(60))
        XCTAssertFalse(accept(0))
        offers.dismiss(original)
        XCTAssertFalse(accept(0))
        for index in 1..<64 { XCTAssertTrue(accept(index)) }
        XCTAssertFalse(accept(64))
        XCTAssertEqual(offers.previous(original.id), original)
        offers.invalidate()
        XCTAssertFalse(offers.isCurrent(original))

        let short = CLIOffers()
        XCTAssertTrue(short.accept(id: UUID(), alias: "alias", source: "source", window: window,
                                   presentation: "fixture", deadline: .now + .milliseconds(30)))
        let target = try XCTUnwrap(short.pending)
        await eventually("offer expires independently of grant and UI") { short.pending == nil }
        XCTAssertFalse(short.isCurrent(target))
        XCTAssertGreaterThan(short.revision, 0)
    }

    func testIndependentInspectorRendersWithoutChangingThePrimaryViewAndInvalidates() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        defer { capture.cliAccess?.revoke() }
        let access = try XCTUnwrap(capture.cliAccess)
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        XCTAssertNil(offer(access, alias).error)
        let target = try XCTUnwrap(access.offers.pending)
        let selected = capture.store.selectedID
        capture.store.setFilter("status:599")
        let navigation = capture.store.explicitNavigationRevision
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 860, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: CLIOfferInspector(capture: capture, access: access, target: target,
                                                           done: { XCTFail("No implicit dismissal") }))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(capture.store.selectedID, selected)
        XCTAssertEqual(capture.store.filter, "status:599")
        XCTAssertEqual(capture.store.explicitNavigationRevision, navigation)
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        access.revoke()
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(access.offeredFlow(target))
        XCTAssertEqual(capture.store.selectedID, selected)
        XCTAssertEqual(capture.store.filter, "status:599")
    }

    func testDelayedTextImageAndHexOpenDoNotPublishAfterOwnerInvalidation() async throws {
        let spool = try SpoolFixture(self).spool()
        let preview = ImagePreview(image: ImagePreviewTests.picture(), pixelWidth: 64, pixelHeight: 40,
                                   format: "PNG", frames: 1, bytes: 16)
        for change in ["revoke", "expiry", "eviction", "presentation"] {
            let (capture, engine, session, _) = try await liveAllApps(store: FlowStore(rowLimit: 1), ruleStore: nil,
                                                                    defaults: scratchDefaults())
            defer { capture.stop(); engine.close() }
            try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false,
                                   lifetime: change == "expiry" ? .milliseconds(150) : .seconds(300))
            let access = try XCTUnwrap(capture.cliAccess)
            capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "offered", method: "GET",
                                             url: "https://api.parcel.test/private")])
            let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
            XCTAssertNil(offer(access, alias).error)
            let target = try XCTUnwrap(access.offers.pending)
            let request = BodyRequest(flowID: "offered", side: .response, stored: .init(bytes: 16, complete: true))
            let gate = ReadGate()
            let started = expectation(description: "\(change): text, image and hex are loading")
            started.expectedFulfillmentCount = 3
            let text = BodyPane { _, _ in
                started.fulfill()
                await gate.wait()
                return BodyText(content: .text("private"), shown: 7, total: 7)
            }
            let image = ImagePane { _, _ in
                started.fulfill()
                await gate.wait()
                return preview
            }
            let hex = HexPager { _, _ in
                started.fulfill()
                await gate.wait()
                return WireBytes(Data(repeating: 7, count: 16))
            }
            let valid = { access.offeredFlow(target) != nil }
            text.show(request, in: spool, isCurrent: valid)
            image.show(request, in: spool, isCurrent: valid)
            hex.show(request, in: spool, isCurrent: valid)
            await fulfillment(of: [started], timeout: 2)
            switch change {
            case "revoke": access.revoke()
            case "expiry": await eventually("deadline without any UI update") { capture.cliAccess == nil }
            case "eviction":
                capture.store.selectedID = nil
                capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "other", method: "GET",
                                                 url: "https://other.test/")])
            default: capture.store.reset()
            }
            XCTAssertFalse(valid(), change)
            // No view teardown or show(nil) occurs before the delayed result returns.
            await gate.open()
            await text.settle()
            await image.settle()
            await hex.settle()
            XCTAssertNil(text.text, change)
            XCTAssertNil(image.preview, change)
            XCTAssertNil(hex.length, change)
            XCTAssertEqual(text.state, .idle, change)
            XCTAssertEqual(image.state, .idle, change)
            XCTAssertEqual(hex.phase, .idle, change)
        }
    }

    func testDelayedHexPageCannotPublishAfterRevocationBeforeViewTeardown() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        XCTAssertNil(offer(access, alias).error)
        let target = try XCTUnwrap(access.offers.pending)
        let entered = expectation(description: "page read is blocked")
        let release = DispatchSemaphore(value: 0)
        let source = GatedWire(entered: entered, release: release)
        let hex = HexPager { _, _ in source }
        let spool = try SpoolFixture(self).spool()
        let request = BodyRequest(flowID: target.source, side: .response, stored: .init(bytes: 16, complete: true))
        hex.show(request, in: spool, isCurrent: { access.offeredFlow(target) != nil })
        await hex.settle()
        var publications = 0
        hex.pageChanged = { _ in publications += 1 }
        hex.want(rows: 0..<1)
        await fulfillment(of: [entered], timeout: 2)
        access.revoke()
        release.signal()
        await hex.settle()
        XCTAssertEqual(publications, 0)
        XCTAssertEqual(hex.keptPageCount, 0)
        XCTAssertEqual(hex.phase, .idle)
        XCTAssertEqual(hex.row(0), .pending)
        let copied = try await hex.copyText(rows: IndexSet(integer: 0))
        XCTAssertNil(copied)
    }

    func testReadSubscriptionsClearImmediatelyOnOwnerAndSourceInvalidation() async throws {
        for change in ["revoke", "expiry", "eviction", "presentation"] {
            let (capture, engine, session, _) = try await liveAllApps(store: FlowStore(rowLimit: 1), ruleStore: nil,
                                                                    defaults: scratchDefaults())
            defer { capture.stop(); engine.close() }
            try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false,
                                   lifetime: change == "expiry" ? .milliseconds(150) : .seconds(300))
            let access = try XCTUnwrap(capture.cliAccess)
            capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "offered", method: "GET",
                                             url: "https://api.parcel.test/private")])
            let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
            let id = UUID()
            let receipt = offer(access, alias, id: id)
            let target = try XCTUnwrap(access.offers.pending)
            var cleared = 0
            _ = access.offers.observeReads(for: target, isCurrent: { access.offeredFlow(target) != nil },
                                           invalidate: { cleared += 1 })
            switch change {
            case "revoke": access.revoke()
            case "expiry": await eventually("deadline cleanup without view teardown") { cleared == 1 }
            case "eviction":
                capture.store.selectedID = nil
                capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "other", method: "GET",
                                                 url: "https://other.test/")])
                XCTAssertEqual(offer(access, alias, id: id).offer, receipt.offer)
            default: capture.store.reset()
            }
            // The lifecycle method has returned; SwiftUI has not been involved.
            XCTAssertEqual(cleared, 1, change)
            access.offers.contentChanged()
            XCTAssertEqual(cleared, 1, "cleanup is idempotent")
        }
    }

    func testPreviewPressurePreservesPendingOfferAndStoredReader() async throws {
        let spool = try SpoolFixture(self).spool()
        let record = try spool.keep(Data("stored target".utf8), "offered")
        let (capture, engine, session, _) = try await liveAllApps(store: FlowStore(previewLimit: 6), bodies: spool, ruleStore: nil,
                                                                defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        capture.receiveForTesting([
            .init(sessionID: session, type: .request, flowID: "offered", method: "GET",
                  url: "https://api.parcel.test/private"),
            .init(sessionID: session, type: .response, flowID: "offered", status: 200,
                  response: .init(body: .init(kind: .text, text: "target"))),
            .init(sessionID: session, type: .stored, bodies: [record]),
            .init(sessionID: session, type: .response, flowID: "selected", method: "GET",
                  url: "https://other.test/", status: 200)
        ])
        capture.store.selectedID = "selected"
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        let operation = UUID()
        let receipt = offer(access, alias, id: operation)
        let target = try XCTUnwrap(access.offers.pending)
        let request = try XCTUnwrap(BodyRequest(flow: try XCTUnwrap(access.offeredFlow(target)), side: .response))
        var cleared = 0
        _ = access.offers.observeReads(for: target, isCurrent: {
            access.offeredBodyIsCurrent(target, request: request, spoolID: spool.id)
        }, invalidate: { cleared += 1 })
        capture.receiveForTesting([.init(sessionID: session, type: .response, flowID: "selected", status: 200,
                                         response: .init(body: .init(kind: .text, text: "new")))])
        XCTAssertEqual(cleared, 0)
        XCTAssertEqual(access.offers.pending, target)
        XCTAssertEqual(access.offeredFlow(target)?.response.body?.kind, .released)
        XCTAssertTrue(access.offeredBodyIsCurrent(target, request: request, spoolID: spool.id))
        XCTAssertEqual(offer(access, alias, id: operation).offer, receipt.offer)
        XCTAssertEqual(capture.store.selectedID, "selected")
        XCTAssertEqual(capture.store.previewBytes, 3)
        XCTAssertEqual(capture.store.released, 1)
        XCTAssertEqual(capture.store.storedBytes, record.diskBytes)
        XCTAssertEqual(capture.store.releasedBodies, 0)
    }

    func testOfferedInspectorKeepsStoredTextReadableWhenPreviewChangesWithTheSameReadKey() async throws {
        let spool = try SpoolFixture(self).spool()
        let defaults = scratchDefaults()
        defaults.set("headers", forKey: TrafficInspector.requestTabKey)
        defaults.set("hex", forKey: TrafficInspector.responseTabKey)
        let (capture, engine, session, _) = try await liveAllApps(bodies: spool, ruleStore: nil, defaults: defaults)
        defer { capture.stop(); engine.close() }
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        let wireText = "RETAINED WIRE TEXT"
        let stored = try spool.keep(Data(wireText.utf8), "offered")
        capture.receiveForTesting([
            .init(sessionID: session, type: .request, flowID: "offered", method: "POST", url: "https://api.parcel.test/private",
                  request: .init(headers: [Header("Content-Type", "multipart/form-data; boundary=parcel")])),
            .init(sessionID: session, type: .response, flowID: "offered", status: 422,
                  response: .init(headers: [Header("Content-Type", "text/plain")],
                                  body: BodyPreview(kind: .text, text: "prefix", truncated: true))),
            .init(sessionID: session, type: .stored, bodies: [stored])
        ])
        let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
        XCTAssertNil(offer(access, alias).error)
        let target = try XCTUnwrap(access.offers.pending)
        let before = try XCTUnwrap(BodyRequest(flow: try XCTUnwrap(access.offeredFlow(target)), side: .response))
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 860, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: CLIOfferInspector(capture: capture, access: access, target: target,
                                                           done: {}, responseTab: .body)
            .defaultAppStorage(defaults))
        window.contentView = host
        func hasWireText(_ view: NSView) -> Bool {
            if let text = view as? NSTextView, text.string.contains(wireText) { return true }
            return view.subviews.contains(where: hasWireText)
        }
        guard await eventually("offered inspector reads the complete stored text", until: {
            host.layoutSubtreeIfNeeded()
            return hasWireText(host)
        }) else { return }
        XCTAssertNotNil(host.firstDescendant(NSTextView.self) { $0.accessibilityLabel() == "Request headers" })
        let form = try XCTUnwrap(host.firstDescendant(NSButton.self) { $0.accessibilityLabel() == "Request form data" })
        form.performClick(nil)
        await eventually("offered inspector changes the request tab locally") {
            host.layoutSubtreeIfNeeded()
            return host.firstDescendant(NSTextView.self) { $0.accessibilityLabel() == "Request headers" } == nil
        }
        for preview in [BodyPreview(kind: .text, text: "new prefix", truncated: true), BodyPreview(kind: .released)] {
            capture.receiveForTesting([.init(sessionID: session, type: .response, flowID: "offered", status: 422,
                                             response: .init(body: preview))])
            let flow = try XCTUnwrap(access.offeredFlow(target))
            XCTAssertEqual(BodyRequest(flow: flow, side: .response), before)
            XCTAssertTrue(access.offeredBodyIsCurrent(target, request: before, spoolID: spool.id))
            // Render the changed preview, with no tab switch or reader-key change.
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            await eventually("stored text survives changing/removing its preview") {
                host.layoutSubtreeIfNeeded()
                return hasWireText(host)
            }
        }
        XCTAssertEqual(defaults.string(forKey: TrafficInspector.requestTabKey), "headers")
        XCTAssertEqual(defaults.string(forKey: TrafficInspector.responseTabKey), "hex")
    }

    func testHexOpenPageAndCopyRejectReplacedStoredRecordWithUnchangedWholePreview() async throws {
        for operation in ["open", "page", "copy"] {
            let spool = try SpoolFixture(self).spool()
            let (capture, engine, session, _) = try await liveAllApps(bodies: spool, ruleStore: nil, defaults: scratchDefaults())
            defer { capture.stop(); engine.close() }
            try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
            let access = try XCTUnwrap(capture.cliAccess)
            let stored = try spool.keep(Data(repeating: 7, count: 16), "offered")
            capture.receiveForTesting([
                .init(sessionID: session, type: .request, flowID: "offered", method: "GET", url: "https://api.parcel.test/"),
                .init(sessionID: session, type: .response, flowID: "offered", status: 422,
                      response: .init(headers: [Header("Content-Type", "text/plain")],
                                      body: .init(kind: .text, text: "0123456789ABCDEF", truncated: false))),
                .init(sessionID: session, type: .stored, bodies: [stored])
            ])
            let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
            XCTAssertNil(offer(access, alias).error)
            let target = try XCTUnwrap(access.offers.pending)
            let before = try XCTUnwrap(access.offeredFlow(target))
            let request = try XCTUnwrap(BodyRequest(flow: before, side: .response))
            let entered = expectation(description: "\(operation) is blocked")
            let release = DispatchSemaphore(value: 0)
            let gate = ReadGate()
            let source = GatedWire(entered: entered, release: release)
            let hex = HexPager { _, _ in
                if operation == "open" { entered.fulfill(); await gate.wait() }
                return source
            }
            hex.show(request, in: spool, isCurrent: {
                access.offeredBodyIsCurrent(target, request: request, spoolID: spool.id)
            })
            var copy: Task<String?, Error>?
            if operation != "open" {
                await hex.settle()
                if operation == "page" { hex.want(rows: 0..<1) }
                else { copy = Task { try await hex.copyText(rows: IndexSet(integer: 0)) } }
            }
            await fulfillment(of: [entered], timeout: 2)
            capture.receiveForTesting([.init(sessionID: session, type: .stored,
                                             bodies: [StoredRecord(flowID: "offered", side: .response, bytes: 32, complete: true)])])
            let after = try XCTUnwrap(access.offeredFlow(target))
            XCTAssertTrue(JSONFieldAvailability.sameRepresentation(before.response, after.response))
            XCTAssertNotEqual(BodyRequest(flow: after, side: .response), request)
            XCTAssertFalse(access.offeredBodyIsCurrent(target, request: request, spoolID: spool.id))
            await gate.open()
            release.signal()
            if let copy { let copied = try await copy.value; XCTAssertNil(copied) }
            await hex.settle()
            XCTAssertNil(hex.length)
            XCTAssertEqual(hex.keptPageCount, 0)
            XCTAssertEqual(hex.row(0), .pending)
        }
    }
}
