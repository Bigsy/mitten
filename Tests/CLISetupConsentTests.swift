#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class CLISetupConsentTests: XCTestCase {
    private let origin = "https://api.parcel.test:8443"
    private let host = "api.parcel.test"

    private func readyListener() throws -> CaptureSession {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let session = capture.startForTesting(.proxyListener(port: 9191), socket: try EventSocket())
        capture.run?.certificate = .init(der: Data([1, 2, 3]), publicURL: URL(fileURLWithPath: "/unused-public-ca.pem"))
        capture.receiveForTesting([.init(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 9191)])
        capture.currentPolicy?.development = true
        capture.currentPolicy?.httpsDomains = [host]
        capture.developmentCATrusted = true
        return capture
    }

    func testRenderedSetupConsentDefaultsOffAndResetsBeforeIssuance() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let capture = try readyListener()
            defer { capture.stop() }
            let session = try XCTUnwrap(capture.run?.id)
            capture.receiveForTesting([.init(sessionID: session, type: .request, flowID: "selected",
                                             method: "POST", url: origin + "/v1/orders")])
            capture.store.selectedID = "selected"
            let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
            var accessSheet = CLIAccessSheet(capture: capture, request: request, canApproveControl: { false })
            var controls: CLIAccessSheet.ClientSetupControls?
            var errorConsent: Binding<Bool>?
            var rendered: [CLIAccessSheet.LayoutElement: CGRect] = [:]
            accessSheet.observeClientSetupForTesting = { controls = $0 }
            accessSheet.observeErrorConsentForTesting = { errorConsent = $0 }
            let sheet = accessSheet.environment(\.colorScheme, scheme)
                .overlayPreferenceValue(CLIAccessSheet.LayoutAnchors.self) { anchors in
                    GeometryReader { geometry in
                        Color.clear.onChange(of: anchors.mapValues { geometry[$0] }, initial: true) { _, frames in
                            rendered = frames
                        }
                    }.allowsHitTesting(false).accessibilityHidden(true)
                }
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let hostingView = NSHostingView(rootView: sheet)
            window.contentView = hostingView
            defer { controls = nil; errorConsent = nil; window.contentView = nil; window.close() }

            await eventually("default read-only form") {
                hostingView.layoutSubtreeIfNeeded()
                return controls != nil && errorConsent != nil && rendered[.share(enabled: true)] != nil
            }
            let fields = try XCTUnwrap(controls)
            XCTAssertEqual(fields.purpose.wrappedValue, .readOnly)
            XCTAssertEqual(fields.origin.wrappedValue, "", "The selected row must not supply an origin for setup")
            XCTAssertNil(fields.runtime.wrappedValue)
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue)
            XCTAssertNil(rendered[.setupOrigin])
            XCTAssertNil(rendered[.setupCheckConsent])
            XCTAssertNil(capture.cliAccess)
            errorConsent?.wrappedValue = true

            fields.purpose.wrappedValue = .clientSetup
            fields.runtime.wrappedValue = .node
            fields.origin.wrappedValue = "https://127.0.0.1:8443"
            fields.clientChecks.wrappedValue = true
            fields.approval.wrappedValue = true
            fields.submit()
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue)
            XCTAssertNil(capture.cliAccess)

            fields.origin.wrappedValue = "https://API.Parcel.test:8443/"
            await eventually("normalized scope and separate disabled submit affordance") {
                hostingView.layoutSubtreeIfNeeded()
                return rendered[.setupScope] != nil && rendered[.setupConsent] != nil &&
                    rendered[.setupCheckConsent] != nil && rendered[.setupCheckDisclosure] != nil &&
                    rendered[.share(enabled: false)] != nil && rendered[.errorDisclosure] == nil
            }
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue)
            XCTAssertLessThanOrEqual(hostingView.fittingSize.height, 600)
            let setupBounds = hostingView.bounds.insetBy(dx: -1, dy: -1)
            for element in [CLIAccessSheet.LayoutElement.setupCheckConsent, .setupCheckDisclosure,
                            .setupConsent, .share(enabled: false)] {
                XCTAssertTrue(setupBounds.contains(try XCTUnwrap(rendered[element])), "Clipped element: \(element)")
            }
            XCTAssertLessThanOrEqual(try XCTUnwrap(rendered[.setupCheckDisclosure]).maxY,
                                    try XCTUnwrap(rendered[.setupConsent]).minY)

            fields.approval.wrappedValue = true
            await eventually("explicitly approved setup") {
                hostingView.layoutSubtreeIfNeeded()
                return rendered[.share(enabled: true)] != nil
            }
            fields.clientChecks.wrappedValue = true
            fields.submit()
            XCTAssertTrue(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue, "Widening the grant requires a fresh setup approval")
            XCTAssertNil(capture.cliAccess)
            fields.approval.wrappedValue = true
            fields.clientChecks.wrappedValue = false
            fields.submit()
            XCTAssertFalse(fields.approval.wrappedValue, "Removing check consent also clears setup approval")
            XCTAssertNil(capture.cliAccess)

            fields.clientChecks.wrappedValue = true
            fields.approval.wrappedValue = true
            fields.origin.wrappedValue = origin
            fields.submit()
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue, "Even an edit to an equivalent origin clears consent")
            XCTAssertNil(capture.cliAccess)
            fields.clientChecks.wrappedValue = true
            fields.approval.wrappedValue = true
            fields.runtime.wrappedValue = .curl
            fields.submit()
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue)
            XCTAssertNil(capture.cliAccess)
            fields.clientChecks.wrappedValue = true
            fields.approval.wrappedValue = true
            fields.purpose.wrappedValue = .readOnly
            fields.purpose.wrappedValue = .clientSetup
            fields.submit()
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue)
            XCTAssertNil(capture.cliAccess)

            fields.clientChecks.wrappedValue = true
            fields.approval.wrappedValue = true
            capture.currentPolicy?.httpsDomains = ["parcel.test"]
            fields.submit()
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue)
            XCTAssertNil(capture.cliAccess)
            await eventually("setup approval cleared after inspection is removed") {
                hostingView.layoutSubtreeIfNeeded()
                return rendered[.share(enabled: false)] != nil
            }
            capture.currentPolicy?.httpsDomains = [host]
            XCTAssertFalse(fields.clientChecks.wrappedValue)
            XCTAssertFalse(fields.approval.wrappedValue)
            fields.clientChecks.wrappedValue = true
            fields.approval.wrappedValue = true
            fields.submit()
            let grant = try XCTUnwrap(capture.cliAccess)
            XCTAssertEqual(grant.clientSetupOrigin?.url, origin)
            XCTAssertEqual(grant.clientSetupRuntime, .curl)
            XCTAssertEqual(grant.clientSetupPort, 9191)
            XCTAssertFalse(grant.allowsError)
            XCTAssertFalse(grant.controlsCapture)
            XCTAssertTrue(grant.allowsClientChecks)
            XCTAssertEqual(grant.cliRevocationTitle(phase: capture.phase), "Revoke CLI Client Setup")
            await eventually("compact setup management and revocation") {
                hostingView.layoutSubtreeIfNeeded()
                return rendered[.setupSharing] != nil && rendered[.setupCheckSharing] != nil &&
                    rendered[.revokeAccess] != nil && rendered[.done] != nil
            }
            XCTAssertLessThanOrEqual(hostingView.fittingSize.height, 600)
            let bounds = hostingView.bounds.insetBy(dx: -1, dy: -1)
            for element in [CLIAccessSheet.LayoutElement.setupSharing, .setupCheckSharing, .revokeAccess, .done] {
                XCTAssertTrue(bounds.contains(try XCTUnwrap(rendered[element])), "Clipped element: \(element)")
            }
            XCTAssertNil(rendered[.offerCard])
            grant.revoke()
            XCTAssertNil(capture.cliAccess)
            XCTAssertEqual(capture.phase, .live)
            XCTAssertEqual(capture.listener?.port, 9191)
        }
    }

    func testIssuanceRejectsStaleSessionAndChangedEvidence() throws {
        let capture = try readyListener()
        defer { capture.stop() }
        let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
        var consent = CLIAccessSheet.ClientSetupConsent(purpose: .clientSetup, originText: origin, runtime: .node)
        let scope = try XCTUnwrap(request.clientSetupScope(in: capture, consent: consent))
        consent.allowClientChecks(true, scope: scope)
        consent.approve(true, scope: scope)

        capture.currentPolicy?.paused = true
        XCTAssertThrowsError(try request.shareClientSetup(in: capture, consent: consent))
        capture.currentPolicy?.paused = false
        capture.developmentCATrusted = false
        XCTAssertThrowsError(try request.shareClientSetup(in: capture, consent: consent))
        capture.developmentCATrusted = true
        capture.currentPolicy?.revision += 1
        XCTAssertThrowsError(try request.shareClientSetup(in: capture, consent: consent))

        let updatedScope = try XCTUnwrap(request.clientSetupScope(in: capture, consent: consent))
        XCTAssertFalse(consent.allowsClientChecks(for: updatedScope))
        consent.allowClientChecks(true, scope: updatedScope)
        consent.approve(true, scope: updatedScope)
        capture.store.presentationID = UUID().uuidString
        XCTAssertFalse(request.offersClientSetup(in: capture))
        XCTAssertThrowsError(try request.shareClientSetup(in: capture, consent: consent))

        let replacement = try readyListener()
        defer { replacement.stop() }
        replacement.currentPolicy?.revision = updatedScope.policyRevision
        let newRequest = try XCTUnwrap(CLIAccessSheet.Request.offered(in: replacement, allowsControl: false))
        let newScope = try XCTUnwrap(newRequest.clientSetupScope(in: replacement, consent: consent))
        XCTAssertFalse(consent.allowsClientChecks(for: newScope))
        XCTAssertThrowsError(try newRequest.shareClientSetup(in: replacement, consent: consent))
        XCTAssertNil(capture.cliAccess)
        XCTAssertNil(replacement.cliAccess)
    }

    func testSetupApprovalWithoutClientChecksIssuesASettingsOnlyGrant() throws {
        let capture = try readyListener()
        defer { capture.stop() }
        let request = try XCTUnwrap(CLIAccessSheet.Request.offered(in: capture, allowsControl: false))
        var consent = CLIAccessSheet.ClientSetupConsent(purpose: .clientSetup, originText: origin, runtime: .curl)
        let scope = try XCTUnwrap(request.clientSetupScope(in: capture, consent: consent))
        XCTAssertFalse(consent.allowsClientChecks(for: scope))

        consent.approve(true, scope: scope)
        try request.shareClientSetup(in: capture, consent: consent)

        let grant = try XCTUnwrap(capture.cliAccess)
        XCTAssertEqual(grant.clientSetupOrigin?.url, origin)
        XCTAssertEqual(grant.clientSetupRuntime, .curl)
        XCTAssertFalse(grant.allowsClientChecks)
    }

    func testSetupIsExcludedFromNonListenerAndPreviewRequests() throws {
        let sample = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        try sample.openParcelSample(rememberFirstUse: false)
        let sampleRequest = try XCTUnwrap(CLIAccessSheet.Request.offered(in: sample, allowsControl: false))
        XCTAssertFalse(sampleRequest.offersClientSetup(in: sample))
        let listener = try readyListener()
        defer { listener.stop() }
        let listenerRequest = try XCTUnwrap(CLIAccessSheet.Request.offered(in: listener, allowsControl: false))
        var consent = CLIAccessSheet.ClientSetupConsent(purpose: .clientSetup, originText: origin, runtime: .curl)
        let scope = try XCTUnwrap(listenerRequest.clientSetupScope(in: listener, consent: consent))
        consent.approve(true, scope: scope)

        let idle = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        idle.skipFirstUse()
        let control = try XCTUnwrap(idle.cliControlContext)
        for request in [CLIAccessSheet.Request.manage, .control(control), .clientSetupPreview] {
            XCTAssertFalse(request.offersClientSetup(in: listener))
            XCTAssertThrowsError(try request.shareClientSetup(in: listener, consent: consent))
        }
        XCTAssertThrowsError(try sampleRequest.shareClientSetup(in: sample, consent: consent))
        XCTAssertNil(sample.cliAccess)
        XCTAssertNil(listener.cliAccess)
    }
}
#endif
