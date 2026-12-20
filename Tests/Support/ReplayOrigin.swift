import CryptoKit
import Foundation
import XCTest
@testable import Mitten

/// Helpers for the tests that send requests to replay_origin.py and read back what it received.
@MainActor
extension XCTestCase {
    struct UploadEvidence: Decodable {
        let path: String
        let method: String
        let contentType: String?
        let length: Int
        let bytes: Int
        let coding: String?
        let framing: String?
        let sha256: String?
    }

    func startReplayOrigin() throws -> String {
        try PythonOrigin.start("replay_origin.py", in: self)
    }

    func originJSON<T: Decodable>(_ type: T.Type, _ address: String) async throws -> T {
        let (data, _) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: address)))
        return try JSONDecoder().decode(type, from: data)
    }

    func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    func storedRequest(_ store: FlowStore, spool: BodySpool, id: String, url: String, bytes: Data,
                       coding: String? = nil, digest: Bool = false, final: Bool = true,
                       contentType: String = "text/plain; charset=utf-8") throws {
        let session = try XCTUnwrap(store.sessionID)
        var headers = [Header("Content-Type", contentType), Header("Content-Length", "9")]
        if let coding { headers.append(Header("Content-Encoding", coding)) }
        if digest { headers.append(Header("Content-Digest", "sha-256=:the-original-digest:")) }
        let record = try spool.keep(bytes, id, side: .request, encoding: coding)
        store.apply([.event(.init(sessionID: session, type: .request, flowID: id, method: "POST", url: url,
                                  request: .init(headers: headers))),
                     .event(.init(sessionID: session, type: .stored, bodies: [record]))], from: session)
        if final {
            store.apply([.event(.init(sessionID: session, type: .request, flowID: id,
                                      request: .init(body: .init(kind: .unavailable))))], from: session)
        }
        store.selectedID = id
    }

    func finishedReplay(_ store: FlowStore, _ id: String, outgoing: Bool = false) async throws -> TrafficFlow {
        await eventually("replay \(id) to settle", timeout: .seconds(6)) {
            store.flows[id].map { !$0.isPending && (!outgoing || $0.request.stored != nil) } == true
        }
        return try XCTUnwrap(store.flows[id])
    }
}
