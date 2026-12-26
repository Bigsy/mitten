import AppKit
import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CaptureFilePanelTests: XCTestCase {
    func testNativeSavePanelStartsWithBodiesAndUpdatesEstimateForV1() {
        let (panel, options) = CaptureFilePanels.saveCapture(named: "Parcel.mitten", estimate: (2 << 20, 8 << 10))
        XCTAssertTrue(panel.accessoryView === options.view)
        XCTAssertTrue(options.includesBodies)
        XCTAssertTrue(options.sizeLabel.stringValue.contains(StoredBody.size(2 << 20)))
        options.checkbox.performClick(nil)
        XCTAssertFalse(options.includesBodies)
        XCTAssertTrue(options.sizeLabel.stringValue.contains(StoredBody.size(8 << 10)))
    }

    func testOversizedFilterIsOmittedOnlyFromTheRecording() async throws {
        let capture = CaptureSession()
        let store = capture.store
        store.begin("test")
        store.apply([.event(.init(sessionID: "test", type: .request, flowID: "row", method: "GET",
                                  url: "https://parcel.test/"))], from: "test")
        let url = try makeTemporaryDirectory().appendingPathComponent("Filter.mitten")
        let exact = String(repeating: "é", count: CaptureFile.filterLimit / 2)
        for filter in [exact, exact + "x"] {
            store.setFilter(filter)
            let over = filter != exact
            let panel = CaptureFilePanels.saveCapture(named: "Filter.mitten", estimate: store.captureSizeEstimate(),
                                                       omitsFilter: store.omitsCaptureFilter).panel
            XCTAssertEqual(panel.message.contains("will be omitted"), over)
            for include in [false, true] {
                try await capture.saveCapture(to: url, includingBodies: include)
                let reopened = try CaptureFile.read(from: url).capture
                XCTAssertEqual(reopened.filter, over ? "" : filter)
                XCTAssertEqual(reopened.flows.map(\.id), ["row"])
                XCTAssertEqual(store.filter, filter)
            }
        }
    }

    func testQueuedPanelActionsCannotOutliveTheirWindow() async throws {
        let capture = CaptureSession()
        PreviewFixture.seed(capture.store)
        let url = try makeTemporaryDirectory().appendingPathComponent("previous.mitten")
        try await capture.saveCapture(to: url)
        let before = try Data(contentsOf: url)
        let generation = capture.windowGeneration
        capture.closeWindow() // Happens after panel OK, before the queued Task starts.
        do { try await capture.saveCapture(to: url, inWindow: generation); XCTFail("Stale save replaced file") } catch { }
        do { try await capture.openCapture(from: url, inWindow: generation); XCTFail("Stale open repopulated window") } catch { }
        XCTAssertEqual(capture.store.retainedCount, 0)
        XCTAssertEqual(try Data(contentsOf: url), before)
        do { try await capture.saveCapture(to: url); XCTFail("Empty store replaced file") } catch { }
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertFalse(capture.fileBusy)
    }

    func testFilePanelsOpenInTheirOwnFolderAndRememberTheLastChoice() throws {
        let defaults = scratchDefaults()
        let fm = FileManager.default
        let documents = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first).resolvingSymlinksInPath().path
        func folders() -> [String?] {
            [CaptureFilePanels.saveCapture(named: "Capture.mitten", estimate: (0, 0), defaults: defaults).panel,
             CaptureFilePanels.openCapture(defaults: defaults),
             CaptureFilePanels.exportHAR(count: 1, defaults: defaults).panel].map {
                $0.directoryURL?.resolvingSymlinksInPath().path
            }
        }
        func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        XCTAssertEqual(folders(), [documents, documents, documents])

        // Each panel remembers only its own last choice.
        let saved = try makeTemporaryDirectory()
        let opened = try makeTemporaryDirectory()
        let exported = try makeTemporaryDirectory()
        CaptureFilePanels.remember(saved.appendingPathComponent("Parcel.mitten"), for: .saveCapture, defaults: defaults)
        XCTAssertEqual(folders(), [path(saved), documents, documents])
        CaptureFilePanels.remember(opened.appendingPathComponent("Parcel.mitten"), for: .openCapture, defaults: defaults)
        XCTAssertEqual(folders(), [path(saved), path(opened), documents])
        CaptureFilePanels.remember(exported.appendingPathComponent("Parcel.har"), for: .harExport, defaults: defaults)
        XCTAssertEqual(folders(), [path(saved), path(opened), path(exported)])

        // A folder inside an app, a link that resolves into one, or a folder that is gone falls back to Documents.
        let engine = saved.appendingPathComponent("engine/mitmproxy.app/Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: engine, withIntermediateDirectories: true)
        let link = saved.appendingPathComponent("Earlier")
        try fm.createSymbolicLink(at: link, withDestinationURL: engine)
        CaptureFilePanels.remember(engine.appendingPathComponent("Capture.mitten"), for: .saveCapture, defaults: defaults)
        CaptureFilePanels.remember(link.appendingPathComponent("Capture.mitten"), for: .openCapture, defaults: defaults)
        CaptureFilePanels.remember(exported.appendingPathComponent("gone/Parcel.har"), for: .harExport, defaults: defaults)
        XCTAssertEqual(folders(), [documents, documents, documents])

        // A link to an ordinary folder opens the folder it names.
        let plain = saved.appendingPathComponent("plain", isDirectory: true)
        try fm.createDirectory(at: plain, withIntermediateDirectories: true)
        let alias = saved.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: plain)
        CaptureFilePanels.remember(alias.appendingPathComponent("Capture.mitten"), for: .saveCapture, defaults: defaults)
        XCTAssertEqual(folders().first, path(plain))
    }

    func testSaveBodySkipsInitialPanelWhenAdmissionIsStale() {
        let request = BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: 1, complete: false),
                                  contentType: "text/plain")
        var completed = false
        CaptureFilePanels.saveBody(url: nil, request: request, for: NSWindow(), isCurrent: { false },
                                   defaults: scratchDefaults(), beginSheet: { _, _, _ in
            XCTFail("Presented a save panel with stale admission")
        }) { selection in
            XCTAssertNil(selection)
            completed = true
        }
        XCTAssertTrue(completed)
    }

    func testSaveBodyFormatSwitchChecksAgainBeforePresentingAReplacement() async throws {
        let request = BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: 1, complete: true, encoding: "gzip"),
                                  contentType: "application/json")
        let window = NSWindow()
        for staysCurrent in [true, false] {
            let finished = expectation(description: "The Save Body reservation finished")
            let destination = try makeTemporaryDirectory().appendingPathComponent("chosen.json.gz")
            let defaults = scratchDefaults()
            var current = true
            var panels = [NSSavePanel]()
            var firstReply: ((NSApplication.ModalResponse, URL?) -> Void)?
            CaptureFilePanels.saveBody(url: "https://api.test/orders", request: request, for: window,
                                       isCurrent: { current }, defaults: defaults, beginSheet: { panel, parent, reply in
                XCTAssertTrue(parent === window)
                panels.append(panel)
                if panels.count == 1 {
                    firstReply = reply
                } else {
                    XCTAssertEqual(panel.nameFieldStringValue, "custom.json")
                    XCTAssertEqual(panel.tagNames, ["Parcel"])
                    reply(.OK, destination)
                }
            }) { selection in
                XCTAssertEqual(selection?.url, staysCurrent ? destination : nil)
                if staysCurrent { XCTAssertEqual(selection?.mode, .asCaptured) }
                finished.fulfill()
            }
            let first = try XCTUnwrap(panels.first)
            first.nameFieldStringValue = "custom.json"
            first.tagNames = ["Parcel"]
            try selectBodyFormat(1, in: first)
            let reply = try XCTUnwrap(firstReply)
            firstReply = nil
            reply(.cancel, nil)
            current = staysCurrent
            await fulfillment(of: [finished], timeout: 1)
            XCTAssertEqual(panels.count, staysCurrent ? 2 : 1)
            XCTAssertEqual(defaults.string(forKey: CaptureFilePanels.Folder.saveBody.rawValue),
                           staysCurrent ? destination.deletingLastPathComponent().path : nil)
        }
    }

    func testSaveBodyIgnoresConfirmationAfterThePresentationChanges() throws {
        let request = BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: 1, complete: true),
                                  contentType: "text/plain")
        let defaults = scratchDefaults()
        var current = true
        var completed = false
        var confirm: ((NSApplication.ModalResponse, URL?) -> Void)?
        CaptureFilePanels.saveBody(url: nil, request: request, for: NSWindow(), isCurrent: { current },
                                   defaults: defaults, beginSheet: { _, _, reply in confirm = reply }) { selection in
            XCTAssertNil(selection)
            completed = true
        }
        let reply = try XCTUnwrap(confirm)
        confirm = nil
        current = false
        reply(.OK, try makeTemporaryDirectory().appendingPathComponent("stale.txt"))
        XCTAssertTrue(completed)
        XCTAssertNil(defaults.string(forKey: CaptureFilePanels.Folder.saveBody.rawValue))
    }

    func testSaveBodyFormatSwitchUsesFullSuggestionsInBothDirections() throws {
        let folder = try makeTemporaryDirectory()
        for (coding, component, decoded, captured) in [
            ("gzip", "gzip", "gzip.json", "gzip.json.gz"),
            ("br", "br", "br.json", "br.json.br"),
            ("zstd", "zstd", "zstd.json", "zstd.json.zst"),
            ("gzip, br", "version.2.json", "version.2.json", "version.2.json.gz.br"),
            ("gzip", "archive.gz", "archive.gz", "archive.gz.gz")
        ] {
            let url = "https://api.test/\(component)"
            let request = BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: 1, complete: true, encoding: coding),
                                      contentType: "application/json")
            var choice = SaveBodyFormat.Choice(mode: .decoded, directory: folder)
            for (expected, index) in [(decoded, 1), (captured, 0), (decoded, 1), (captured, 0)] {
                let (panel, format) = CaptureFilePanels.bodyPanel(url: url, request: request, choice: choice, offersChoice: true)
                XCTAssertEqual(panel.nameFieldStringValue, expected)
                XCTAssertFalse(panel.isExtensionHidden)
                XCTAssertEqual(panel.directoryURL?.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
                try selectBodyFormat(index, in: panel)
                choice = try XCTUnwrap(format.nextChoice)
                XCTAssertNil(choice.editedName)
            }
        }
    }

    func testSaveBodyFormatSwitchKeepsTheWholeEditedName() throws {
        let folder = try makeTemporaryDirectory()
        let url = "https://api.test/gzip"
        let request = BodyRequest(flowID: "f", side: .response, stored: StoredBody(bytes: 1, complete: true, encoding: "gzip"),
                                  contentType: "application/json")
        for editedName in ["client.v2.json", "client", "client.gz"] {
            var choice = SaveBodyFormat.Choice(mode: .decoded, directory: folder)
            for index in [1, 0, 1] {
                let (panel, format) = CaptureFilePanels.bodyPanel(url: url, request: request, choice: choice, offersChoice: true)
                if choice.editedName == nil { panel.nameFieldStringValue = editedName }
                XCTAssertEqual(panel.nameFieldStringValue, editedName)
                try selectBodyFormat(index, in: panel)
                choice = try XCTUnwrap(format.nextChoice)
                XCTAssertEqual(choice.editedName, editedName)
            }
        }
    }

    private func selectBodyFormat(_ index: Int, in panel: NSSavePanel) throws {
        let stack = try XCTUnwrap(panel.accessoryView as? NSStackView)
        let popup = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? NSPopUpButton }.first)
        popup.selectItem(at: index)
        let action = try XCTUnwrap(popup.action)
        XCTAssertTrue(popup.sendAction(action, to: popup.target))
    }
}
