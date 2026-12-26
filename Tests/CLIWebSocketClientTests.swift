import Foundation
import XCTest
@testable import Mitten

final class CLIWebSocketClientTests: XCTestCase {
    private let alias = "D2C5B42D-9DF6-4DA1-93F4-9387E70C4E74"

    func testRoutesCommandsAndCanonicalizesGrantAliases() {
        let cases: [([String], CLIWebSocketRequest)] = [
            (["list", "--limit", "100", "--after", "0"], .init(action: .list, after: 0, limit: 100)),
            (["show", alias.lowercased()], .init(action: .show, id: alias)),
            (["messages", alias, "--after", "7", "--limit", "2", "--direction", "sent"],
             .init(action: .messages, id: alias, after: 7, limit: 2, direction: .sent)),
            (["search", alias, "--text", "hello", "--direction", "received"],
             .init(action: .search, id: alias, direction: .received, text: "hello")),
            (["watch", alias, "--direction", "sent", "--timeout", "60s"],
             .init(action: .watch, id: alias, direction: .sent)),
            (["send", alias, "--text", ""], .init(action: .send, id: alias, direction: .sent, text: "")),
            (["send", alias, "--base64", "AP8=", "--direction", "received"],
             .init(action: .send, id: alias, direction: .received, base64: "AP8=")),
            (["replay", alias, "--message", "9"], .init(action: .replay, id: alias, message: 9)),
            (["break", alias, "--direction", "received"], .init(action: .arm, id: alias, direction: .received)),
            (["cancel", alias], .init(action: .cancel, id: alias)),
            (["resume", alias, "--message", "8", "--text=--json"],
             .init(action: .resume, id: alias, text: "--json", message: 8)),
            (["resume", alias, "--message", "8"], .init(action: .resume, id: alias, message: 8)),
            (["drop", alias, "--message", "8"], .init(action: .drop, id: alias, message: 8)),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (arguments, expected) in cases {
            var calls = 0
            let result = invoke(["--grant=/chosen grant", "ws"] + arguments + ["--json"], readGrant: { path in
                XCTAssertEqual(path, "/chosen grant")
                return "grant token"
            }) { request, grant in
                calls += 1
                XCTAssertEqual(grant, "grant token")
                XCTAssertEqual(try encoder.encode(request), try encoder.encode(expected))
                return .init(error: "denied")
            }
            XCTAssertEqual(calls, 1, "\(arguments)")
            XCTAssertEqual(result.code, 5, "\(arguments)")
            XCTAssertTrue(result.output.isEmpty)
        }
    }

    func testMalformedCommandsNeverOpenGrant() {
        let malformed = [
            ["list", alias], ["list", "--limit", "101"], ["list", "--after", "-1"], ["list", "--after", ""],
            ["show"], ["show", "raw-flow-id"], ["show", alias, "--after", "1"], ["messages", alias, "--direction", "both"],
            ["search", alias], ["search", alias, "--text", ""], ["search", alias, "--base64", "AA=="],
            ["watch", alias, "--timeout", "0"], ["watch", alias, "--timeout", "61s"],
            ["watch", alias, "--json", "--jsonl"], ["watch", alias, "--limit", "1"],
            ["send", alias], ["send", alias, "--base64", "AP8"], ["send", alias, "--text", "--json"],
            ["send", alias, "--base64", "AP8=", "--text", "x"], ["send", alias, "--text", String(repeating: "●", count: 6000)],
            ["replay", alias, "--message", "0"], ["replay", alias, "--message", "1", "--direction", "sent"],
            ["break", alias], ["break", alias, "--direction", "sent", "--direction", "received"],
            ["cancel", alias, "--message", "1"], ["resume", alias, "--base64", "AP8="], ["drop", alias, "--message", "1.5"],
        ]
        for arguments in malformed {
            let result = invoke(["ws"] + arguments, readGrant: { _ in XCTFail("Read a grant for invalid arguments"); return "" }) { _, _ in
                XCTFail("Called the transport for invalid arguments")
                return .init(error: "denied")
            }
            XCTAssertEqual(result.code, 2, "\(arguments.prefix(2))")
            XCTAssertTrue(result.output.isEmpty)
        }
    }

    func testSavedReadEmitsOneSafeJSONRecord() throws {
        let reason = "parcel\u{001B}[31m\u{202E}\u{2028}"
        let savedScope = CLIWebSocketScope(host: "api.example.test", saved: true, permissions: .init(payloads: true), expiresIn: 120)
        let result = invoke(["ws", "show", alias]) { _, _ in
            .init(scope: savedScope, connections: [self.connection(state: "closed", reason: reason)])
        }
        XCTAssertEqual(result.code, 0)
        XCTAssertTrue(result.diagnostic.isEmpty)
        XCTAssertTrue(result.output.contains("\\u202E"))
        XCTAssertTrue(result.output.contains("\\u2028"))
        XCTAssertFalse(result.output.contains("\u{001B}"))
        XCTAssertFalse(result.output.contains("\u{202E}"))
        XCTAssertEqual(try JSONDecoder().decode(CLIWebSocketReply.self, from: Data(result.output.utf8)).connections.first?.reason, reason)
    }

    func testWatchStartsAtReadinessDrainsPagesAndEmitsClose() throws {
        let replies = [page(cursor: 10), page(cursor: 11, state: "closed", messages: [message(11)], more: true),
                       page(cursor: 12, state: "closed", messages: [message(12)])]
        var cursors: [Int?] = []
        var instant = ContinuousClock.now
        var sleeps: [Duration] = []
        let result = invoke(["ws", "watch", alias, "--jsonl", "--direction", "received"], now: { instant }, sleep: { delay in
            sleeps.append(delay)
            instant += delay
        }) { request, _ in
            XCTAssertEqual(request.action, .watch)
            XCTAssertEqual(request.direction, .received)
            let index = cursors.count
            cursors.append(request.after)
            return replies.indices.contains(index) ? replies[index] : .init(error: "denied")
        }
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(cursors, [nil, 10, 11])
        XCTAssertEqual(sleeps, [.milliseconds(250)])
        let observations = try result.output.split(separator: "\n").map {
            try JSONDecoder().decode(CLIWebSocketReply.self, from: Data($0.utf8))
        }
        XCTAssertEqual(observations.flatMap(\.messages).map(\.sequence), [11, 12])
        XCTAssertEqual(observations.last?.connections.first?.state, "closed")
    }

    func testWatchEmitsHeldStateEvenWithoutNewMessageSequence() throws {
        var holding = connection()
        holding.breakpoint = "held"
        holding.held = message(11)
        holding.expires = 75
        let replies = [page(cursor: 10), .init(scope: liveScope, connections: [holding], cursor: 10),
                       page(cursor: 11, state: "closed", messages: [message(11)])]
        var instant = ContinuousClock.now
        var calls = 0
        let result = invoke(["ws", "watch", alias, "--json"], now: { instant }, sleep: { instant += $0 }) { _, _ in
            defer { calls += 1 }
            return replies.indices.contains(calls) ? replies[calls] : .init(error: "denied")
        }
        XCTAssertEqual(result.code, 0)
        let observations = try JSONDecoder().decode([CLIWebSocketReply].self, from: Data(result.output.utf8))
        XCTAssertEqual(observations.count, 3)
        XCTAssertEqual(observations[1].connections.first?.held?.sequence, 11)
    }

    func testWatchStopsOnGapOrRevocationAndKeepsJSONValid() throws {
        for (answer, code, observations) in [(page(cursor: 15, messages: [message(15)], gap: true), 8, 2),
                                              (.init(error: "expired"), 5, 1),
                                              (.init(error: "PRIVATE\u{001B}"), 7, 1)] {
            var instant = ContinuousClock.now
            var calls = 0
            let result = invoke(["ws", "watch", alias], now: { instant }, sleep: { instant += $0 }) { _, _ in
                calls += 1
                return calls == 1 ? self.page(cursor: 10) : answer
            }
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(result.code, Int32(code))
            XCTAssertFalse(result.diagnostic.contains("PRIVATE"))
            XCTAssertEqual(try JSONDecoder().decode([CLIWebSocketReply].self, from: Data(result.output.utf8)).count, observations)
        }
    }

    func testWatchCoversTheFinalPollAndDefaultsToThirtySeconds() {
        for (option, timeout) in [(["--timeout", "1s"], 1), ([], 30)] {
            let start = ContinuousClock.now
            var instant = start
            var polls: [Duration] = []
            let result = invoke(["ws", "watch", alias] + option, now: { instant }, sleep: { instant += $0 }) { _, _ in
                polls.append(start.duration(to: instant))
                return polls.count <= timeout * 4 + 1 ? self.page(cursor: 10) : .init(error: "denied")
            }
            XCTAssertEqual(result.code, 0)
            XCTAssertEqual(polls.count, timeout * 4 + 1)
            XCTAssertEqual(polls.last, .seconds(timeout))
        }
    }

    func testSlowReadinessWriteStillGetsTheFullWatchInterval() {
        let start = ContinuousClock.now
        var instant = start
        var polls: [Duration] = []
        let result = invoke(["ws", "watch", alias, "--timeout", "1", "--jsonl"],
                            now: { instant }, sleep: { instant += $0 }, onWrite: { instant += .seconds(2) }) { _, _ in
            polls.append(start.duration(to: instant))
            return self.page(cursor: 0)
        }
        XCTAssertEqual(result.code, 0)
        XCTAssertEqual(polls.count, 5)
        XCTAssertEqual(polls.last, .seconds(3))
    }

    func testDelayedWebSocketObservationDoesNotCatchUpAfterTimeout() throws {
        for blockedWrite in [false, true] {
            var instant = ContinuousClock.now
            var calls = 0
            let result = invoke(["ws", "watch", alias, "--timeout", "1"],
                                now: { instant }, sleep: { instant += $0 }, onWrite: {
                if blockedWrite && calls == 2 { instant += .seconds(2) }
            }) { _, _ in
                calls += 1
                if calls == 1 { return self.page(cursor: 0) }
                if !blockedWrite { instant += .seconds(2) }
                return self.page(cursor: 1, messages: [self.message(1)], more: blockedWrite)
            }
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(result.code, 8)
            XCTAssertTrue(result.diagnostic.contains("partial"))
            let pages = try JSONDecoder().decode([CLIWebSocketReply].self, from: Data(result.output.utf8))
            XCTAssertEqual(pages.map(\.cursor), [0, 1])
        }
    }

    func testMutationTransportFailureIsUnconfirmedWithoutRetry() {
        var calls = 0
        let result = invoke(["ws", "send", alias, "--text", "PRIVATE"]) { _, _ in
            calls += 1
            throw CLITransport.Failure.timedOut
        }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(result.code, 4)
        XCTAssertTrue(result.diagnostic.contains("could not be confirmed"))
        XCTAssertFalse(result.diagnostic.contains("PRIVATE"))
        XCTAssertTrue(result.output.isEmpty)
    }

    private var liveScope: CLIWebSocketScope {
        .init(host: "api.example.test", saved: false, permissions: .init(payloads: true, send: true, breakpoints: true), expiresIn: 120)
    }

    private func connection(state: String = "open", reason: String? = nil) -> CLIWebSocketConnection {
        .init(id: alias, state: state, opened: 42, secure: true, retained: 4,
              closed: state == "closed" ? 44 : nil, code: state == "closed" ? 1000 : nil, reason: reason)
    }

    private func message(_ sequence: Int) -> CLIWebSocketMessage {
        .init(sequence: sequence, timestamp: 43, direction: .received, kind: "text", byteCount: 4, truncated: false, text: "ping")
    }

    private func page(cursor: Int, state: String = "open", messages: [CLIWebSocketMessage] = [],
                      more: Bool = false, gap: Bool = false) -> CLIWebSocketReply {
        .init(scope: liveScope, connections: [connection(state: state)], messages: messages, cursor: cursor, more: more, gap: gap)
    }

    private func invoke(_ arguments: [String], readGrant: (String) throws -> String = { _ in "grant token" },
                        now: () -> ContinuousClock.Instant = { .now }, sleep: (Duration) -> Void = { _ in },
                        onWrite: () -> Void = {},
                        call: (CLIWebSocketRequest, String) throws -> CLIWebSocketReply) ->
    (code: Int32, output: String, diagnostic: String) {
        var output = Data()
        var diagnostic = ""
        let code = CLIClient.run(arguments, grantFromEnvironment: "/env grant", readGrant: readGrant, call: { _, _, _ in
            XCTFail("A WebSocket command reached the general CLI transport")
            return .init(error: "denied")
        }, callWebSocket: call, write: { output.append($0); onWrite() }, diagnose: { diagnostic += $0 }, now: now, sleep: sleep)
        return (code, String(decoding: output, as: UTF8.self), diagnostic)
    }
}
