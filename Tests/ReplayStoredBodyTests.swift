import Foundation
import XCTest
@testable import Mitten

@MainActor
final class ReplayStoredBodyTests: XCTestCase {
    func testBoundUTF8PreviewReplaysOnlyItsOriginalBytesWithOrWithoutAStoredBody() throws {
        let body = "café"
        for binding in [Header("Content-Digest", "sha-256=:fixture:"), Header("Authorization", "Signature fixture")] {
            for hasSpool in [true, false] {
                let message = MessageSnapshot(headers: [Header("Content-Type", "text/plain"), binding],
                                              body: .init(kind: .text, text: body, truncated: false, replayUTF8: true),
                                              stored: hasSpool ? .init(bytes: body.utf8.count, complete: true) : nil)
                let flow = TrafficFlow(id: "signed", method: "POST", url: "https://parcel.test/", request: message)
                let input = try ReplayInput(flow, hasSpool: hasSpool)
                var draft = try input.loadDraft(from: nil)
                XCTAssertEqual(draft.unchangedBodyBytes, body.utf8.count)
                XCTAssertTrue(draft.wireReason?.contains("signature") == true)
                XCTAssertEqual(try draft.prepared().httpBody, Data(body.utf8))
                XCTAssertTrue(try CurlCommand(input, from: nil).text.contains(Data(body.utf8).base64EncodedString()))
                draft.body = "cafe\u{301}"
                XCTAssertThrowsError(try draft.prepared())
            }
        }
    }

    func testStoredEligibilityNeedsFinalMetadataAndNeverOpensTheSpool() throws {
        let spool = try SpoolFixture(self).spool()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        store.begin("held", bodies: spool)
        try storedRequest(store, spool: spool, id: "held-upload", url: "http://127.0.0.1/upload",
                          bytes: Data(repeating: 7, count: ReplayInput.curlLimit + 1), final: false)
        var flow = try XCTUnwrap(store.selected)
        XCTAssertThrowsError(try ReplayInput(flow, hasSpool: true))
        flow.request.streamPreview = .init(kind: .text, text: "prefix", truncated: true)
        XCTAssertThrowsError(try ReplayInput(flow, hasSpool: true))
        flow.request.body = .init(kind: .unavailable)
        let input = try ReplayInput(flow, hasSpool: true)
        XCTAssertNoThrow(try input.validate(.edit))
        XCTAssertThrowsError(try input.validate(.curl)) { XCTAssertTrue($0.localizedDescription.contains("1 MiB")) }
        flow.request.stored?.bytes = ReplayInput.curlLimit
        XCTAssertNoThrow(try ReplayInput(flow, hasSpool: true).validate(.curl))
        flow.request.stored?.bytes = ReplayInput.wireLimit + 1
        XCTAssertThrowsError(try ReplayInput(flow, hasSpool: true))
        flow.request.stored?.bytes = ReplayInput.curlLimit
        flow.request.stored?.released = true
        XCTAssertThrowsError(try ReplayInput(flow, hasSpool: true))
        flow.request.body = .init(kind: .text, text: "attested", replayUTF8: true)
        XCTAssertThrowsError(try ReplayInput(flow, hasSpool: true))
        flow.request.stored?.bytes = "attested".utf8.count
        XCTAssertEqual(try ReplayInput(flow, hasSpool: true).body, "attested")
        flow.request.replayUnsupported = "Request trailers are not supported for replay."
        XCTAssertThrowsError(try ReplayInput(flow, hasSpool: true))
        XCTAssertEqual(spool.openCount, 0)
    }

    func testConflictingCompleteLengthRequiresTheVerifiedBody() throws {
        let spool = try SpoolFixture(self).spool()
        let bytes = Data("abc".utf8)
        let record = try spool.keep(bytes, "length", side: .request)
        let message = MessageSnapshot(headers: [Header("Content-Type", "text/plain")], stored: record.body)
        var flow = TrafficFlow(id: record.flowID, method: "POST", url: "https://parcel.test/", request: message)
        for preview in [BodyPreview(kind: .empty, byteCount: 0),
                        BodyPreview(kind: .text, text: "é", byteCount: 2, replayUTF8: true)] {
            flow.request.body = preview
            XCTAssertThrowsError(try ReplayInput(flow, hasSpool: false))
            let input = try ReplayInput(flow, hasSpool: true)
            XCTAssertNotNil(input.wire)
            XCTAssertEqual(try input.loadDraft(from: spool).prepared().httpBody, bytes)
            XCTAssertTrue(try CurlCommand(input, from: spool).text.contains(bytes.base64EncodedString()))
        }
        // A partial file is only a prefix and says nothing about the complete length.
        flow.request.stored = .init(bytes: 1, complete: false, reason: .bodyLimit)
        flow.request.body = .init(kind: .text, text: "é", byteCount: 2, replayUTF8: true)
        XCTAssertEqual(try ReplayInput(flow, hasSpool: false).body, "é")
    }

    func testStoredTextDecodesStrictlyAndRetainsTheEditedRequestForReplay() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        store.begin("decode", bodies: spool)
        let gzip = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/6tSSE5MO7ySCwDcJomvCAAAAA=="))
        let path = "/upload?marker=slice5-host-decoded"
        try storedRequest(store, spool: spool, id: "decode-root", url: base + path, bytes: gzip, coding: "gzip")
        let beforeNote = try await store.curlRequest("decode-root").text
        let noteTarget = try XCTUnwrap(store.noteTarget(for: "decode-root"))
        try store.applyNote("PRIVATE_NOTE_REPLAY_SENTINEL", to: noteTarget)
        let afterNote = try await store.curlRequest("decode-root").text
        XCTAssertEqual(afterNote, beforeNote)
        var draft = try await store.editRequest("decode-root")
        XCTAssertNil(draft.wire)
        XCTAssertEqual(draft.body, "z café\n")
        XCTAssertNil(try draft.prepared().value(forHTTPHeaderField: "Content-Encoding"))
        let edited = String(repeating: "edited🙂", count: 10_000)
        draft.body = edited
        draft.headers += "\nContent-Encoding: identity"
        try await store.sendEditedRequest(draft)
        let id = try XCTUnwrap(store.selectedID)
        let result = try await finishedReplay(store, id, outgoing: true)
        XCTAssertEqual(result.replayOf, "decode-root")
        XCTAssertNil(result.note)
        XCTAssertEqual(result.request.body?.truncated, true)
        XCTAssertLessThanOrEqual(result.request.body?.text?.utf8.count ?? 0, BodyPreview.limit)
        XCTAssertNotEqual(result.request.body?.replayUTF8, true)
        XCTAssertEqual(result.request.stored?.encoding, "identity")
        let replayAgain = try await store.editRequest(id)
        XCTAssertEqual(replayAgain.body, edited)
        let command = try await store.curlRequest(id)
        XCTAssertTrue(command.text.contains("Content-Encoding: identity"))
        XCTAssertTrue(command.text.contains(Data(edited.utf8).base64EncodedString()))
        try await store.sendEditedRequest(replayAgain)
        _ = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
        let got = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertEqual(got.map(\.path), [path, path])
        XCTAssertEqual(got.map(\.bytes), [edited.utf8.count, edited.utf8.count])
        let expectedHash = hash(Data(edited.utf8))
        XCTAssertEqual(got.map(\.sha256), [expectedHash, expectedHash])
        XCTAssertEqual(got.map(\.coding), ["identity", nil])
        let restored = FlowStore()
        try restored.restore(store.snapshot(), name: "preview-only.mitten")
        XCTAssertNil(restored.flows[id]?.request.stored)
        XCTAssertThrowsError(try ReplayInput(XCTUnwrap(restored.flows[id]), hasSpool: false))

        try storedRequest(store, spool: spool, id: "signed-gzip", url: base + path, bytes: gzip, coding: "gzip", digest: true)
        let signed = try await store.editRequest("signed-gzip")
        XCTAssertEqual(signed.wire?.coding, "gzip")
        XCTAssertTrue(signed.wireReason?.contains("signature") == true)
        XCTAssertEqual(try signed.prepared().value(forHTTPHeaderField: "Content-Encoding"), "gzip")
    }

    func testCompleteStoredTextNeedsAnExactDecodeAndACompatibleCharset() async throws {
        let spool = try SpoolFixture(self).spool()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        store.begin("text-limit", bodies: spool)
        let url = "http://127.0.0.1:1/upload"
        try storedRequest(store, spool: spool, id: "exact", url: url, bytes: Data(repeating: 65, count: ReplayInput.textLimit))
        let exact = try await store.editRequest("exact")
        XCTAssertEqual(exact.body.utf8.count, ReplayInput.textLimit)
        XCTAssertNil(exact.wire)
        try storedRequest(store, spool: spool, id: "over", url: url, bytes: Data(repeating: 65, count: ReplayInput.textLimit + 1))
        let over = try await store.editRequest("over")
        XCTAssertNotNil(over.wire)
        XCTAssertTrue(over.wireReason?.contains("4 MiB") == true)
        try storedRequest(store, spool: spool, id: "ascii", url: url, bytes: Data("café".utf8),
                          contentType: "text/plain; charset=us-ascii")
        let wrongCharset = try await store.editRequest("ascii")
        XCTAssertNotNil(wrongCharset.wire)
        XCTAssertTrue(wrongCharset.wireReason?.contains("ASCII") == true)
        let marked = Data("\u{FEFF}text".utf8)
        try storedRequest(store, spool: spool, id: "bom", url: url, bytes: marked)
        let bom = try await store.editRequest("bom")
        XCTAssertNil(bom.wire)
        XCTAssertEqual(try bom.prepared().httpBody, marked)
        try storedRequest(store, spool: spool, id: "bad-utf8", url: url, bytes: Data([0xff]))
        let invalid = try await store.editRequest("bad-utf8")
        XCTAssertNotNil(invalid.wire)
        XCTAssertTrue(invalid.wireReason?.contains("UTF-8") == true)
    }

    func testVerifiedUploadsUseOneAttemptAndRefuseCorruptionBeforeSend() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        store.begin("wire", bodies: spool)
        let bytes = Data(repeating: 0xb2, count: 5 * 1024 * 1024)
        let prefix = Data(bytes.prefix(65536))
        let copy = hash(bytes)
        for (index, endpoint, status) in [(0, "/upload", 200), (1, "/upload-redirect", 307), (2, "/upload-auth", 401),
                                          (3, "/upload-drop", nil), (4, "/upload", nil), (5, "/upload-drop-early", nil)] {
            let id = "wire-\(index)"
            let path = endpoint + "?marker=slice5-host-wire-\(index)"
            try storedRequest(store, spool: spool, id: id, url: base + path, bytes: bytes, coding: "x-parcel", digest: true)
            let draft = try await store.editRequest(id)
            XCTAssertEqual(draft.wire?.coding, "x-parcel")
            XCTAssertEqual(try draft.prepared().value(forHTTPHeaderField: "Content-Digest"), "sha-256=:the-original-digest:")
            if index == 4 {
                try corruptChunk(spool, row: id, index: 1)
                do { try await store.sendEditedRequest(draft); XCTFail("Corrupt request started") }
                catch { XCTAssertTrue(error.localizedDescription.contains("verified")) }
                XCTAssertEqual(store.selectedID, id)
                continue
            }
            try await store.sendEditedRequest(draft)
            let result = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
            XCTAssertEqual(result.status, status)
            XCTAssertEqual(result.request.stored?.bytes, bytes.count)
            let got = try await originJSON([UploadEvidence].self, base + "/uploads").filter { $0.path == path }
            XCTAssertEqual(got.count, 1)
            XCTAssertEqual(got.first?.length, bytes.count)
            let expected = index == 5 ? Data() : index == 3 ? prefix : bytes
            XCTAssertEqual(got.first?.bytes, expected.count)
            XCTAssertEqual(got.first?.sha256, index < 3 ? copy : hash(expected))
            XCTAssertEqual(got.first?.coding, "x-parcel")
            XCTAssertNil(got.first?.framing)
        }
        let got = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertEqual(got.count, 5)
        let counts = try await originJSON([String: Int].self, base + "/counts")
        XCTAssertNil(counts["/followed"])
    }

    private func corruptChunk(_ spool: BodySpool, row: String, index: Int) throws {
        let file = try FileHandle(forUpdating: spool.directory.appendingPathComponent(row + ".request"))
        defer { try? file.close() }
        let offset = UInt64(BodyFormat.headerSize + index * BodyFormat.sealedChunk)
        try file.seek(toOffset: offset)
        let original = try XCTUnwrap(file.read(upToCount: 1)?.first)
        try file.seek(toOffset: offset)
        try file.write(contentsOf: Data([original ^ 0xff]))
    }

    func testLateUploadReadFailureCancelsWithPartialReceiptAndNoRetry() async throws {
        let base = try startReplayOrigin()
        let spool = try SpoolFixture(self).spool()
        let store = FlowStore()
        defer { store.discardBodiesNow() }
        store.begin("late", bodies: spool)
        let bytes = Data(repeating: 0xb2, count: 24 * 1024 * 1024)
        let path = "/upload-held?marker=slice5-host-late"
        try storedRequest(store, spool: spool, id: "late-root", url: base + path, bytes: bytes, coding: "x-parcel")
        let draft = try await store.editRequest("late-root")
        try await store.sendEditedRequest(draft)
        let id = try XCTUnwrap(store.selectedID)
        try await eventually("the first 64 KiB at the origin") {
            try await originJSON([UploadEvidence].self, base + "/uploads").first?.bytes == 65536
        }
        let lastButOne = bytes.count / BodyFormat.chunkSize - 2
        try corruptChunk(spool, row: "late-root", index: lastButOne)
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: base + "/release")))
        let row = try await finishedReplay(store, id)
        XCTAssertTrue(row.error?.contains("may have received part") == true)
        var evidence: [UploadEvidence] = []
        try await eventually("the origin's upload digest") {
            evidence = try await originJSON([UploadEvidence].self, base + "/uploads")
            return evidence.first?.sha256 != nil
        }
        XCTAssertEqual(evidence.map(\.path), [path])
        let received = try XCTUnwrap(evidence.first?.bytes)
        XCTAssertGreaterThanOrEqual(received, BodyFormat.chunkSize)
        XCTAssertLessThanOrEqual(received, lastButOne * BodyFormat.chunkSize)
        XCTAssertEqual(evidence.first?.sha256, hash(Data(bytes.prefix(received))))
    }

    func testReplayOfAReplayCanSendOnceAtTheRowLimit() async throws {
        let base = try startReplayOrigin()
        let bytes = Data(repeating: 0xff, count: 70_000)
        let store = FlowStore(rowLimit: 2, storedLimit: 2 * BodyFormat.diskSize(bytes.count))
        defer { store.discardBodiesNow() }
        let spool = try SpoolFixture(self).spool()
        store.begin("replay-row-limit", bodies: spool)
        let path = "/upload?marker=slice5-replay-at-row-limit"
        try storedRequest(store, spool: spool, id: "replay-limit-root", url: base + path, bytes: bytes)
        try await store.sendEditedRequest(store.editRequest("replay-limit-root"))
        let first = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
        let nextDraft = try await store.editRequest(first.id)
        try await store.sendEditedRequest(nextDraft)
        let second = try await finishedReplay(store, XCTUnwrap(store.selectedID), outgoing: true)
        XCTAssertNil(store.flows[first.id])
        XCTAssertEqual(second.replayOf, "replay-limit-root")
        let reopened = try await store.editRequest(second.id)
        XCTAssertEqual(reopened.wire?.request.stored.bytes, bytes.count)
        let copied = try await store.curlRequest(second.id)
        XCTAssertTrue(copied.text.contains(bytes.base64EncodedString()))
        let got = try await originJSON([UploadEvidence].self, base + "/uploads")
        XCTAssertEqual(got.map(\.path), [path, path])
        XCTAssertEqual(got.map(\.bytes), [bytes.count, bytes.count])
        let expectedHash = hash(bytes)
        XCTAssertEqual(got.map(\.sha256), [expectedHash, expectedHash])
    }
}
