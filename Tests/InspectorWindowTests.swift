import AppKit
import XCTest
@testable import Mitten

@MainActor
final class InspectorWindowTests: XCTestCase {
    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    func testContentReplacedInTheSameWindowKeepsTheInspectorWindow() {
        let launch = MittenLaunch()
        let capture = CaptureSession()
        let window = makeWindow()
        let reference = InspectorWindowReference.ReferenceView(launch: launch)
        launch.windowAppeared(capture)
        window.contentView?.addSubview(reference)
        XCTAssertIdentical(launch.inspectorWindow, window)

        // A cold document open: the first content disappears and the next one appears in the same
        // window, while the reference view never leaves it. Save, Open and HAR export need the window.
        launch.windowClosed()
        XCTAssertNil(launch.inspectorWindow)
        launch.windowAppeared(capture)
        XCTAssertIdentical(launch.inspectorWindow, window)
    }

    func testAReferenceViewThatLeftItsWindowDoesNotRestoreIt() {
        let launch = MittenLaunch()
        let capture = CaptureSession()
        let window = makeWindow()
        let reference = InspectorWindowReference.ReferenceView(launch: launch)
        window.contentView?.addSubview(reference)
        XCTAssertIdentical(launch.inspectorWindow, window)

        launch.windowClosed()
        reference.removeFromSuperview()
        launch.windowAppeared(capture)
        XCTAssertNil(launch.inspectorWindow)
    }

    func testANewWindowReplacesTheOldReference() {
        let launch = MittenLaunch()
        let capture = CaptureSession()
        let first = makeWindow()
        let second = makeWindow()
        let old = InspectorWindowReference.ReferenceView(launch: launch)
        first.contentView?.addSubview(old)
        launch.windowClosed()

        let new = InspectorWindowReference.ReferenceView(launch: launch)
        second.contentView?.addSubview(new)
        launch.windowAppeared(capture)
        XCTAssertIdentical(launch.inspectorWindow, second)
        XCTAssertIdentical(launch.inspectorReference, new)
    }
}
