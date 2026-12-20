import AppKit
import XCTest
@testable import Mitten

/// Mitten/Support/AppKitViews.swift: Tab-loop buttons and view-tree search.
@MainActor
final class AppKitViewsTests: XCTestCase {
    func testAKeyLoopButtonIsAKeyViewOnlyWhileEnabledAndVisible() {
        let button = KeyLoopButton()
        XCTAssertTrue(button.acceptsFirstResponder)
        XCTAssertTrue(button.canBecomeKeyView)
        button.isEnabled = false
        XCTAssertFalse(button.canBecomeKeyView)
        button.isEnabled = true
        let parent = NSView()
        parent.addSubview(button)
        parent.isHidden = true
        XCTAssertFalse(button.canBecomeKeyView)
    }

    func testTheSearchIsDepthFirstAndSkipsTheExcludedSubtree() {
        let root = NSView()
        let left = NSView()
        let deep = NSTableView()
        deep.identifier = NSUserInterfaceItemIdentifier("deep")
        let right = NSTableView()
        right.identifier = NSUserInterfaceItemIdentifier("right")
        root.addSubview(left)
        left.addSubview(deep)
        root.addSubview(right)
        XCTAssertEqual(root.firstDescendant(NSTableView.self)?.identifier?.rawValue, "deep")
        XCTAssertEqual(root.firstDescendant(NSTableView.self, excluding: left)?.identifier?.rawValue, "right")
        XCTAssertEqual(root.firstDescendant(NSTableView.self) { $0.identifier?.rawValue == "right" }, right)
        XCTAssertNil(root.firstDescendant(NSTextView.self))
        XCTAssertEqual(deep.firstDescendant(NSTableView.self), deep, "the view itself comes first")
    }
}
