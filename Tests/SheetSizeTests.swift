import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class SheetSizeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        suite = "SheetSizeTests." + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    func testOpeningSizeFollowsTheWindowBetweenTheMinimumAndPreferredSizes() {
        for sheet in ResizableSheet.allCases {
            XCTAssertGreaterThanOrEqual(sheet.preferred.width, sheet.minimum.width, sheet.rawValue)
            XCTAssertGreaterThanOrEqual(sheet.preferred.height, sheet.minimum.height, sheet.rawValue)
            XCTAssertEqual(sheet.openingSize(over: nil, on: nil, remembered: nil), sheet.preferred)
            XCTAssertEqual(sheet.openingSize(over: CGSize(width: 3_000, height: 2_000), on: nil, remembered: nil), sheet.preferred)
            XCTAssertEqual(sheet.openingSize(over: CGSize(width: 300, height: 200), on: nil, remembered: nil), sheet.minimum)
        }
        XCTAssertEqual(ResizableSheet.mock.openingSize(over: CGSize(width: 900, height: 700), on: nil, remembered: nil),
                       CGSize(width: 828, height: 636))
    }

    func testRememberedSizeCanExceedTheWindowButNotTheScreen() {
        let window = CGSize(width: 900, height: 700)
        let large = CGSize(width: 1_800, height: 1_300)
        XCTAssertEqual(ResizableSheet.mock.openingSize(over: window, on: CGSize(width: 3_840, height: 2_100), remembered: large), large)
        XCTAssertEqual(ResizableSheet.mock.openingSize(over: window, on: CGSize(width: 1_440, height: 860), remembered: large),
                       CGSize(width: 1_440, height: 860))
        XCTAssertEqual(ResizableSheet.mock.openingSize(over: window, on: nil, remembered: CGSize(width: 10, height: 10)),
                       ResizableSheet.mock.minimum)
    }

    func testASheetFitsAScreenSmallerThanItsMinimum() {
        let screen = CGSize(width: 1_024, height: 560)
        XCTAssertEqual(ResizableSheet.mock.minimum(on: screen), CGSize(width: 620, height: 560))
        XCTAssertEqual(ResizableSheet.mock.openingSize(over: CGSize(width: 1_024, height: 530), on: screen, remembered: nil),
                       CGSize(width: 900, height: 560))
        XCTAssertEqual(ResizableSheet.mock.openingSize(over: nil, on: screen, remembered: CGSize(width: 2_000, height: 1_000)), screen)
        XCTAssertEqual(ResizableSheet.mock.minimum(on: CGSize(width: 3_840, height: 2_100)), ResizableSheet.mock.minimum)
    }

    func testEachSheetRemembersItsOwnSizeAndIgnoresUnusableValues() {
        ResizableSheet.mock.remember(CGSize(width: 1_000, height: 800), in: defaults)
        XCTAssertEqual(ResizableSheet.mock.rememberedSize(in: defaults), CGSize(width: 1_000, height: 800))
        XCTAssertNil(ResizableSheet.request.rememberedSize(in: defaults))
        for value in [[1_000], [0, 800], [-5, 800], [Double.infinity, 800], [Double.nan, 800]] as [[Double]] {
            defaults.set(value, forKey: "sheetSize.mock")
            XCTAssertNil(ResizableSheet.mock.rememberedSize(in: defaults), "\(value)")
        }
        defaults.set("1000x800", forKey: "sheetSize.mock")
        XCTAssertNil(ResizableSheet.mock.rememberedSize(in: defaults))
    }

    func testSheetReopensAtTheSizeItWasDraggedTo() throws {
        let parent = SheetParent(fallback: CGSize(width: 1_280, height: 800), defaults: defaults)
        let (window, host) = open(parent)
        defer { window.close() }
        XCTAssertEqual(host.fittingSize, CGSize(width: 900, height: 736))

        // A change of layout is not a choice of size.
        window.setContentSize(CGSize(width: 1_100, height: 780))
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(ResizableSheet.mock.rememberedSize(in: defaults))
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        XCTAssertEqual(ResizableSheet.mock.rememberedSize(in: defaults), CGSize(width: 1_100, height: 780))

        let (reopened, next) = open(parent)
        defer { reopened.close() }
        XCTAssertEqual(next.fittingSize, CGSize(width: 1_100, height: 780))
    }

    /// The window doesn't grow when the first item arrives, so it opens with room for one.
    func testAListWithNothingInItOpensAtTheMinimumHeightAndRemembersNothing() {
        let parent = SheetParent(fallback: CGSize(width: 1_280, height: 800), defaults: defaults)
        let (window, host) = open(parent, .savedRules, fittedWidth: 650)
        defer { window.close() }
        XCTAssertEqual(host.fittingSize, CGSize(width: 650, height: ResizableSheet.savedRules.minimum.height))
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        XCTAssertNil(ResizableSheet.savedRules.rememberedSize(in: defaults))
    }

    func testNoteEditorGivesExtraHeightToTheNoteAndRemembersItsSize() throws {
        let parent = SheetParent(fallback: CGSize(width: 1_280, height: 800), defaults: defaults)
        let editor = FlowNoteEditor(text: "Retry", parent: parent) { _ in }
        let content = try XCTUnwrap(editor.window.contentView)
        XCTAssertEqual(content.frame.size, ResizableSheet.note.preferred)
        XCTAssertTrue(editor.window.styleMask.contains(.resizable))
        content.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(content.firstDescendant(NSScrollView.self) { _ in true })
        let before = field.frame.height
        editor.window.setContentSize(CGSize(width: 700, height: 540))
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(field.frame.height, before + 200, accuracy: 1)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: editor.window)
        XCTAssertEqual(FlowNoteEditor(text: "", parent: parent) { _ in }.window.contentView?.frame.size,
                       CGSize(width: 700, height: 540))
    }

    private func open(_ parent: SheetParent, _ kind: ResizableSheet = .mock, fittedWidth: CGFloat? = nil) -> (NSWindow, NSView) {
        let sheet = Color.clear.frame(minHeight: 40, idealHeight: 40)
            .resizableSheet(kind, fittedWidth: fittedWidth)
            .environment(\.sheetParent, parent)
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 900, height: 736),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }
}
