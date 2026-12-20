import Foundation

enum CLIWebSocketClient {
    static func isWebSocket(_ arguments: [String]) -> Bool {
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            switch argument {
            case "--grant": _ = remaining.popFirst()
            case "--json", "--jsonl": continue
            case _ where argument.hasPrefix("--grant="): continue
            default: return argument == "ws"
            }
        }
        return false
    }

    static func run(_ arguments: [String], grantFromEnvironment: String?,
                    readGrant: (String) throws -> String,
                    call: (CLIWebSocketRequest, String) throws -> CLIWebSocketReply,
                    write: (Data) throws -> Void, diagnose: (String) -> Void,
                    now: () -> ContinuousClock.Instant, sleep: (Duration) -> Void) -> Int32 {
        do {
            guard let command = Command(arguments) else {
                throw CLIClient.Failure(2, "Invalid arguments. See mitten --help.")
            }
            guard let path = command.grantPath ?? grantFromEnvironment, !path.isEmpty else {
                throw CLIClient.Failure(3, "Export a WebSocket grant in Mitten and supply its path with --grant or MITTEN_GRANT.")
            }
            let grant: String
            do { grant = try readGrant(path) }
            catch { throw CLIClient.Failure(3, "The WebSocket grant file could not be read or validated.") }

            func send(_ request: CLIWebSocketRequest) throws -> CLIWebSocketReply {
                let reply: CLIWebSocketReply
                do { reply = try call(request, grant) }
                catch CLITransport.Failure.wrongGrantKind {
                    throw CLIClient.Failure(5, "This command requires a WebSocket grant. Export one from CLI Access in Mitten.")
                }
                catch CLITransport.Failure.invalidMessage { throw protocolFailure(for: request) }
                catch CLITransport.Failure.oversized { throw protocolFailure(for: request) }
                catch {
                    if request.action.receipt != nil { throw unconfirmed(4) }
                    throw CLIClient.Failure(4, "Mitten CLI is unavailable or the WebSocket grant was revoked.")
                }
                guard reply.isValid(for: request) else { throw protocolFailure(for: request) }
                if let error = reply.error { throw serverFailure(error, for: request) }
                return reply
            }

            if let timeout = command.watchTimeout {
                try watch(command.request, seconds: timeout, jsonLines: command.jsonLines,
                          send: send, write: write, now: now, sleep: sleep)
            } else {
                try write(CLIClient.jsonLine(send(command.request)))
            }
            return 0
        } catch let failure as CLIClient.Failure {
            diagnose("mitten: \(failure.message)\n")
            return failure.code
        } catch {
            diagnose("mitten: The WebSocket CLI output could not be written.\n")
            return 8
        }
    }

    private static func watch(_ initial: CLIWebSocketRequest, seconds: Int, jsonLines: Bool,
                              send: (CLIWebSocketRequest) throws -> CLIWebSocketReply,
                              write: (Data) throws -> Void, now: () -> ContinuousClock.Instant,
                              sleep: (Duration) -> Void) throws {
        var previous = try send(initial)
        guard let start = previous.cursor, let scope = previous.scope,
              let connection = previous.connections.first, previous.messages.isEmpty, !previous.more, !previous.gap else {
            throw CLIClient.Failure.incompatible
        }
        let deadline = now() + .seconds(seconds)
        var request = initial
        request.after = start

        func emit(_ reply: CLIWebSocketReply, first: Bool = false) throws {
            let line = try CLIClient.jsonLine(reply)
            try write(jsonLines ? line : Data([first ? 0x5b : 0x2c]) + Data(line.dropLast()))
        }

        try emit(previous, first: true)
        do {
            while previous.more || previous.connections.first?.state == "open" {
                if !previous.more {
                    let delay = max(.zero, min(.milliseconds(250), now().duration(to: deadline)))
                    if delay > .zero { sleep(delay) }
                }
                let finalObservation = now() >= deadline
                let next = try send(request)
                guard let cursor = next.cursor, let after = request.after, cursor >= after,
                      !next.more || cursor > after,
                      let nextScope = next.scope, nextScope.host == scope.host, nextScope.saved == scope.saved,
                      nextScope.permissions == scope.permissions,
                      let nextConnection = next.connections.first, nextConnection.id == connection.id else {
                    throw CLIClient.Failure.incompatible
                }
                if next.gap || cursor != after || next.connections != previous.connections {
                    try emit(next)
                }
                if next.gap {
                    throw CLIClient.Failure(8, "The WebSocket transcript has a gap. Start a new watch or inspect retained messages.")
                }
                if finalObservation {
                    guard !next.more else {
                        throw CLIClient.Failure(8, "The WebSocket watch timed out before all pending pages were read.")
                    }
                    break
                }
                previous = next
                request.after = cursor
            }
        } catch let failure as CLIClient.Failure {
            if !jsonLines { try write(Data("]\n".utf8)) }
            throw failure
        }
        if !jsonLines { try write(Data("]\n".utf8)) }
    }

    private static func unconfirmed(_ code: Int32) -> CLIClient.Failure {
        CLIClient.Failure(code, "The WebSocket action could not be confirmed. Check the connection in Mitten before retrying.")
    }

    private static func protocolFailure(for request: CLIWebSocketRequest) -> CLIClient.Failure {
        request.action.receipt != nil ? unconfirmed(7) : .incompatible
    }

    private static func serverFailure(_ error: String, for request: CLIWebSocketRequest) -> CLIClient.Failure {
        switch error {
        case "denied": CLIClient.Failure(5, "The grant does not allow this WebSocket command.")
        case "expired": CLIClient.Failure(5, "The WebSocket grant expired. Export a fresh grant in Mitten.")
        case "staleSession": CLIClient.Failure(6, "The capture session changed. Export a fresh WebSocket grant in Mitten.")
        case "notFound": CLIClient.Failure(8, "The requested WebSocket evidence is unavailable.")
        case "notLive": CLIClient.Failure(8, "The WebSocket connection is no longer live.")
        case "notHeld": CLIClient.Failure(8, "The requested WebSocket message is no longer held by this grant.")
        case "notArmed": CLIClient.Failure(8, "No WebSocket breakpoint is armed for this connection.")
        case "notSent": CLIClient.Failure(8, "The WebSocket command was not sent to the engine.")
        case "busy": CLIClient.Failure(8, "The WebSocket connection already has an action in progress.")
        case "tooLarge": CLIClient.Failure(8, "The WebSocket payload exceeds the command limit.")
        case "invalidPayload": CLIClient.Failure(8, "The WebSocket payload is incompatible with the requested action.")
        case "incomplete": CLIClient.Failure(8, "The recorded payload is incomplete and cannot be used for this action.")
        case "unconfirmed": unconfirmed(8)
        case "oversized": CLIClient.Failure(8, "The WebSocket response exceeded the size limit. Try a smaller page.")
        default: protocolFailure(for: request)
        }
    }

    private struct Command {
        let request: CLIWebSocketRequest
        let grantPath: String?
        let watchTimeout: Int?
        let jsonLines: Bool

        private enum Option: String {
            case grant = "--grant", json = "--json", jsonl = "--jsonl"
            case limit = "--limit", after = "--after", direction = "--direction", timeout = "--timeout"
            case text = "--text", base64 = "--base64", message = "--message"
        }

        init?(_ arguments: [String]) {
            var positionals: [String] = []
            var options: [Option: String] = [:]
            var remaining = arguments[...]
            while let argument = remaining.popFirst() {
                guard argument.hasPrefix("-") else { positionals.append(argument); continue }
                let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let option = Option(rawValue: String(parts[0])), options[option] == nil else { return nil }
                if option == .json || option == .jsonl {
                    guard parts.count == 1 else { return nil }
                    options[option] = ""
                } else if parts.count == 2 {
                    options[option] = String(parts[1])
                } else {
                    guard let value = remaining.popFirst(), !value.hasPrefix("-") else { return nil }
                    options[option] = value
                }
            }

            guard positionals.count >= 2, positionals[0] == "ws" else { return nil }
            let selection: (CLIWebSocketRequest.Action, Set<Option>)? = switch positionals[1] {
            case "list": (.list, [.limit, .after])
            case "show": (.show, [])
            case "messages": (.messages, [.limit, .after, .direction])
            case "search": (.search, [.limit, .after, .direction, .text])
            case "watch": (.watch, [.timeout, .jsonl, .direction])
            case "send": (.send, [.direction, .text, .base64])
            case "replay": (.replay, [.message])
            case "break": (.arm, [.direction])
            case "cancel": (.cancel, [])
            case "resume": (.resume, [.message, .text, .base64])
            case "drop": (.drop, [.message])
            default: nil
            }
            guard let (action, actionOptions) = selection,
                  Set(options.keys).isSubset(of: actionOptions.union([.grant, .json])),
                  options[.grant] != "", options[.json] == nil || options[.jsonl] == nil else { return nil }

            let id: String?
            if action == .list {
                guard positionals.count == 2 else { return nil }
                id = nil
            } else {
                guard positionals.count == 3, positionals[2].utf8.count == 36,
                      let alias = UUID(uuidString: positionals[2]) else { return nil }
                id = alias.uuidString
            }

            let limit = Self.integer(options[.limit])
            let after = Self.integer(options[.after])
            let message = Self.integer(options[.message])
            let direction = options[.direction].flatMap(CLIWebSocketDirection.init(rawValue:))
            guard options[.limit] == nil || limit != nil, options[.after] == nil || after != nil,
                  options[.message] == nil || message != nil, options[.direction] == nil || direction != nil else { return nil }
            let request = CLIWebSocketRequest(action: action, id: id, after: after, limit: limit,
                                              direction: direction ?? (action == .send ? .sent : nil),
                                              text: options[.text], base64: options[.base64], message: message)
            guard request.isValid else { return nil }
            self.request = request
            grantPath = options[.grant]
            jsonLines = options[.jsonl] != nil
            if action == .watch {
                let raw = options[.timeout] ?? "30"
                let number = raw.hasSuffix("s") ? String(raw.dropLast()) : raw
                guard let seconds = Self.integer(number), (1...60).contains(seconds) else { return nil }
                watchTimeout = seconds
            } else {
                watchTimeout = nil
            }
        }

        private static func integer(_ value: String?) -> Int? {
            guard let value, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(value)
        }
    }
}
