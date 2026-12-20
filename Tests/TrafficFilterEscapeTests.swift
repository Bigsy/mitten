import AppKit
import SwiftUI
import XCTest
@testable import Mitten

/// Exercises the real field/editor delegate without ordering a window or sending global events.
@MainActor
final class TrafficFilterEscapeTests: XCTestCase {
    func testEscapeDismissesSyntaxHelpBeforeChangingTheFilter() throws {
        try checkPopoverEscape("Syntax Help")
    }

    func testEscapeDismissesSavedFiltersBeforeChangingTheFilter() throws {
        try checkPopoverEscape("Saved Filters")
    }

    private func checkPopoverEscape(_ popup: String) throws {
        for selected in ["failed", "successful"] {
            let state = State()
            state.help = popup == "Syntax Help"
            state.savedFilters = popup == "Saved Filters" ? .init(window: UUID(), presentation: "synthetic") : nil
            state.store.selectedID = selected
            let (window, field, coordinator) = try host(state)
            defer { window.close() }
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.setSelectedRange(NSRange(location: 3, length: 4))
            let selection = editor.selectedRange()
            let rows = state.store.visibleRows.map(\.id)

            XCTAssertTrue(coordinator.control(field, textView: editor,
                                              doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            XCTAssertFalse(state.help, "one Escape dismisses \(popup)")
            XCTAssertNil(state.savedFilters)
            XCTAssertEqual(state.dismissals, 1)
            XCTAssertEqual(state.store.filter, "status:422")
            XCTAssertEqual(state.store.visibleRows.map(\.id), rows)
            XCTAssertEqual(state.store.selectedID, selected)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.string, "status:422")
            XCTAssertEqual(editor.selectedRange(), selection)

            // The editor remains usable after dismissal, including a later ordinary Escape.
            editor.string = "status:201"
            coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            XCTAssertEqual(state.store.filter, "status:201")
            XCTAssertEqual(state.store.visibleRows.map(\.id), ["successful"])
            XCTAssertEqual(state.store.selectedID, selected)
            XCTAssertTrue(coordinator.control(field, textView: editor,
                                              doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            XCTAssertEqual(state.store.filter, "")
            XCTAssertEqual(state.store.visibleRows.count, 2)
            XCTAssertEqual(state.store.selectedID, selected)
            XCTAssertFalse(window.firstResponder === editor)
            XCTAssertNil(field.currentEditor())
        }
    }

    func testOrdinaryEscapeClearsAndResignsForNonemptyAndEmptyFields() throws {
        for query in ["status:422", ""] {
            let state = State()
            state.store.setFilter(query)
            let (window, field, coordinator) = try host(state)
            defer { window.close() }
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertTrue(coordinator.control(field, textView: editor,
                                              doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            XCTAssertEqual(state.store.filter, "")
            XCTAssertEqual(state.store.visibleRows.count, 2)
            XCTAssertEqual(state.store.selectedID, "failed")
            XCTAssertNil(field.currentEditor())
            XCTAssertFalse(window.firstResponder === editor)
            // A notification from the outgoing editor must not restore the old query.
            coordinator.change(field)
            XCTAssertEqual(state.store.filter, "")
        }
    }

    func testOtherSelectorsRemainAvailableToAppKitWithOrWithoutAPopover() throws {
        for popup in [nil, "Syntax Help", "Saved Filters"] as [String?] {
            let state = State()
            state.help = popup == "Syntax Help"
            state.savedFilters = popup == "Saved Filters" ? .init(window: UUID(), presentation: "synthetic") : nil
            let (window, field, coordinator) = try host(state)
            defer { window.close() }
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            for command in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)),
                            #selector(NSResponder.insertBacktab(_:)), #selector(NSResponder.moveUp(_:)),
                            #selector(NSResponder.moveDown(_:)), #selector(NSResponder.deleteBackward(_:))] {
                XCTAssertFalse(coordinator.control(field, textView: editor, doCommandBy: command))
                XCTAssertEqual(state.store.filter, "status:422")
                XCTAssertEqual(state.store.visibleRows.map(\.id), ["failed"])
                XCTAssertEqual(state.store.selectedID, "failed")
                XCTAssertEqual(state.help, popup == "Syntax Help")
                XCTAssertEqual(state.savedFilters != nil, popup == "Saved Filters")
                XCTAssertEqual(state.dismissals, 0)
                XCTAssertTrue(window.firstResponder === editor)
            }
        }
    }

    func testUpdatedRepresentableUsesTheCurrentPopoverDismissal() throws {
        let state = State()
        let (window, field, coordinator) = try host(state)
        defer { window.close() }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        var dismissed = false
        let previous = filter(state)
        let updated = TrafficFilter(text: previous.$text, focusRequest: 0, focused: previous.$focused,
                                    dismissPopover: { dismissed = true; return true })
        let view = try XCTUnwrap(window.contentView as? NSHostingView<TrafficFilter>)
        view.rootView = updated
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(coordinator.control(field, textView: editor,
                                          doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertTrue(dismissed)
        XCTAssertEqual(state.store.filter, "status:422")
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor
    private final class State {
        let store = FlowStore()
        var focused = false
        var help = false
        var savedFilters: TrafficToolbar.SavedFiltersContext?
        var dismissals = 0

        init() {
            store.begin("filter-escape")
            store.apply([("failed", 422), ("successful", 201)].map { id, status in
                .event(.init(sessionID: "filter-escape", type: .response, flowID: id,
                             method: "POST", url: "https://api.parcel.test/orders", status: status))
            }, from: "filter-escape")
            store.selectedID = "failed"
            store.setFilter("status:422")
        }
    }

    private func filter(_ state: State) -> TrafficFilter {
        TrafficFilter(text: Binding(get: { state.store.filter }, set: { state.store.setFilter($0) }), focusRequest: 0,
                      focused: Binding(get: { state.focused }, set: { state.focused = $0 }), dismissPopover: {
            let dismissed = TrafficToolbar.dismissFilterPopover(help: &state.help, savedFilters: &state.savedFilters)
            if dismissed { state.dismissals += 1 }
            return dismissed
        })
    }

    private func host(_ state: State) throws -> (NSWindow, NSTextField, TrafficFilter.Coordinator) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 300, height: 40),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: filter(state))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(findField(in: view))
        let coordinator = try XCTUnwrap(field.delegate as? TrafficFilter.Coordinator)
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(window.isVisible)
        return (window, field, coordinator)
    }

    private func findField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField { return field }
        return view.subviews.lazy.compactMap { self.findField(in: $0) }.first
    }
}
