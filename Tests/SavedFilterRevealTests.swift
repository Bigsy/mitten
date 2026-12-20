import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Mitten

/// Hosts the real request table offscreen and checks how saved filters reveal rows. Nothing is ordered on screen.
/// A class apart from TrafficTableLayoutTests so parallel testing can run the two on separate workers.
@MainActor
final class SavedFilterRevealTests: TrafficTableTestCase {
    func testRestoredFilterSelectionFitsWithoutResizingTheInspectorSplit() throws {
        for width: CGFloat in [900, 1280] {
            for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
                let store = comparisonFixture(olderRows: width == 900 ? 35 : 0)
                let (window, table, reveal) = try renderTrafficWindow(store, width: width, appearance: appearance,
                                                                     withHeader: true)
                defer { window.close() }
                let scroll = try XCTUnwrap(table.enclosingScrollView)
                scroll.scrollerStyle = .legacy
                reveal.apply("status:422", to: store)
                settle()
                XCTAssertNil(store.selected)
                XCTAssertEqual(table.selectedRow, -1)
                if width == 900 {
                    table.scrollColumnToVisible(lastVisibleColumn(in: table))
                    settle()
                }
                let unselectedViewport = scroll.documentVisibleRect
                if width == 900 { XCTAssertGreaterThan(unselectedViewport.minX, 0) }

                reveal.apply("host:api.parcel.test", to: store)
                settle()
                let clip = scroll.documentVisibleRect
                let row = try selectedRow(in: table, store: store)
                XCTAssertEqual(clip.height, unselectedViewport.height, accuracy: 1)
                XCTAssertEqual(clip.minX, unselectedViewport.minX, accuracy: 1)
                XCTAssertGreaterThanOrEqual(row.minY, clip.minY - 1)
                XCTAssertLessThanOrEqual(row.maxY, clip.maxY + 1)
                XCTAssertEqual(clip.maxY, row.maxY, accuracy: 1, "only reveal the portion below the viewport")
            }
        }
    }

    func testAlreadyMatchingPresetsAndLiveChangesPreserveTheViewport() throws {
        let store = comparisonFixture(olderRows: 30)
        let (window, table, reveal) = try renderTrafficWindow(store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        reveal.apply("host:api.parcel.test", to: store)
        settle()
        let away = try scrollFromSelection(table, store: store)
        reveal.apply("host:api.parcel.test", to: store)
        settle()
        XCTAssertEqual(scroll.documentVisibleRect, away)
        reveal.apply("host:parcel.test", to: store)
        settle()
        XCTAssertEqual(scroll.documentVisibleRect, away)

        store.apply([fixtureResponse("appended", status: 200)], from: PreviewFixture.session)
        store.apply([fixtureResponse(PreviewFixture.comparisonPreviewID, status: 201)], from: PreviewFixture.session)
        settle()
        XCTAssertEqual(scroll.documentVisibleRect, away)
        store.apply((0..<50).map { fixtureResponse("eviction-\($0)", status: 200) }, from: PreviewFixture.session)
        settle()
        XCTAssertGreaterThan(store.evicted, 0)
        XCTAssertLessThan(scroll.documentVisibleRect.maxY, table.bounds.maxY - table.rowHeight)
        XCTAssertGreaterThan(try selectedRow(in: table, store: store).minY, scroll.documentVisibleRect.maxY)

        store.selectOriginal(PreviewFixture.comparisonPreviewID)
        settle()
        XCTAssertLessThanOrEqual(try selectedRow(in: table, store: store).maxY, scroll.documentVisibleRect.maxY + 1)
        store.selectedID = nil
        store.setFilter("")
        settle()
        table.scrollRowToVisible(table.numberOfRows - 1)
        settle()
        store.apply([fixtureResponse("new-tail", status: 200)], from: PreviewFixture.session)
        settle()
        XCTAssertLessThanOrEqual(table.rect(ofRow: table.numberOfRows - 1).maxY, scroll.documentVisibleRect.maxY + 1)
    }

    func testPendingSavedFilterRevealsOnlyWithoutNewerScroll() async throws {
        for userScroll in [false, true] {
            let store = comparisonFixture(olderRows: 130)
            let (window, table, reveal) = try renderTrafficWindow(store)
            defer { window.close() }
            let scroll = try XCTUnwrap(table.enclosingScrollView)
            reveal.apply("status:422", to: store)
            settle()
            XCTAssertNil(store.selected)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 120))
            scroll.reflectScrolledClipView(scroll.contentView)

            let (scanned, release) = pauseComparisonSearch(store)
            defer { release.finish() }
            reveal.apply("body:parcel-match", to: store)
            await fulfillment(of: [scanned], timeout: 3)
            XCTAssertTrue(store.awaitingContentResults)
            settle()
            let start = scroll.documentVisibleRect.minY
            if userScroll {
                // Offscreen windows do not receive physical wheel events. Drive the native scroller tracking path.
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                scroll.contentView.scroll(to: CGPoint(x: 0, y: start + 180))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle()
                XCTAssertGreaterThan(scroll.documentVisibleRect.minY, start)
            }
            let userY = scroll.documentVisibleRect.minY
            release.finish()
            try await waitForSearch(in: store)

            let row = try selectedRow(in: table, store: store)
            if userScroll {
                XCTAssertEqual(scroll.documentVisibleRect.minY, userY, accuracy: 1)
                XCTAssertGreaterThan(row.minY, scroll.documentVisibleRect.maxY)
            } else {
                XCTAssertEqual(scroll.documentVisibleRect.maxY, row.maxY, accuracy: 1)
            }
        }
    }

    func testSettledSavedMissAndSupersededApplyCannotRevealFromLiveTraffic() async throws {
        let store = comparisonFixture(olderRows: 130)
        let (window, table, reveal) = try renderTrafficWindow(store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        reveal.apply("status:422", to: store)
        settle()
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        let (scanned, release) = pauseComparisonSearch(store)
        defer { release.finish() }
        reveal.apply("body:parcel-match", to: store)
        await fulfillment(of: [scanned], timeout: 3)
        store.contentSearchCheckpointForTesting = nil
        reveal.apply("status:422 method:GET", to: store)
        release.finish()
        try await waitForSearch(in: store)
        XCTAssertNil(store.selected)
        XCTAssertEqual(store.filterApplication.membership, .excluded)
        let before = scroll.documentVisibleRect

        store.apply([fixtureResponse(PreviewFixture.comparisonPreviewID, status: 422)], from: PreviewFixture.session)
        settle()
        XCTAssertEqual(scroll.documentVisibleRect.minY, before.minY, accuracy: 1)
        XCTAssertGreaterThan(try selectedRow(in: table, store: store).minY, scroll.documentVisibleRect.maxY)
        XCTAssertEqual(store.filterApplication.membership, .excluded)
    }

    func testNewMatchingPresetCanSupersedePendingContentAfterKnownExclusion() async throws {
        let store = comparisonFixture(olderRows: 130)
        let (window, table, reveal) = try renderTrafficWindow(store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        reveal.apply("status:422", to: store)
        settle()
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        let (scanned, release) = pauseComparisonSearch(store)
        defer { release.finish() }
        reveal.apply("body:parcel-match", to: store)
        await fulfillment(of: [scanned], timeout: 3)
        XCTAssertEqual(store.selectedMembership, .pending)
        XCTAssertTrue(store.selectedWasExcluded)
        reveal.apply("host:api.parcel.test", to: store)
        XCTAssertEqual(reveal.pendingRow(in: store), PreviewFixture.comparisonPreviewID)
        release.finish()
        try await waitForSearch(in: store)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, try selectedRow(in: table, store: store).maxY, accuracy: 1)
    }

    func testPendingLiveRecheckDoesNotConsumeASavedFilterHitBeforeLayout() async throws {
        let store = comparisonFixture(olderRows: 130)
        let (window, table, reveal) = try renderTrafficWindow(store)
        defer { window.close() }
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        reveal.apply("status:422", to: store)
        settle()
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)

        let (scanned, release) = pauseComparisonSearch(store)
        defer { release.finish() }
        let query = ["parc", "arcel", "arc", "match", "mat", "tch", "parcel-match", "cel", "el"]
            .map { "body:\($0)" }.joined(separator: " ")
        reveal.apply(query, to: store)
        await fulfillment(of: [scanned], timeout: 3)
        let (rescanned, releaseRecheck) = pauseComparisonSearch(store)
        defer { releaseRecheck.finish() }
        let replacement = fixtureResponse(PreviewFixture.comparisonPreviewID, status: 202)
        withObservationTracking {
            _ = store.filterApplication.membership
        } onChange: {
            // Queue the live update as the verified hit is published, ahead of the deferred reveal.
            DispatchQueue.main.async { store.apply([replacement], from: PreviewFixture.session) }
        }
        release.finish()
        await fulfillment(of: [rescanned], timeout: 3)
        settle()
        XCTAssertEqual(store.selectedMembership, .pending)
        XCTAssertEqual(store.filterApplication.membership, .included)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 120, accuracy: 1)
        releaseRecheck.finish()
        try await waitForSearch(in: store)
        XCTAssertEqual(store.selected?.status, 202)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, try selectedRow(in: table, store: store).maxY, accuracy: 1)
    }

    func testDelayedNativeReopenGatesModalsAndDiscardsTheOldSavedReveal() async throws {
        let folder = try makeTemporaryDirectory()
        let root = folder.appendingPathComponent("private/bodies")
        let spool = try BodySpool(root: root, id: UUID().uuidString)
        let store = comparisonFixture(olderRows: 130, spoolRoot: root, bodies: spool)
        defer { store.discardBodiesNow() }
        let id = PreviewFixture.comparisonPreviewID
        let body = Data("parcel-match".utf8)
        let record = try spool.keep(body, id)
        store.apply([.event(.init(sessionID: PreviewFixture.session, type: .stored, bodies: [record]))],
                    from: PreviewFixture.session)
        XCTAssertEqual(store.storedBytes, record.diskBytes)
        try store.applyNote("Checked the Parcel response", to: XCTUnwrap(store.noteTarget(for: id)))

        let saved = folder.appendingPathComponent("Parcel.mitten")
        let capture = CaptureSession(store: store)
        try await capture.saveCapture(to: saved)
        let (window, _, reveal) = try renderTrafficWindow(store, capture: capture)
        defer { window.close() }
        let content = try XCTUnwrap(window.contentView)
        XCTAssertTrue(try XCTUnwrap(findNoteButton(in: content)).isEnabled)

        let parked = expectation(description: "Parked the old spool before the capture inventory")
        let inventory = DispatchSemaphore(value: 0)
        defer { inventory.signal() }
        spool.delete([], completion: {
            parked.fulfill()
            XCTAssertEqual(inventory.wait(timeout: .now() + .seconds(30)), .success)
        })
        await fulfillment(of: [parked], timeout: 5)
        store.end()
        store.detachBodies(waitingForEngine: false)
        let oldPresentation = store.presentationID

        let cancelWaiting = expectation(description: "Cancelled open reached the parked inventory")
        spool.pendingCleanupQueuedForTesting = { cancelWaiting.fulfill() }
        let cancelledOpen = Task { try await capture.openCapture(from: saved) }
        await fulfillment(of: [cancelWaiting], timeout: 5)
        settle()
        XCTAssertTrue(capture.fileBusy)
        XCTAssertFalse(try XCTUnwrap(findNoteButton(in: content)).isEnabled)
        let didCancel = expectation(description: "Cancelled before the old inventory was released")
        let cancellation = Task {
            let result = await cancelledOpen.result
            didCancel.fulfill()
            return result
        }
        cancelledOpen.cancel()
        await fulfillment(of: [didCancel], timeout: 4)
        do {
            try await cancellation.value.get()
            XCTFail("Cancelled archive was adopted")
        } catch is CancellationError {}
        settle()
        XCTAssertFalse(capture.fileBusy)
        XCTAssertEqual(store.presentationID, oldPresentation)
        let spoolIDs = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { UUID(uuidString: $0) != nil }
        XCTAssertEqual(spoolIDs, [spool.id])
        XCTAssertTrue(try XCTUnwrap(findNoteButton(in: content)).isEnabled)

        reveal.apply("status:422", to: store)
        settle()
        XCTAssertNil(store.selected)
        let scanned = expectation(description: "Old search evaluated the selected response")
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        store.contentSearchCheckpointForTesting = { flowID in
            guard flowID == id else { return }
            scanned.fulfill()
            // Keep the old checkpoint parked through the cancellation that accompanies adoption.
            await Task.detached { for await _ in wait {} }.value
        }
        reveal.apply("body:parcel-match", to: store)
        await fulfillment(of: [scanned], timeout: 5)
        let oldSearch = try XCTUnwrap(store.contentSearchTaskForTesting)
        let reopenWaiting = expectation(description: "Successful open reached the parked inventory")
        spool.pendingCleanupQueuedForTesting = { reopenWaiting.fulfill() }
        let opening = Task { try await capture.openCapture(from: saved) }
        await fulfillment(of: [reopenWaiting], timeout: 5)
        XCTAssertTrue(capture.fileBusy)
        XCTAssertEqual(store.presentationID, oldPresentation)
        XCTAssertEqual(reveal.pendingRow(in: store), id)
        inventory.signal()
        try await opening.value
        try await waitForSearch(in: store)

        XCTAssertFalse(capture.fileBusy)
        XCTAssertNotEqual(store.presentationID, oldPresentation)
        XCTAssertNil(reveal.pendingRow(in: store))
        XCTAssertTrue(oldSearch.isCancelled)
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.selected?.note, "Checked the Parcel response")
        let restored = try XCTUnwrap(store.selected)
        XCTAssertEqual(try store.bodySpool(for: restored)?.open(record.name).readAll(), body)
        let table = try XCTUnwrap(findTable(in: content))
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        let row = try selectedRow(in: table, store: store)
        let clip = scroll.documentVisibleRect
        XCTAssertGreaterThanOrEqual(row.minY, clip.minY - 1)
        XCTAssertLessThanOrEqual(row.maxY, clip.maxY + 1)
        XCTAssertTrue(try XCTUnwrap(findNoteButton(in: content)).isEnabled)

        let away = try scrollFromSelection(table, store: store)
        release.finish()
        await oldSearch.value
        try await waitForSearch(in: store)
        XCTAssertEqual(scroll.documentVisibleRect, away)
        XCTAssertEqual(store.filter, "")
        XCTAssertEqual(store.selected?.id, id)
    }
}

