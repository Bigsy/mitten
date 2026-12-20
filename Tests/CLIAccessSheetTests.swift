import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class CLIAccessSheetTests: LiveCaptureTestCase {
    private func readOnlyRequest(_ capture: CaptureSession) throws -> CLIAccessSheet.Request {
        try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
    }

    func testWebSocketConsentUsesAnExactHostAndResetsWhenItChanges() {
        var consent = CLIAccessSheet.WebSocketConsent()
        XCTAssertNil(consent.host)
        consent.hostText = "API_gateway"
        XCTAssertEqual(consent.host, "api_gateway")
        XCTAssertNil(CLISavedHost.canonical(consent.hostText))
        XCTAssertFalse(consent.permissions(allowsWrites: true).payloads)
        for host in ["*.parcel.test", "wss://api.parcel.test", "api.parcel.test:443"] {
            consent.hostText = host
            XCTAssertNil(consent.host)
        }
        consent.hostText = "API.PARCEL.TEST."
        XCTAssertEqual(consent.host, "api.parcel.test")
        consent.sharesPayloads = true
        consent.allowsSend = true
        consent.allowsBreakpoints = true
        consent.hostText = "other.parcel.test"
        XCTAssertFalse(consent.sharesPayloads)
        XCTAssertFalse(consent.allowsSend)
        XCTAssertFalse(consent.allowsBreakpoints)
    }

    func testWebSocketWriteOptInsAreIndependentAndNeedPayloadsAndLiveCapture() {
        var consent = CLIAccessSheet.WebSocketConsent()
        consent.hostText = "api.parcel.test"
        consent.sharesPayloads = true
        XCTAssertFalse(consent.permissions(allowsWrites: true).send)
        XCTAssertFalse(consent.permissions(allowsWrites: true).breakpoints)
        consent.allowsSend = true
        XCTAssertTrue(consent.permissions(allowsWrites: true).send)
        XCTAssertFalse(consent.permissions(allowsWrites: true).breakpoints)
        consent.allowsSend = false
        consent.allowsBreakpoints = true
        XCTAssertFalse(consent.permissions(allowsWrites: true).send)
        XCTAssertTrue(consent.permissions(allowsWrites: true).breakpoints)
        consent.allowsSend = true
        let saved = consent.permissions(allowsWrites: false)
        XCTAssertTrue(saved.payloads)
        XCTAssertFalse(saved.send)
        XCTAssertFalse(saved.breakpoints)
        consent.sharesPayloads = false
        XCTAssertFalse(consent.allowsSend)
        XCTAssertFalse(consent.allowsBreakpoints)
        XCTAssertFalse(consent.permissions(allowsWrites: true).payloads)
    }

    func testFreshReadOnlyConsentIsOffAndIndependentOfErrorSharing() async throws {
        let (capture, engine, _, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); engine.close() }
        for allowsError in [false, true] {
            for allowsExplanation in [false, true] {
                var consent = CLIAccessSheet.ReadOnlyConsent()
                XCTAssertFalse(consent.allowsRuleExplanation)
                consent.allowsRuleExplanation = allowsExplanation
                let request = try readOnlyRequest(capture)
                XCTAssertTrue(request.offersRuleExplanation(in: capture, markedRuns: false))
                XCTAssertFalse(request.offersRuleExplanation(in: capture, markedRuns: true))
                try request.shareReadOnly(in: capture, host: "api.parcel.test", allowsError: allowsError,
                                          markedRuns: false, consent: consent)
                let access = try XCTUnwrap(capture.cliAccess)
                XCTAssertEqual(access.allowsRuleExplanation, allowsExplanation)
                XCTAssertEqual(access.allowsError, allowsError)
                XCTAssertEqual(access.cliRevocationTitle(phase: capture.phase), "Stop CLI Sharing")
                XCTAssertFalse(request.canIssue(in: capture, allowsControl: false))
                access.revoke()
                XCTAssertFalse(CLIAccessSheet.ReadOnlyConsent().allowsRuleExplanation)
            }
        }
        // The old constructor remains off even with error consent.
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: true)
        XCTAssertFalse(try XCTUnwrap(capture.cliAccess).allowsRuleExplanation)
    }

    func testOptInCannotIssueThroughSampleMarkedControlOrManageRequests() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        let request = try readOnlyRequest(capture)
        let consent = CLIAccessSheet.ReadOnlyConsent(allowsRuleExplanation: true)
        XCTAssertFalse(request.offersRuleExplanation(in: capture, markedRuns: false))
        XCTAssertThrowsError(try request.shareReadOnly(in: capture, host: "api.parcel.test", allowsError: true,
                                                      markedRuns: false, consent: consent))
        XCTAssertThrowsError(try request.shareReadOnly(in: capture, host: "api.parcel.test", allowsError: false,
                                                      markedRuns: true, consent: consent))
        XCTAssertNil(capture.cliAccess)
        try request.shareReadOnly(in: capture, host: "api.parcel.test", allowsError: false,
                                  markedRuns: false, consent: .init())
        XCTAssertFalse(try XCTUnwrap(capture.cliAccess).allowsRuleExplanation)
        capture.cliAccess?.revoke()
        XCTAssertFalse(CLIAccessSheet.Request.manage.offersRuleExplanation(in: capture, markedRuns: false))
        let idle = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        idle.skipFirstUse()
        let control = try XCTUnwrap(idle.cliControlContext)
        XCTAssertFalse(CLIAccessSheet.Request.control(control).offersRuleExplanation(in: capture, markedRuns: false))
        XCTAssertThrowsError(try CLIAccessSheet.Request.control(control).shareReadOnly(
            in: capture, host: "api.parcel.test", allowsError: false, markedRuns: false, consent: consent))
    }

    func testPausedCaptureRemainsEligibleButStaleFormsCannotCarryOptIn() async throws {
        let policy = CapturePolicyDocument(revision: 1, paused: true)
        for transition in ["presentation", "run", "window", "stop", "file"] {
            let (capture, engine, _, _) = try await liveAllApps(policy: policy, ruleStore: nil, defaults: scratchDefaults())
            defer { capture.stop(); engine.close() }
            let request = try readOnlyRequest(capture)
            XCTAssertTrue(request.offersRuleExplanation(in: capture, markedRuns: false))
            switch transition {
            case "presentation": capture.store.presentationID = UUID().uuidString
            case "run": _ = capture.beginRun()
            case "window": capture.closeWindow()
            case "stop": capture.stop()
            case "file": capture.fileBusy = true
            default: XCTFail("Unknown transition")
            }
            XCTAssertFalse(request.offersRuleExplanation(in: capture, markedRuns: false), transition)
            XCTAssertThrowsError(try request.shareReadOnly(
                in: capture, host: "api.parcel.test", allowsError: false, markedRuns: false,
                consent: .init(allowsRuleExplanation: true)), transition)
            XCTAssertNil(capture.cliAccess)
        }
    }

    func testManagedCLIReadOnlyOwnershipDoesNotQualifyAfterGrantRemoval() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        capture.skipFirstUse()
        try CLIInspector.startControl(capture: capture, host: "api.parcel.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        XCTAssertFalse(access.allowsRuleExplanation)
        let socket = try EventSocket()
        capture.prepareCLIEngineForTesting = { _ in (socket, .empty()) }
        XCTAssertNil(access.reply(.init(action: "captureStart", operationID: UUID().uuidString)).error)
        await eventually("control engine attachment") { capture.run?.socket === socket }
        let session = try XCTUnwrap(capture.run?.id)
        let engine = try FakeEngine(path: socket.path)
        defer { capture.stop(); engine.close() }
        engine.send(WireLine.ready(session))
        await eventually("live managed capture") { capture.phase == .live }
        XCTAssertFalse(CLIAccessSheet.Request.manage.offersRuleExplanation(in: capture, markedRuns: false))
        access.removeGrant()
        let request = try readOnlyRequest(capture)
        XCTAssertTrue(request.canIssue(in: capture, allowsControl: false))
        XCTAssertFalse(request.offersRuleExplanation(in: capture, markedRuns: false))
        XCTAssertThrowsError(try request.shareReadOnly(
            in: capture, host: "api.parcel.test", allowsError: false, markedRuns: false,
            consent: .init(allowsRuleExplanation: true)))
        XCTAssertNil(capture.cliAccess)
    }

    func testLiveProjectMetadataAndMarkedRunFormsCannotIssueExplanation() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let project = try LocalProjectRequest(name: "Synthetic project", http: "", https: "7443",
                                              upstreamCA: URL(fileURLWithPath: "/unused-synthetic-public-ca"))
        // No engine, certificate read or listener: only the production session/store readiness transition.
        let run = capture.beginRun(mode: .project(.init(project)))
        capture.mode = .localProject(name: project.name, details: .init(
            id: run.id, name: project.name, proxyHost: "127.0.0.1", port: 7444,
            origins: project.origins, file: URL(fileURLWithPath: "/unused-synthetic-project")))
        capture.goLive(run, ready: .init(sessionID: run.id, type: .ready))
        defer { capture.stop() }
        let request = try readOnlyRequest(capture)
        XCTAssertTrue(request.canIssue(in: capture, allowsControl: false))
        XCTAssertNotNil(capture.cliRunOrigin)
        for marked in [false, true] {
            XCTAssertFalse(request.offersRuleExplanation(in: capture, markedRuns: marked))
            XCTAssertThrowsError(try request.shareReadOnly(
                in: capture, host: "127.0.0.1", allowsError: false, markedRuns: marked,
                consent: .init(allowsRuleExplanation: true)))
            XCTAssertNil(capture.cliAccess)
        }
    }

    /// Keep the original 480 × 600 compact limit and one-point AppKit rounding allowance.
    /// Native window growth and every rendered control must settle twice; never resize to fittingSize.
    private func settle<Content: View>(_ host: NSHostingView<Content>, in window: NSWindow,
                                      elements: [CLIAccessSheet.LayoutElement],
                                      expectedWidth: CGFloat = 480,
                                      frames: () -> [CLIAccessSheet.LayoutElement: CGRect]) async {
        var previous: [CGFloat]?
        await eventually("consent/Manage form and actual compact content bounds settle") {
            host.layoutSubtreeIfNeeded()
            let fitting = host.fittingSize
            let bounds = host.bounds.size
            let content = window.contentLayoutRect.size
            let rendered = frames()
            let geometry = [fitting.width, fitting.height, bounds.width, bounds.height, content.width, content.height] +
                elements.flatMap { element -> [CGFloat] in
                    guard let frame = rendered[element] else { return [] }
                    return [frame.minX, frame.minY, frame.width, frame.height]
                }
            let visible = elements.allSatisfy { element in
                guard let frame = rendered[element], !frame.isEmpty else { return false }
                return CGRect(origin: .zero, size: bounds).insetBy(dx: -1, dy: -1).contains(frame) &&
                    CGRect(origin: .zero, size: content).insetBy(dx: -1, dy: -1).contains(frame)
            }
            let settled = visible && abs(fitting.width - content.width) <= 1 &&
                abs(fitting.height - content.height) <= 1 && abs(fitting.width - bounds.width) <= 1 &&
                abs(fitting.height - bounds.height) <= 1
            defer { previous = settled ? geometry : nil }
            return settled && previous == geometry
        }
        XCTAssertEqual(host.fittingSize.width, expectedWidth, accuracy: 1)
        XCTAssertLessThanOrEqual(host.fittingSize.height, 600)
        XCTAssertLessThanOrEqual(host.fittingSize.height, host.bounds.height + 1)
        XCTAssertLessThanOrEqual(host.fittingSize.height, window.contentLayoutRect.height + 1)
        for element in elements {
            guard let frame = frames()[element] else { XCTFail("Missing rendered element: \(element)"); continue }
            XCTAssertFalse(frame.isEmpty)
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), "Clipped hosting element: \(element)")
            XCTAssertTrue(CGRect(origin: .zero, size: window.contentLayoutRect.size)
                .insetBy(dx: -1, dy: -1).contains(frame), "Clipped window element: \(element)")
        }
    }

    func testCompactConsentAndOptedInManageKeepStopAndActiveOfferVisible() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let (capture, engine, session, _) = try await liveAllApps(ruleStore: nil, defaults: scratchDefaults())
            defer { capture.stop(); engine.close() }
            capture.receiveForTesting([
                .init(sessionID: session, type: .request, flowID: "host-hint", method: "POST", url: "https://api.parcel.test/")
            ])
            capture.store.selectedID = "host-hint"
            let request = try readOnlyRequest(capture)
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            var errorBinding: Binding<Bool>?
            defer { errorBinding = nil; window.contentView = nil; window.close() }
            var rendered: [CLIAccessSheet.LayoutElement: CGRect] = [:]
            var accessSheet = CLIAccessSheet(capture: capture, request: request, canApproveControl: { false })
            accessSheet.observeErrorConsentForTesting = { errorBinding = $0 }
            let sheet = accessSheet
                .environment(\.colorScheme, scheme)
                .overlayPreferenceValue(CLIAccessSheet.LayoutAnchors.self) { anchors in
                    GeometryReader { geometry in
                        let frames = anchors.mapValues { geometry[$0] }
                        Color.clear.onChange(of: frames, initial: true) { _, frames in rendered = frames }
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
            let host = NSHostingView(rootView: sheet)
            window.contentView = host
            await settle(host, in: window, elements: [.explanationConsent, .explanationDisclosure, .share(enabled: true)], frames: { rendered })
            XCTAssertNil(capture.cliAccess, "Displaying the default-off form cannot issue a grant")
            let error = try XCTUnwrap(errorBinding)
            XCTAssertFalse(error.wrappedValue)
            XCTAssertNil(rendered[.errorDisclosure])
            // Change the actual rendered toggle binding; do not inject an enabled initial state.
            error.wrappedValue = true
            await settle(host, in: window, elements: [.explanationConsent, .explanationDisclosure,
                                                     .errorDisclosure, .share(enabled: true)], frames: { rendered })
            XCTAssertTrue(error.wrappedValue)
            try request.shareReadOnly(in: capture, host: "api.parcel.test", allowsError: true, markedRuns: false,
                                      consent: .init(allowsRuleExplanation: true))
            let access = try XCTUnwrap(capture.cliAccess)
            await settle(host, in: window, elements: [.sharedExplanation, .revokeAccess, .done], frames: { rendered })
            let withoutOffer = host.fittingSize.height
            let hostile = String(repeating: "UNTRUSTED\n", count: 10_000)
            capture.receiveForTesting([
                .init(sessionID: session, type: .request, flowID: "offered", method: hostile, url: "https://api.parcel.test/"),
                .init(sessionID: session, type: .response, flowID: "offered", status: 422, statusReason: hostile)
            ])
            let alias = try XCTUnwrap(access.reply(.init(action: "list")).rows.first?.id)
            XCTAssertNil(access.reply(.init(action: "offer", ids: [alias], operationID: UUID().uuidString)).error)
            await settle(host, in: window, elements: [.sharedExplanation, .revokeAccess, .done, .offerCard,
                                                     .offerSummary("OTHER · 422"), .openOffer, .dismissOffer], frames: { rendered })
            XCTAssertGreaterThan(host.fittingSize.height, withoutOffer + 50)
            XCTAssertEqual(access.cliRevocationTitle(phase: capture.phase), "Stop CLI Sharing")
            access.revoke()
            XCTAssertNil(capture.cliAccess)
        }
    }

    func testSavedConsentStartsBlankAndKeepsDisclosureAndStopVisible() async throws {
        for scheme in [ColorScheme.light, .dark] {
            for width in [CGFloat(480), 900] {
                let directory = try makeTemporaryDirectory(mode: 0o700)
                let url = directory.appendingPathComponent("PRIVATE-SOURCE-NAME.mitten")
                try CaptureFile(flows: [TrafficFlow(id: "PRIVATE-ID", method: "POST", url: "https://private.test/", status: 422)],
                                selectedID: "PRIVATE-ID", filter: "", scope: .all, evicted: 0, released: 0).write(to: url)
                let capture = CaptureSession(store: FlowStore(replaySpoolRoot: directory),
                                             defaults: scratchDefaults(), savedRuleStore: nil)
                try await capture.openCapture(from: url)
                defer { capture.closeWindow() }
                let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: true))
                let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: 600),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                var hostBinding: Binding<String>?
                var errorBinding: Binding<Bool>?
                defer { hostBinding = nil; errorBinding = nil; window.contentView = nil; window.close() }
                var rendered: [CLIAccessSheet.LayoutElement: CGRect] = [:]
                var accessSheet = CLIAccessSheet(capture: capture, request: request, canApproveControl: { true })
                accessSheet.observeSavedHostForTesting = { hostBinding = $0 }
                accessSheet.observeErrorConsentForTesting = { errorBinding = $0 }
                let sheet = accessSheet.environment(\.colorScheme, scheme)
                    .frame(width: width)
                    .overlayPreferenceValue(CLIAccessSheet.LayoutAnchors.self) { anchors in
                        GeometryReader { geometry in
                            let frames = anchors.mapValues { geometry[$0] }
                            Color.clear.onChange(of: frames, initial: true) { _, frames in rendered = frames }
                        }.allowsHitTesting(false).accessibilityHidden(true)
                    }
                let host = NSHostingView(rootView: sheet)
                window.contentView = host
                await settle(host, in: window, elements: [.savedHost, .savedDisclosure, .share(enabled: false)], expectedWidth: width, frames: { rendered })
                let field = try XCTUnwrap(hostBinding)
                XCTAssertEqual(field.wrappedValue, "", "Saved source names and selected hosts cannot prefill approval")
                XCTAssertNil(errorBinding)
                XCTAssertNil(capture.cliAccess)
                XCTAssertNil(rendered[.explanationConsent])
                XCTAssertNil(rendered[.offerCard])
                let longHost = Array(repeating: String(repeating: "a", count: 63), count: 3).joined(separator: ".") + "." + String(repeating: "b", count: 61)
                field.wrappedValue = longHost
                await settle(host, in: window, elements: [.savedHost, .savedDisclosure, .share(enabled: true)], expectedWidth: width, frames: { rendered })
                XCTAssertEqual(window.contentLayoutRect.width, width, accuracy: 1)
                XCTAssertLessThanOrEqual(try XCTUnwrap(rendered[.savedDisclosure]).width, 480)
                try request.shareSaved(in: capture, host: field.wrappedValue)
                await settle(host, in: window, elements: [.savedSharing, .revokeAccess, .done], expectedWidth: width, frames: { rendered })
                XCTAssertNil(rendered[.sharedExplanation])
                XCTAssertNil(rendered[.offerCard])
                XCTAssertEqual(capture.cliAccess?.host, longHost)
            }
        }
    }

    func testOfferSummaryUsesOnlyTheCLIProjectedMethodAndSafeStatus() {
        let hostile = String(repeating: "UNTRUSTED\n", count: 10_000)
        var flow = TrafficFlow(id: "offered")
        flow.method = "POST"
        flow.status = 422
        flow.statusReason = hostile
        XCTAssertEqual(CLIAccessSheet.offerSummary(flow), "POST · 422")
        flow.method = hostile
        XCTAssertEqual(CLIAccessSheet.offerSummary(flow), "OTHER · 422")
        flow.method = "GET"
        flow.methodTruncated = true
        XCTAssertEqual(CLIAccessSheet.offerSummary(flow), "OTHER · 422")
        XCTAssertTrue(flow.detailStatus.contains(hostile), "Full local inspection keeps its original detail")
        flow.status = nil
        flow.error = hostile
        XCTAssertEqual(CLIAccessSheet.offerSummary(flow), "OTHER · Error")
    }

    func testControlAndReplacementRequireSeparateOptIns() {
        var consent = CLIAccessSheet.ControlConsent()
        XCTAssertFalse(consent.permitsControl(requiresReplacement: false))
        XCTAssertFalse(consent.permitsControl(requiresReplacement: true))

        consent.allowsControl = true
        XCTAssertTrue(consent.permitsControl(requiresReplacement: false))
        XCTAssertFalse(consent.permitsControl(requiresReplacement: true))

        consent.replacesStoppedCapture = true
        XCTAssertTrue(consent.permitsControl(requiresReplacement: true))

        consent.allowsControl = false
        XCTAssertFalse(consent.permitsControl(requiresReplacement: true))
    }

    func testPreviewCanOfferParcelReadOnlyAccessWithoutIssuingAGrant() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        XCTAssertNil(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
        try capture.openParcelSample(rememberFirstUse: false)

        let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
        guard case .readOnly = request else { return XCTFail("Expected read-only Parcel access") }
        XCTAssertTrue(request.canIssue(in: capture, allowsControl: false))
        XCTAssertNil(capture.cliAccess)
    }

    func testReplacingParcelInvalidatesThePresentedReadOnlyRequest() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: true))
        XCTAssertTrue(request.canIssue(in: capture, allowsControl: true))

        try capture.openParcelSample(rememberFirstUse: false)
        XCTAssertTrue(capture.canShareWithCLI)
        XCTAssertFalse(request.canIssue(in: capture, allowsControl: true))
    }

    func testVisibleOfferCannotBeRetargetedAndOpeningWaitsForUserAndIdleWork() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        try CLIInspector.start(capture: capture, host: "api.parcel.test", allowsError: false)
        let access = try XCTUnwrap(capture.cliAccess)
        defer { access.revoke() }
        let aliases = access.reply(.init(action: "list")).rows.map(\.id)
        let alias = try XCTUnwrap(aliases.first)
        let receipt = access.reply(.init(action: "offer", ids: [alias], operationID: UUID().uuidString))
        XCTAssertNil(receipt.error)
        let first = try XCTUnwrap(access.offers.pending)
        var presentation = CLIAccessSheet.OfferPresentation()
        presentation.receive(first)
        XCTAssertFalse(presentation.opened)
        // Simulate the next command after its independent rate window, without touching the UI card.
        XCTAssertTrue(access.offers.accept(id: UUID(), alias: aliases.last!, source: "another-row",
                                          window: capture.windowGeneration, presentation: first.presentation,
                                          deadline: .now + .seconds(60), now: .now + .seconds(2)))
        presentation.receive(access.offers.pending)
        XCTAssertEqual(presentation.card, first)
        let selected = capture.store.selectedID
        presentation.open(in: access, allowed: false)
        XCTAssertFalse(presentation.opened)
        presentation.open(in: access, allowed: true)
        XCTAssertTrue(presentation.opened)
        XCTAssertEqual(presentation.card?.source, first.source)
        XCTAssertEqual(capture.store.selectedID, selected)
        var expired = CLIAccessSheet.OfferPresentation()
        expired.receive(first)
        access.revoke()
        expired.open(in: access, allowed: true)
        XCTAssertFalse(expired.opened)
    }
}
