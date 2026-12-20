import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Mitten

/// No window is ordered on screen. The stand-in models AppKit detaching a sheet
/// after SwiftUI has already cleared the window's modal reservation.
@MainActor
final class LaunchModalDeliveryTests: XCTestCase {
    private final class SheetWindow: NSWindow {
        var simulatedSheet: NSWindow?
        var minimized = false
        var presentationCalls: [String] = []
        override var attachedSheet: NSWindow? { simulatedSheet }
        override var isMiniaturized: Bool { minimized }
        override func deminiaturize(_ sender: Any?) {
            minimized = false
            presentationCalls.append("restore")
        }
        override func orderFront(_ sender: Any?) { presentationCalls.append("order") }
        override func makeKeyAndOrderFront(_ sender: Any?) { presentationCalls.append("key") }
    }

    private struct EnabledProbe: NSViewRepresentable {
        @Environment(\.isEnabled) private var enabled
        let update: (Bool) -> Void
        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ view: NSView, context: Context) { update(enabled) }
    }

    private struct SampleCommandProbe: View {
        @ObservedObject var launch: MittenLaunch
        let update: (Bool) -> Void
        var body: some View {
            // The same observed launch object and disabled expression as Help.
            EnabledProbe(update: update).disabled(!launch.canOpenParcelSample)
        }
    }

    func testSampleMenuIsInvalidatedAfterNativeSheetDetaches() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let launch = MittenLaunch(preview: false)
        let parent = SheetWindow()
        let sheet = NSWindow()
        launch.windowAppeared(capture)
        launch.inspectorWindow = parent
        var renderedEnabled: Bool?
        let host = NSHostingView(rootView: SampleCommandProbe(launch: launch) { renderedEnabled = $0 })
        host.frame = NSRect(x: 0, y: 0, width: 100, height: 40)
        host.layoutSubtreeIfNeeded()
        await eventually("The offscreen sample command is enabled") {
            host.layoutSubtreeIfNeeded()
            return renderedEnabled == true
        }
        launch.setWindowHasModal(true)
        parent.simulatedSheet = sheet
        XCTAssertFalse(launch.canOpenParcelSample)
        await eventually("The sample command observes the modal reservation") {
            host.layoutSubtreeIfNeeded()
            return renderedEnabled == false
        }

        // The menu can render during this interval and cache Disabled even
        // though there will shortly be no visible sheet.
        launch.setWindowHasModal(false)
        XCTAssertFalse(launch.canOpenParcelSample)
        host.layoutSubtreeIfNeeded()
        launch.requestParcelSample()
        XCTAssertNil(launch.parcelSampleRequest, "Native teardown still protects dispatch")
        let invalidated = expectation(description: "The menu observes native sheet teardown")
        let subscription = launch.objectWillChange.sink { invalidated.fulfill() }
        parent.simulatedSheet = nil
        XCTAssertTrue(launch.canOpenParcelSample, "A getter alone cannot refresh the already rendered menu")
        XCTAssertEqual(renderedEnabled, false)
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: parent)
        await fulfillment(of: [invalidated], timeout: 1)
        subscription.cancel()
        await eventually("The already rendered sample command becomes enabled after native teardown") {
            host.layoutSubtreeIfNeeded()
            return renderedEnabled == true
        }
        launch.requestParcelSample()
        XCTAssertNotNil(launch.parcelSampleRequest)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.engineControl)
        XCTAssertNil(capture.extensionActivation)
    }

    func testNativeModalEndRefreshDoesNotBypassAnotherSheetOrQueuedDocument() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let launch = MittenLaunch(preview: false)
        let parent = SheetWindow()
        let sheet = NSWindow()
        launch.windowAppeared(capture)
        launch.inspectorWindow = parent
        parent.simulatedSheet = sheet
        let refreshed = expectation(description: "Native modal completion refreshes commands")
        let subscription = launch.objectWillChange.sink { refreshed.fulfill() }
        NotificationCenter.default.post(name: MittenLaunch.appModalEnded, object: nil)
        await fulfillment(of: [refreshed], timeout: 1)
        subscription.cancel()
        launch.requestParcelSample()
        launch.requestLiveGuide()
        XCTAssertNil(launch.parcelSampleRequest)
        XCTAssertNil(launch.liveGuideRequest)
        parent.simulatedSheet = nil
        launch.setWindowHasModal(true)
        XCTAssertFalse(launch.canOpenParcelSample, "Another SwiftUI modal still blocks the sample")
        launch.setWindowHasModal(false)
        launch.receive(URL(fileURLWithPath: "/tmp/synthetic.har"))
        launch.requestParcelSample()
        launch.requestLiveGuide()
        XCTAssertNil(launch.parcelSampleRequest)
        XCTAssertNil(launch.liveGuideRequest)
        XCTAssertNotNil(launch.document)
    }

    func testHelpSampleKeepsTheExistingTrafficWindowForReplacementConfirmation() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        PreviewFixture.seed(capture.store)
        let before = capture.store.snapshot()
        let context = capture.fileOpenContext
        let launch = MittenLaunch(preview: false)
        launch.windowAppeared(capture)
        launch.requestParcelSample()
        XCTAssertNotNil(launch.parcelSampleRequest)
        launch.showTrafficWindow { XCTFail("Help must use the existing window's confirmation path") }
        XCTAssertEqual(capture.fileOpenContext, context)
        XCTAssertEqual(capture.store.snapshot().flows, before.flows)
        XCTAssertEqual(capture.store.selectedID, before.selectedID)
        XCTAssertFalse(capture.isParcelSample, "Requesting the sample cannot replace traffic without confirmation")
        XCTAssertEqual(capture.phase, .idle)
    }

    func testExistingWindowIsRevealedWithItsInnermostSheetInFrontWithoutReopeningContent() {
        for minimized in [false, true] {
            for hasPicker in [false, true] {
                let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
                PreviewFixture.seed(capture.store)
                let before = capture.store.snapshot()
                let context = capture.fileOpenContext
                let launch = MittenLaunch(preview: false)
                let parent = SheetWindow()
                let setup = SheetWindow()
                let picker = SheetWindow()
                parent.minimized = minimized
                if hasPicker { parent.simulatedSheet = setup; setup.simulatedSheet = picker }
                launch.windowAppeared(capture)
                launch.inspectorWindow = parent
                launch.setWindowHasModal(hasPicker)
                launch.receive(URL(fileURLWithPath: "/tmp/synthetic.mitten"))
                let pending = launch.document
                XCTAssertNil(NSApp.modalWindow)
                launch.showTrafficWindow { XCTFail("Existing content must not be reopened") }
                XCTAssertEqual(parent.presentationCalls,
                               (minimized ? ["restore"] : []) + (hasPicker ? ["order"] : ["order", "key"]))
                XCTAssertFalse(parent.isMiniaturized)
                XCTAssertTrue(setup.presentationCalls.isEmpty, "Do not focus the setup behind its picker")
                XCTAssertEqual(picker.presentationCalls, hasPicker ? ["key"] : [])
                XCTAssertEqual(launch.document, pending, "Revealing cannot consume the queued document")
                XCTAssertEqual(launch.windowHasModal, hasPicker)
                XCTAssertEqual(capture.fileOpenContext, context)
                XCTAssertEqual(capture.store.snapshot().flows, before.flows)
                XCTAssertEqual(capture.store.selectedID, before.selectedID)
            }
        }
    }
}
