import Foundation
import XCTest
@testable import Mitten

@MainActor
final class CaptureFileTests: XCTestCase {
    func testRoundTripRetainedMetadataBodiesOrderAndScopes() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        var file = store.snapshot()
        var replay = try XCTUnwrap(file.flows.first { $0.id == "order-17" })
        replay = TrafficFlow(id: "edited", method: replay.method, url: replay.url, started: 1100,
                             ended: 1101, status: 201, statusReason: "Created",
                             request: .init(headers: replay.request.headers, body: .init(kind: .text, text: #"{"quantity":12}"#, replayUTF8: true)),
                             response: .init(body: .init(kind: .text, text: #"{"ok":true}"#)),
                             replayOf: "order-17", appScope: replay.appScope, domainScope: replay.domainScope)
        file.flows.append(replay)
        file.flows[0].response.headers = [Header("Set-Cookie", "first"), Header("Set-Cookie", "second")]
        file.flows[0].response.trailers = [Header("grpc-status", "13")]
        file.flows[0].response.trailersTruncated = true
        file.selectedID = replay.id
        file.filter = "status:201"
        file.scope = try XCTUnwrap(TrafficScope.domain(replay.url))
        let url = try makeTemporaryDirectory().appendingPathComponent("Parcel.mitten")
        try file.write(to: url)
        store.reset() // Close; restoration uses only bytes on disk.
        let restored = FlowStore()
        try restored.restore(CaptureFile.read(from: url), name: url.lastPathComponent)
        XCTAssertNil(restored.sessionID)
        XCTAssertEqual(restored.snapshot().flows, file.flows)
        XCTAssertEqual(restored.order, file.flows.map(\.id))
        XCTAssertEqual(restored.visibleRows.map(\.id), ["edited"])
        XCTAssertEqual(restored.selected?.status, 201)
        XCTAssertEqual(restored.appEntries.map(\.count), [41])
        XCTAssertEqual(restored.domainEntries.reduce(0) { $0 + $1.count }, 41)
        restored.selectOriginal(try XCTUnwrap(restored.selected?.replayOf))
        XCTAssertEqual(restored.selected?.status, 422)
        XCTAssertEqual(restored.selected?.request.body?.text, PreviewFixture.request)
        XCTAssertEqual(restored.selected?.response.body?.text, PreviewFixture.response)
        XCTAssertEqual(restored.filter, "")
        let oldPresentation = restored.presentationID
        try restored.restore(file, name: "Again.mitten")
        XCTAssertNotEqual(restored.presentationID, oldPresentation)
        restored.apply(PreviewFixture.events(for: 42), from: PreviewFixture.session)
        XCTAssertEqual(restored.order.count, 41)
    }

    func testNativeCaptureTimingRoundTripAndLegacyElapsedOnlyRows() throws {
        let store = FlowStore()
        store.begin("timing")
        let timing = RequestTiming(requestEnd: 103, responseStart: 108, responseEnd: 109,
                                   connectStart: 101, tcpEstablished: 104, tlsEstablished: 105,
                                   connection: .new, upstreamTLS: true)
        store.apply([.event(.init(sessionID: "timing", type: .response, flowID: "timed", method: "POST",
                                  url: "https://parcel.test/orders", started: 100, ended: 110, status: 200, timing: timing)),
                     .event(.init(sessionID: "timing", type: .response, flowID: "old", method: "GET",
                                  url: "https://parcel.test/old", started: 110, ended: 111, status: 204))], from: "timing")
        store.selectedID = "timed"
        let directory = try makeTemporaryDirectory()
        for version in [CaptureFile.previewVersion, CaptureFile.bodyVersion] {
            var file = store.snapshot()
            file.version = version
            let url = directory.appendingPathComponent("timing-\(version).mitten")
            var withoutTiming = file
            withoutTiming.flows[0].timing = nil
            XCTAssertEqual(file.estimatedSize - withoutTiming.estimatedSize, timing.retainedBytes)
            try file.write(to: url)
            let restored = FlowStore()
            try restored.restore(CaptureFile.read(from: url), name: url.lastPathComponent)
            XCTAssertEqual(restored.selected?.timing, timing)
            XCTAssertEqual(restored.snapshot().flows, file.flows)
            let old = try XCTUnwrap(restored.flows["old"])
            XCTAssertNil(old.timing)
            XCTAssertEqual(RequestTimingWaterfall(old).unattributed, 1)
        }
    }

    func testMalformedNativeTimingDoesNotDiscardCaptureRows() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        let file = store.snapshot()
        let directory = try makeTemporaryDirectory()
        let original = directory.appendingPathComponent("original.mitten")
        let malformed = directory.appendingPathComponent("malformed.mitten")
        try file.write(to: original)
        let lines = try Data(contentsOf: original).split(separator: 10)
        var first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1])) as? [String: Any])
        first["timing"] = ["requestEnd": "bad", "responseStart": [1, 2], "connection": "future", "upstreamTLS": "bad"]
        var rewritten = Data(lines[0]) + Data([10]) + (try JSONSerialization.data(withJSONObject: first)) + Data([10])
        for line in lines.dropFirst(2) { rewritten.append(contentsOf: line); rewritten.append(10) }
        try rewritten.write(to: malformed)
        let restored = try CaptureFile.read(from: malformed).capture
        XCTAssertEqual(restored.flows.map(\.id), file.flows.map(\.id))
        XCTAssertFalse(restored.flows[0].timing?.hasEvidence ?? false)
        XCTAssertEqual(RequestTimingWaterfall(restored.flows[0]), RequestTimingWaterfall(file.flows[0]))
    }

    func testIncompleteAndInterruptedBodiesRemainIneligible() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        var file = store.snapshot()
        let kinds: [BodyPreview.Kind] = [.released, .unavailable, .binary, .text]
        for (index, kind) in kinds.enumerated() {
            file.flows[index].request.body = .init(kind: kind, text: kind == .text ? "partial" : nil,
                                                    truncated: true, mime: "text/plain", byteCount: 100_000,
                                                    replayUTF8: false)
            file.flows[index].request.headersTruncated = true
            file.flows[index].methodTruncated = true
            file.flows[index].urlTruncated = true
        }
        file.flows[4].request.body = nil
        file.flows[4].interrupted = true
        let url = try makeTemporaryDirectory().appendingPathComponent("incomplete.mitten")
        try file.write(to: url)
        try store.restore(CaptureFile.read(from: url), name: "incomplete.mitten")
        XCTAssertEqual(store.snapshot().flows, file.flows)
        for flow in file.flows.prefix(5) { XCTAssertThrowsError(try ReplayDraft(flow)) }
        XCTAssertTrue(file.flows.contains { $0.interrupted })
        XCTAssertFalse(store.flows.values.contains { $0.isPending })
    }

    func testFailedOpenKeepsPreviousCaptureAndFile() async throws {
        let capture = CaptureSession()
        PreviewFixture.seed(capture.store)
        let before = capture.store.snapshot()
        let identity = capture.store.presentationID
        let url = try makeTemporaryDirectory().appendingPathComponent("capture.mitten")
        try await capture.saveCapture(to: url)
        let goodBytes = try Data(contentsOf: url)
        for bytes in [Data("{bad".utf8), Data(#"{"format":"com.hedworth.mitten.capture","version":999}"#.utf8)] {
            let bad = url.deletingLastPathComponent().appendingPathComponent("bad.mitten")
            try bytes.write(to: bad)
            do { try await capture.openCapture(from: bad); XCTFail("Opened invalid capture") } catch { }
            XCTAssertEqual(capture.store.presentationID, identity)
            XCTAssertEqual(capture.store.snapshot().flows, before.flows)
            XCTAssertFalse(capture.fileBusy)
        }
        var invalid = before
        invalid.flows.append(invalid.flows[0])
        XCTAssertThrowsError(try invalid.write(to: url))
        XCTAssertEqual(try Data(contentsOf: url), goodBytes)
        XCTAssertThrowsError(try before.write(to: url.appendingPathComponent("missing/file")))
        XCTAssertEqual(try Data(contentsOf: url), goodBytes)
        try await capture.openCapture(from: url)
        XCTAssertNil(capture.store.sessionID)
        XCTAssertEqual(capture.store.target, before.target)
        XCTAssertEqual(capture.phase, .idle)
    }

    func testRejectsInvalidRelationshipsAndRetentionLimitsBeforeReplacement() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        let original = store.snapshot()
        var variants: [CaptureFile] = []
        var file = original; file.flows[0].replayOf = "missing"; variants.append(file)
        file = original; file.flows[0].replayOf = file.flows[1].id; file.flows[1].replayOf = file.flows[0].id; variants.append(file)
        file = original; file.flows.append(file.flows[0]); variants.append(file)
        file = original; file.selectedID = "missing"; variants.append(file)
        file = original; file.flows[0].request.body = .init(kind: .released, text: "unsafe"); variants.append(file)
        file = original; file.flows[0].request.body = .init(kind: .text, text: String(repeating: "x", count: BodyPreview.limit + 1)); variants.append(file)
        file = original; file.flows[0].request.headers = Array(repeating: Header("X", "Y"), count: 129); variants.append(file)
        file = original; file.flows[0].response.trailers = Array(repeating: Header("X", "Y"), count: 129); variants.append(file)
        file = original; file.flows[0].response.trailers = [Header("X", String(repeating: "y", count: CaptureFile.headerBytesLimit))]; variants.append(file)
        file = original; file.flows[0].status = -1; variants.append(file)
        file = original; file.version = 3; variants.append(file)
        file = original; file.scope = .init(kind: .all, key: "invalid", title: "All Traffic"); variants.append(file)
        for invalid in variants {
            XCTAssertThrowsError(try store.restore(invalid, name: "invalid"))
            XCTAssertEqual(store.snapshot().flows, original.flows)
            XCTAssertEqual(store.sessionID, PreviewFixture.session)
        }
        XCTAssertThrowsError(try original.validate(rowLimit: 2))
        XCTAssertThrowsError(try original.validate(previewLimit: 0))
        XCTAssertThrowsError(try original.validate(urlLimit: 1))
        let url = try makeTemporaryDirectory().appendingPathComponent("oversized.mitten")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(CaptureFile.maximumBytes + 1))
        try handle.close()
        XCTAssertThrowsError(try CaptureFile.read(from: url))
    }
    func testLocalParcelSaveCloseReopenAndLateReplayCannotChangeFile() async throws {
        let base = try PythonOrigin.start("replay_origin.py", in: self)
        let path = "/v1/orders?marker=saved-capture-roundtrip&escape=%2F"
        let capture = CaptureSession()
        let store = capture.store
        PreviewFixture.seed(store)
        var source = try XCTUnwrap(store.selected)
        source.url = base + path
        let request = try ReplayDraft(source).prepared()
        let original: (MessageSnapshot, Int?, String?) = await withCheckedContinuation { continuation in
            ReplayTransport { snapshot, status, error, _ in
                continuation.resume(returning: (snapshot, status, error))
            }.send(request)
        }
        XCTAssertEqual(original.1, 422)
        store.apply([.event(.init(sessionID: PreviewFixture.session, type: .response, flowID: source.id,
                                  url: source.url, ended: 1003, status: original.1, response: original.0))], from: PreviewFixture.session)
        var draft = try ReplayDraft(try XCTUnwrap(store.selected))
        draft.body = #"{"quantity":12}"#
        try store.sendRequest(draft)
        await eventually("the replay's response", timeout: .seconds(2)) { store.selected?.isPending != true }
        XCTAssertEqual(store.selected?.status, 201)
        XCTAssertEqual(store.selected?.response.body?.text, #"{"ok":true,"received":{"quantity":12}}"#)
        let replayID = try XCTUnwrap(store.selectedID)
        let url = try makeTemporaryDirectory().appendingPathComponent("Parcel.mitten")
        try await capture.saveCapture(to: url)
        capture.closeWindow()
        try await capture.openCapture(from: url)
        XCTAssertEqual(store.selectedID, replayID)
        XCTAssertEqual(store.selected?.status, 201)
        store.selectOriginal(try XCTUnwrap(store.selected?.replayOf))
        XCTAssertEqual(store.selected?.status, 422)
        XCTAssertEqual(store.selected?.request.body?.text, PreviewFixture.request)

        // Save/reopen while a real transport is still pending, with the same replay ID in both views.
        draft.url = base + "/gated"
        try store.sendRequest(draft)
        let pendingID = try XCTUnwrap(store.selectedID)
        // Restoring a capture cancels outstanding sends. Make sure the origin
        // is holding this request before testing delivery after restoration.
        try await eventually("the origin to receive the gated replay") {
            try await originJSON([String: Int].self, base + "/counts")["/gated"] == 1
        }
        try await capture.saveCapture(to: url)
        try await capture.openCapture(from: url)
        let reopened = store.snapshot()
        XCTAssertEqual(store.flows[pendingID]?.interrupted, true)
        // The origin cannot complete the pending response until after restore.
        var releaseDraft = draft
        releaseDraft.method = "GET"
        releaseDraft.body = ""
        releaseDraft.url = base + "/release"
        let releaseRequest = try releaseDraft.prepared()
        await withCheckedContinuation { continuation in
            ReplayTransport { _, _, _, _ in continuation.resume() }.send(releaseRequest)
        }
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(store.snapshot().flows, reopened.flows)
        XCTAssertNil(store.flows[pendingID]?.status)
        var countDraft = draft
        countDraft.method = "GET"
        countDraft.body = ""
        countDraft.url = base + "/counts"
        let countRequest = try countDraft.prepared()
        let counts: MessageSnapshot = await withCheckedContinuation { continuation in
            ReplayTransport { snapshot, _, _, _ in continuation.resume(returning: snapshot) }.send(countRequest)
        }
        let data = try XCTUnwrap(counts.body?.text?.data(using: .utf8))
        let received = try JSONDecoder().decode([String: Int].self, from: data)
        XCTAssertEqual(received[path], 2) // One original and one explicit edit; Open sends nothing.
        XCTAssertEqual(received["/gated"], 1)
    }

    func testLargeCapturedURLAndNonRegularFiles() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        var file = store.snapshot()
        file.flows[0].url = "https://localhost/" + String(repeating: "a", count: 100_000)
        let url = try makeTemporaryDirectory().appendingPathComponent("large-url.mitten")
        try file.write(to: url)
        XCTAssertEqual(try CaptureFile.read(from: url).capture.flows[0].url, file.flows[0].url)
        XCTAssertThrowsError(try CaptureFile.read(from: url.deletingLastPathComponent()))
        let fifo = url.deletingLastPathComponent().appendingPathComponent("pipe.mitten")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try CaptureFile.read(from: fifo))
    }

    func testBusyRetentionSnapshotPreservesReleasedPreviewsAndSelection() throws {
        let store = FlowStore(rowLimit: 80, previewLimit: 256 * 1024)
        PreviewFixture.seed(store)
        for batch in 0..<20 {
            store.apply((0..<10).flatMap { PreviewFixture.events(for: 40 + batch * 10 + $0, withLargeBody: true) },
                        from: PreviewFixture.session)
        }
        XCTAssertGreaterThan(store.evicted, 0)
        XCTAssertGreaterThan(store.released, 0)
        let file = store.snapshot()
        let url = try makeTemporaryDirectory().appendingPathComponent("busy.mitten")
        try file.write(to: url)
        let restored = FlowStore()
        try restored.restore(CaptureFile.read(from: url), name: "busy.mitten")
        XCTAssertEqual(restored.snapshot().flows, file.flows)
        XCTAssertEqual(restored.selectedID, "order-17")
        XCTAssertEqual(restored.evicted, store.evicted)
        XCTAssertEqual(restored.released, store.released)
        XCTAssertEqual(restored.previewBytes, store.previewBytes)
    }

    func testTargetlessCaptureRetainsExplicitAppScope() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        var file = store.snapshot()
        file.target = nil
        let app = TrafficScope(kind: .app, key: "mitten:composer", title: "Mitten")
        file.flows = Array(file.flows.prefix(1))
        file.flows[0].appScope = app
        file.scope = app
        file.selectedID = file.flows[0].id
        let url = try makeTemporaryDirectory().appendingPathComponent("targetless.mitten")
        try file.write(to: url)
        try store.restore(CaptureFile.read(from: url), name: "targetless.mitten")
        XCTAssertNil(store.target)
        XCTAssertNil(store.sessionID)
        XCTAssertNotNil(store.presentationID)
        XCTAssertEqual(store.appEntries, [TrafficScopeEntry(scope: app, count: 1)])
        XCTAssertEqual(store.selectedID, file.selectedID)
    }

    func testFailedAtomicReplacementPreservesExistingFile() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        let directory = try makeTemporaryDirectory()
        let url = directory.appendingPathComponent("existing.mitten")
        try store.snapshot().write(to: url)
        let before = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        var replacement = store.snapshot()
        replacement.flows.removeLast()
        XCTAssertThrowsError(try replacement.write(to: url))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testCaptureWithMoreThan128MiBOfHeadersRoundTripsIncrementally() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        var file = store.snapshot()
        let source = try XCTUnwrap(file.flows.first)
        let headers = [Header("X-Large", String(repeating: "a", count: 32 * 1024 - 7))]
        file.flows = (0..<2_100).map { index in
            TrafficFlow(id: "large-\(index)", method: "GET", url: source.url, status: 200,
                        request: .init(headers: headers, body: .init(kind: .empty)),
                        response: .init(headers: headers, body: .init(kind: .empty)), appScope: source.appScope)
        }
        file.selectedID = nil
        let url = try makeTemporaryDirectory().appendingPathComponent("large-headers.mitten")
        try file.write(to: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertGreaterThan((attributes[.size] as? NSNumber)?.intValue ?? 0, 128 * 1024 * 1024)
        let restored = try CaptureFile.read(from: url)
        XCTAssertEqual(restored.capture.flows, file.flows)
    }

    func testPrivateAtomicWriteAndInterruptedRecordsKeepPreviousFile() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        let file = store.snapshot()
        let directory = try makeTemporaryDirectory()
        let url = directory.appendingPathComponent("private.mitten")
        try file.write(to: url)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try file.write(to: url, beforeCommit: { throw CaptureFileError.changed }))
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["private.mitten"])
        let interrupted = directory.appendingPathComponent("interrupted.mitten")
        try before.dropLast().write(to: interrupted)
        XCTAssertThrowsError(try CaptureFile.read(from: interrupted))
        let firstNewline = try XCTUnwrap(before.firstIndex(of: 10))
        try before.prefix(through: firstNewline).write(to: interrupted)
        XCTAssertThrowsError(try CaptureFile.read(from: interrupted))
        try Data(#"{"capture":{"format":"com.hedworth.mitten.capture","version":999}}"#.utf8).write(to: interrupted)
        let handle = try FileHandle(forWritingTo: interrupted)
        try handle.seekToEnd(); try handle.write(contentsOf: Data([10])); try handle.close()
        XCTAssertThrowsError(try CaptureFile.read(from: interrupted)) { error in
            guard case CaptureFileError.version(999) = error else { return XCTFail("Expected unsupported version: \(error)") }
        }
    }

    func testContradictoryBodyMetadataCannotEnableRequestActions() throws {
        let store = FlowStore()
        PreviewFixture.seed(store)
        var file = store.snapshot()
        for body in [BodyPreview(kind: .empty, byteCount: 10),
                     BodyPreview(kind: .text, text: "partial", byteCount: 12, replayUTF8: true)] {
            file.flows[0].request.body = body
            XCTAssertThrowsError(try file.validate())
        }
        // Released previews keep their original byte count/attestation, but remain ineligible.
        file.flows[0].request.body = .init(kind: .released, byteCount: 12, replayUTF8: true)
        XCTAssertNoThrow(try file.validate())
        XCTAssertThrowsError(try ReplayDraft(file.flows[0]))
        var draft = try ReplayDraft(try XCTUnwrap(store.selected))
        draft.method = String(repeating: "A", count: 70 * 1024)
        XCTAssertThrowsError(try draft.prepared())
    }

    func testImportedRetentionCountersCannotOverflowOnReplay() throws {
        let seed = FlowStore()
        PreviewFixture.seed(seed)
        var file = seed.snapshot()
        file.flows = [try XCTUnwrap(seed.selected), file.flows[0]]
        file.evicted = Int.max
        file.released = Int.max
        let store = FlowStore(rowLimit: 2, previewLimit: 256)
        try store.restore(file, name: "max-counters.mitten")
        var draft = try ReplayDraft(try XCTUnwrap(store.selected))
        draft.url = "http://127.0.0.1:1/unavailable"
        draft.body = String(repeating: "a", count: BodyPreview.limit)
        try store.sendRequest(draft)
        XCTAssertEqual(store.evicted, Int.max)
        XCTAssertEqual(store.released, Int.max)
        XCTAssertEqual(store.selected?.request.body?.kind, .released)
    }

    func testWindowClosureCancelsWriterAndKeepsItExclusiveUntilCleanup() async throws {
        let started = expectation(description: "Writer reached commit boundary")
        let gate = DispatchSemaphore(value: 0)
        let capture = CaptureSession(beforeCaptureCommit: {
            started.fulfill()
            guard gate.wait(timeout: .now() + 10) == .success else { throw CaptureFileError.changed }
        })
        PreviewFixture.seed(capture.store)
        let url = try makeTemporaryDirectory().appendingPathComponent("exclusive.mitten")
        let previous = Data("previous".utf8)
        try previous.write(to: url)
        let writing = Task { try await capture.saveCapture(to: url) }
        await fulfillment(of: [started], timeout: 5)
        capture.closeWindow()
        XCTAssertTrue(capture.fileBusy)
        do { try await capture.saveCapture(to: url); XCTFail("Second writer overlapped") } catch { }
        gate.signal()
        do { try await writing.value; XCTFail("Closed window committed a capture") } catch is CancellationError { }
        XCTAssertFalse(capture.fileBusy)
        XCTAssertEqual(try Data(contentsOf: url), previous)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path),
                       [url.lastPathComponent])
    }

    func testResetFencesStagedSave() async throws {
        let started = expectation(description: "Archive staged")
        let gate = DispatchSemaphore(value: 0)
        let capture = CaptureSession(beforeCaptureCommit: {
            started.fulfill()
            guard gate.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
        })
        PreviewFixture.seed(capture.store)
        let folder = try makeTemporaryDirectory()
        let url = folder.appendingPathComponent("reset.mitten")
        let previous = Data("previous".utf8)
        try previous.write(to: url)
        let writing = Task { try await capture.saveCapture(to: url) }
        await fulfillment(of: [started], timeout: 5)
        capture.store.reset()
        gate.signal()
        do { try await writing.value; XCTFail("Reset presentation committed a capture") } catch CaptureFileError.changed { }
        XCTAssertEqual(try Data(contentsOf: url), previous)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [url.lastPathComponent])
        XCTAssertFalse(capture.fileBusy)
    }

    func testComposedCaptureRetainsLocalIdentityAndReplayLinks() throws {
        let store = FlowStore()
        var draft = ReplayDraft()
        draft.url = "http://127.0.0.1:1/composed-saved"
        try store.sendRequest(draft)
        let original = try XCTUnwrap(store.selected)
        XCTAssertTrue(original.isLocallySent)
        try store.sendRequest(ReplayDraft(original))
        let replay = try XCTUnwrap(store.selectedID)
        let file = try makeTemporaryDirectory().appendingPathComponent("composed.mitten")
        try store.snapshot().write(to: file)
        let restored = FlowStore()
        try restored.restore(CaptureFile.read(from: file), name: "composed.mitten")
        XCTAssertNil(restored.target)
        XCTAssertTrue(restored.flows.values.allSatisfy(\.isLocallySent))
        XCTAssertEqual(restored.selectedID, replay)
        XCTAssertEqual(restored.appEntries, [TrafficScopeEntry(scope: .mitten, count: 2)])
        restored.selectOriginal(original.id)
        restored.setFilter("app:Mitten")
        XCTAssertEqual(restored.selected?.id, original.id)
        XCTAssertEqual(restored.visibleRows.map(\.appName), ["Mitten", "Replay"])
    }

    func testEmptySavedPreviewFailsWithoutTrapping() {
        XCTAssertThrowsError(try PreviewFixture.savedCapture(FlowStore()))
    }
}
