import Foundation
import XCTest
@testable import Mitten

private extension CurlCommand {
    init(_ flow: TrafficFlow) throws {
        try self.init(ReplayInput(flow, hasSpool: false), from: nil)
    }
}

@MainActor
final class CurlCommandTests: XCTestCase {
    private func flow(body: String = #"{"quantity":0}"#) -> TrafficFlow {
        var flow = TrafficFlow(id: "curl-original", method: "POST", url: "http://localhost/v1/orders?escape=%2F")
        flow.request = .init(headers: [Header("Content-Type", "application/json")],
                             body: body.isEmpty ? .init(kind: .empty) : .init(kind: .text, text: body, replayUTF8: true))
        return flow
    }

    func testUsesReplayEligibilityReasons() {
        let source = flow()
        var variants: [TrafficFlow] = []
        var item = source; item.method = nil; variants.append(item)
        item = source; item.methodTruncated = true; variants.append(item)
        item = source; item.urlTruncated = true; variants.append(item)
        item = source; item.url = "file:///tmp/request"; variants.append(item)
        item = source; item.request.headers = nil; variants.append(item)
        item = source; item.request.headersTruncated = true; variants.append(item)
        item = source; item.request.body = nil; variants.append(item)
        item = source; item.request.body?.truncated = true; variants.append(item)
        item = source; item.request.body?.replayUTF8 = false; variants.append(item)
        item = source; item.request.replayUnsupported = "Trailers are not supported."; variants.append(item)
        for kind in [BodyPreview.Kind.released, .binary, .unavailable] {
            item = source; item.request.body = .init(kind: kind); variants.append(item)
        }
        for method in ["GET", "HEAD", "CONNECT", "TRACE"] {
            item = source; item.method = method; variants.append(item)
        }
        for invalid in variants {
            XCTAssertNotNil(invalid.replayUnavailable)
            XCTAssertThrowsError(try CurlCommand(invalid)) { error in
                XCTAssertEqual(error.localizedDescription, invalid.replayUnavailable)
            }
        }
    }

    func testCopyRemainsAvailableAfterStopWithoutAddingRows() throws {
        let store = FlowStore()
        let source = flow()
        store.begin("curl")
        store.apply([.event(.init(sessionID: "curl", type: .request, flowID: source.id,
                                  method: source.method, url: source.url, request: source.request))], from: "curl")
        store.selectedID = source.id
        store.end()
        let selected = try XCTUnwrap(store.selected)
        XCTAssertTrue(selected.interrupted)
        XCTAssertEqual(try CurlCommand(selected).text, try CurlCommand(source).text)
        XCTAssertEqual(store.order, [source.id])
        XCTAssertEqual(store.selectedID, source.id)
    }

    private struct Received: Decodable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: String

        func header(_ name: String) -> String? {
            headers.first { $0.key.lowercased() == name.lowercased() }?.value
        }
    }

    private func withOrigin(_ test: (String, URL, URL) throws -> Void) throws {
        let directory = try makeTemporaryDirectory()
        let log = directory.appendingPathComponent("requests.jsonl")
        try Data().write(to: log)
        try test(try PythonOrigin.start("curl_origin.py", [log.path], in: self), log, directory)
    }

    private func run(_ command: String, directory: URL, environment: [String: String] = [:]) throws -> String {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Write a script so the maximum retained body doesn't consume exec's argv limit.
        let script = directory.appendingPathComponent("request.zsh")
        try (command + " --silent --show-error --max-time 5 --write-out '\n%{http_code}'\n")
            .write(to: script, atomically: true, encoding: .utf8)
        shell.arguments = ["-f", script.path]
        shell.currentDirectoryURL = directory
        shell.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "CURL_HOME": directory.path,
                             "LC_ALL": "en_US.UTF-8"]
        shell.environment?.merge(environment) { _, value in value }
        let output = Pipe()
        shell.standardOutput = output
        try shell.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
        return String(decoding: data, as: UTF8.self)
    }

    private func received(_ log: URL) throws -> [Received] {
        try Data(contentsOf: log).split(separator: 10).map { try JSONDecoder().decode(Received.self, from: Data($0)) }
    }

    func testStoredWireBytesAtTheCurlLimitReachParcelUnchanged() throws {
        try withOrigin { base, log, directory in
            let spool = try SpoolFixture(self).spool()
            defer { spool.discardNow() }
            let body = Data(repeating: 0xb2, count: ReplayInput.curlLimit - 3) + Data([0, 13, 10])
            var source = flow()
            source.url = base + "/stored?marker=slice5-host-curl-limit"
            source.request.headers?.append(Header("Content-Encoding", "x-parcel"))
            source.request.headers?.append(Header("Content-Length", "2"))
            source.request.body = .init(kind: .unavailable)
            source.request.stored = .init(bytes: body.count, complete: true, encoding: "x-parcel")
            try spool.write(source.id + ".request", contents: body)
            let input = try ReplayInput(source, hasSpool: true)
            let command = try CurlCommand(input, from: spool)
            XCTAssertTrue(try received(log).isEmpty)
            XCTAssertTrue(try run(command.text, directory: directory).hasSuffix("\n200"))
            let requests = try received(log)
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.header("Content-Encoding"), "x-parcel")
            XCTAssertEqual(request.header("Content-Length"), String(body.count))
            XCTAssertEqual(request.header("Accept-Encoding"), "identity")
            XCTAssertEqual(Data(base64Encoded: request.body), body)
        }
    }

    func testClipboardFailureIsReportedWithoutRetryingOrChangingTheCommand() throws {
        let command = try CurlCommand(flow())
        var attempts: [String] = []
        XCTAssertThrowsError(try command.copy { text in
            attempts.append(text)
            return false
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("clipboard"))
            XCTAssertTrue(error.localizedDescription.contains("Try Copy as cURL again"))
        }
        XCTAssertEqual(attempts, [command.text])
        XCTAssertNoThrow(try command.copy { text in
            XCTAssertEqual(text, command.text)
            return true
        })
    }

    func testEmptyUploadsRebuildZeroLengthFraming() throws {
        try withOrigin { base, log, directory in
            for (method, framing) in [("POST", nil), ("PUT", nil), ("PATCH", nil),
                                      ("POST", "Content-Length"), ("PUT", "Content-Length"),
                                      ("DELETE", "Content-Length"), ("DELETE", "Transfer-Encoding"),
                                      ("GET", "Content-Length"), ("HEAD", "Content-Length")] {
                var source = flow(body: "")
                source.method = method
                source.url = base + "/requires-length"
                source.request.headers = framing.map { [Header($0, $0 == "Content-Length" ? "0" : "chunked")] } ?? []
                let result = try run(CurlCommand(source).text, directory: directory)
                XCTAssertTrue(result.hasSuffix("\n200"), "\(method) \(framing ?? "no captured framing")")
                let request = try XCTUnwrap(received(log).last)
                XCTAssertEqual(request.method, method)
                XCTAssertEqual(request.header("Content-Length"), "0")
                XCTAssertNil(request.header("Transfer-Encoding"))
                XCTAssertNil(request.header("Content-Type"))
                XCTAssertEqual(request.body, "")
            }
            XCTAssertEqual(try received(log).count, 9)
        }
    }

    func testNumericAuthoritiesCannotBeRewrittenPastProxyExclusions() throws {
        try withOrigin { base, originLog, directory in
            try withOrigin { proxy, proxyLog, _ in
                var source = flow(body: "")
                source.method = "GET"
                source.request.headers = [Header("Authorization", "Bearer dummy"), Header("Cookie", "session=dummy")]
                for host in ["127.1", "127.0.1", "2130706433", "0177.0.0.1", "0x7f000001", "0x7f.0.0.1", "127.000.0.1"] {
                    source.url = base.replacingOccurrences(of: "127.0.0.1", with: host) + "/echo"
                    XCTAssertTrue(source.replayUnavailable?.contains("canonical dotted-decimal") == true, host)
                    XCTAssertThrowsError(try CurlCommand(source)) { error in
                        XCTAssertEqual(error.localizedDescription, source.replayUnavailable)
                    }
                }
                XCTAssertTrue(try received(originLog).isEmpty)
                XCTAssertTrue(try received(proxyLog).isEmpty)
                source.url = base + "/echo"
                let command = try CurlCommand(source).text
                // Prove the proxy fixture is active, then prove the exact canonical
                // exclusion takes the command directly to the original authority.
                _ = try run(command, directory: directory, environment: ["http_proxy": proxy])
                XCTAssertEqual(try received(proxyLog).count, 1)
                XCTAssertTrue(try received(originLog).isEmpty)
                _ = try run(command, directory: directory,
                            environment: ["http_proxy": proxy, "no_proxy": "127.0.0.1"])
                XCTAssertEqual(try received(proxyLog).count, 1)
                let direct = try XCTUnwrap(received(originLog).first)
                XCTAssertEqual(direct.header("Host"), String(base.dropFirst("http://".count)))
                XCTAssertEqual(direct.header("Authorization"), "Bearer dummy")
                XCTAssertEqual(direct.header("Cookie"), "session=dummy")
                for host in ["localhost", "example.test", "[::1]", "192.168.0.1"] {
                    source.url = "http://\(host)/echo"
                    XCTAssertNoThrow(try CurlCommand(source), host)
                }
            }
        }
    }

    func testCopiedParcelCommandReproducesOriginalRequestAnd422() throws {
        try withOrigin { base, log, directory in
            var source = flow()
            source.url = base + "/v1/orders?escape=%2F&quote='&literal=$(touch%20injected)&glob=%5B1-2%5D"
            let command = try CurlCommand(source).text
            XCTAssertEqual(try received(log).count, 0, "Generating a command must send no traffic")
            let originalSent = expectation(description: "Original Parcel request")
            ReplayTransport { _, status, error, _ in
                XCTAssertEqual(status, 422)
                XCTAssertNil(error)
                originalSent.fulfill()
            }.send(try ReplayDraft(source).prepared())
            wait(for: [originalSent], timeout: 5)
            let original = try XCTUnwrap(received(log).first)
            let result = try run(command, directory: directory)
            XCTAssertEqual(result, "{\"error\":\"quantity must be positive\"}\n422")
            let requests = try received(log)
            XCTAssertEqual(requests.count, 2)
            let request = try XCTUnwrap(requests.last)
            XCTAssertEqual(request.method, original.method)
            XCTAssertEqual(request.path, original.path)
            XCTAssertEqual(request.body, original.body)
            XCTAssertEqual(request.method, source.method)
            XCTAssertEqual(request.path, String(try XCTUnwrap(source.url).dropFirst(base.count)))
            XCTAssertEqual(Data(base64Encoded: request.body), Data(try XCTUnwrap(source.request.body?.text).utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("injected").path))
        }
    }

    func testShellSyntaxHeadersAndBodyBytesStayLiteral() throws {
        try withOrigin { base, log, directory in
            // If curlrc were loaded, it would redirect, add a header and send a second URL.
            try "location\nheader = \"X-Curlrc: injected\"\nurl = \"\(base)/extra\"\n"
                .write(to: directory.appendingPathComponent(".curlrc"), atomically: true, encoding: .utf8)
            let body = "@/etc/passwd\n--url http://extra.invalid/ ' \" $HOME $(touch injected) `touch injected` \\ %s\r\n\0é🙂\n\n"
            let hostile = "' \" $(touch injected) `touch injected` $HOME; --url http://extra.invalid/"
            var source = flow(body: body)
            source.url = base + "/a/../echo?escape=%2f&range=%5B1-3%5D&set=%7Ba,b%7D"
            source.request.headers! += [Header("Authorization", "Bearer " + hostile), Header("Cookie", "session=" + hostile),
                                        Header("X-Latin", "caf\u{e9}\tvalue"), Header("X-Empty", ""),
                                        Header("Host", "wrong.invalid"), Header("Content-Length", "9999"),
                                        Header("Connection", "X-Hop"), Header("X-Hop", "discard")]
            XCTAssertTrue(try run(CurlCommand(source).text, directory: directory).hasSuffix("\n200"))
            let requests = try received(log)
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.path, "/a/../echo?escape=%2f&range=%5B1-3%5D&set=%7Ba,b%7D")
            XCTAssertEqual(Data(base64Encoded: request.body), Data(body.utf8))
            XCTAssertEqual(request.header("Authorization"), "Bearer " + hostile)
            XCTAssertEqual(request.header("Cookie"), "session=" + hostile)
            XCTAssertEqual(request.header("X-Latin"), "café\tvalue")
            XCTAssertEqual(request.header("X-Empty"), "")
            XCTAssertEqual(request.header("Content-Length"), String(body.utf8.count))
            XCTAssertEqual(request.header("Host"), String(base.dropFirst("http://".count)))
            XCTAssertEqual(request.header("Accept-Encoding"), "identity")
            for name in ["X-Hop", "Connection", "X-Curlrc", "Accept", "User-Agent"] { XCTAssertNil(request.header(name), name) }
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("injected").path))
        }
    }

    func testMethodsEmptyBodiesAndNoImplicitContentTypeOrRedirects() throws {
        try withOrigin { base, log, directory in
            for method in ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "M-SEARCH", "-X"] {
                var source = flow(body: "")
                source.method = method
                source.url = base + "/echo"
                source.request.headers = []
                XCTAssertTrue(try run(CurlCommand(source).text, directory: directory).hasSuffix("\n200"), method)
                let request = try XCTUnwrap(received(log).last)
                XCTAssertEqual(request.method, method)
                XCTAssertEqual(request.body, "")
                XCTAssertNil(request.header("Content-Type"))
            }
            var source = flow(body: String(repeating: "'", count: BodyPreview.limit))
            source.method = "PATCH"
            source.request.headers = []
            source.url = base + "/echo"
            _ = try run(CurlCommand(source).text, directory: directory)
            let request = try XCTUnwrap(received(log).last)
            XCTAssertEqual(Data(base64Encoded: request.body), Data(source.request.body!.text!.utf8))
            XCTAssertNil(request.header("Content-Type"))
            source = flow(body: "")
            source.url = base + "/redirect"
            XCTAssertTrue(try run(CurlCommand(source).text, directory: directory).hasSuffix("\n302"))
            XCTAssertEqual(try received(log).count, 11)
        }
    }
}
