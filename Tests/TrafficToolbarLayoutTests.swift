import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class TrafficToolbarLayoutTests: XCTestCase {
    func testCaptureTargetsStayPutThroughPauseAndResume() async throws {
        for width: CGFloat in [760, 900, 1280] {
            try await checkToolbar(width: width)
            try await checkToolbar(width: width, listener: .passwordFree)
            try await checkToolbar(width: width, cli: true)
        }
    }

    private func checkToolbar(width: CGFloat, listener: ProxyListenerConfiguration.Access? = nil,
                              cli: Bool = false) async throws {
        let defaults = scratchDefaults()
        defaults.set(true, forKey: CaptureSession.captureOffKey)
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        defer { capture.stop() }
        if cli {
            try CLIInspector.startControl(capture: capture, host: "api.parcel.test", allowsError: false)
        }
        let run = capture.beginRun(cliOwner: capture.cliAccess)
        capture.goLive(run, ready: FlowEvent(sessionID: run.id, type: .ready))
        if let listener {
            capture.listener = .init(port: 9191, access: listener)
            capture.listenerState = .live
        }
        capture.currentPolicy = .empty()
        capture.desiredPolicy = .empty()
        var options = WindowOptions()
        options.preview = true
        var frames: [TrafficToolbar.LayoutElement: CGRect] = [:]
        let toolbar = TrafficToolbar(
            capture: capture, options: options, previewLive: false, previewPaused: .constant(false),
            filterFocusRequest: .constant(0), canOpenFiles: true, savedFilters: SavedFilters(preview: true),
            savedFiltersAvailable: true, canUseSavedFilters: { true }, applySavedFilter: { _ in },
            savedFilterTransferAvailable: true, transferSavedFilters: { _, _ in }, restoreTrafficWindow: { true },
            showsCaptureSetup: true, certificateSheetOpen: false, showCertificate: { _ in }, canConfigureCapture: { true },
            toggleSidebar: {}, openCapture: {}, saveCapture: {}, exportHAR: { _ in }, showProject: {})
            .frame(width: width)
            .overlayPreferenceValue(TrafficToolbar.LayoutAnchors.self) { anchors in
                GeometryReader { geometry in
                    let positions = anchors.mapValues { geometry[$0] }
                    Color.clear.onChange(of: positions, initial: true) { _, value in frames = value }
                }
            }
        let host = NSHostingView(rootView: toolbar)
        host.frame = CGRect(x: 0, y: 0, width: width, height: 40)
        var original: [CGRect]?
        for (paused, pending) in [(false, false), (false, true), (true, false), (true, true), (false, false)] {
            capture.currentPolicy?.paused = paused
            capture.desiredPolicy?.paused = paused != pending
            let key = TrafficToolbar.LayoutElement.pause(paused: paused, pending: pending)
            await eventually("Toolbar shows \(key)") {
                host.layoutSubtreeIfNeeded()
                return frames[key] != nil
            }
            let actions = try [key, .setup, .files, .filter].map { try XCTUnwrap(frames[$0]) }
            let status = try XCTUnwrap(frames[.status])
            let filter = try XCTUnwrap(actions.last)
            let context = "width \(width), cli \(cli), proxy \(listener != nil), \(key)"
            XCTAssertEqual(status.minX, 116, accuracy: 1, context)
            XCTAssertEqual(filter.maxX, width - 12, accuracy: 1, context)
            XCTAssertGreaterThanOrEqual(filter.width, 170, context)
            XCTAssertLessThanOrEqual(filter.width, 320, context)
            if width >= 1280 || (width >= 900 && !cli) {
                XCTAssertEqual(filter.width, 320, context)
            }
            let controls = [status] + (cli ? [try XCTUnwrap(frames[.cli])] : []) + actions
            for (left, right) in zip(controls, controls.dropFirst()) {
                XCTAssertLessThanOrEqual(left.maxX, right.minX, context)
            }
            // Any spare space belongs before the action group, never between buttons.
            for (left, right) in zip(actions, actions.dropFirst()) {
                XCTAssertEqual(right.minX - left.maxX, 8, accuracy: 1, context)
            }
            if let original { XCTAssertEqual(actions, original, context) }
            else { original = actions }
        }
    }
}
