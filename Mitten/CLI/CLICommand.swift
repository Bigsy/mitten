import Foundation

extension CLIClient {
    /// A parsed command line: the request it makes and what the client does with the replies.
    struct Command {
        enum Action {
            /// Print one reply as it arrives.
            case read
            /// Explain one reply, with setup advice for a client plan.
            case doctor(CLIClientPlan?)
            case clientCheck
            case clientSetup(CLIClientPlan)
            case clientRun(CLIClientRun)
            case capture(CaptureAction)
            case run(RunAction)
            case offer
            case wait(seconds: Int)
            case watch(seconds: Int)
        }

        let request: CLIRequest
        let action: Action
        let grantPath: String?

        init?(_ arguments: [String]) {
            guard let line = Line(arguments) else { return nil }
            let parsed: Parsed?
            if let child = line.child {
                parsed = Self.clientRun(line, child: child)
            } else {
                switch line.positionals.first {
                case "client": parsed = Self.client(line)
                case "doctor": parsed = Self.doctor(line, ids: Array(line.positionals.dropFirst()), allowed: [.grant, .json])
                case "capture": parsed = Self.capture(line)
                case "status": parsed = Self.status(line)
                case "flows": parsed = Self.flows(line)
                case "runs": parsed = Self.runs(line)
                default: parsed = nil
                }
            }
            guard let parsed else { return nil }
            request = parsed.request
            action = parsed.action
            grantPath = line.options[.grant]
        }

        var isDoctor: Bool {
            if case .doctor = action { true } else { false }
        }

        private typealias Parsed = (request: CLIRequest, action: Action)

        private enum Option: String {
            case setup = "--setup"
            case observe = "--observe"
            case ca = "--ca"
            case runtime = "--runtime"
            case runtimeVersion = "--runtime-version"
            case project = "--project"
            case origin = "--origin"
            case flow = "--flow"
            case grant = "--grant"
            case json = "--json"
            case jsonl = "--jsonl"
            case status = "--status"
            case method = "--method"
            case state = "--state"
            case flag = "--flag"
            case limit = "--limit"
            case field = "--field"
            case from = "--from"
            case timeout = "--timeout"
            case run = "--run"

            var takesValue: Bool {
                switch self {
                case .json, .jsonl, .setup, .observe: false
                default: true
                }
            }
        }

        /// The words and options of a command line, before they mean anything.
        private struct Line {
            var positionals: [String] = []
            var options: [Option: String] = [:]
            /// The client command after `--`, which keeps its own options.
            var child: [String]?

            init?(_ arguments: [String]) {
                var remaining = arguments[...]
                while let argument = remaining.popFirst() {
                    if argument == "--" {
                        child = Array(remaining)
                        return
                    }
                    guard argument.hasPrefix("-") else {
                        positionals.append(argument)
                        continue
                    }
                    guard let option = Option(rawValue: argument), options[option] == nil else { return nil }
                    if option.takesValue {
                        guard let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("-") else { return nil }
                        options[option] = value
                    } else {
                        options[option] = ""
                    }
                }
            }

            func allows(_ allowed: Set<Option>) -> Bool { Set(options.keys).isSubset(of: allowed) }
        }

        private static func client(_ line: Line) -> Parsed? {
            let options = line.options
            switch line.positionals {
            case ["client", "check"]:
                guard line.allows([.grant, .json, .run]), let id = parseUUID(options[.run]) else { return nil }
                return (CLIRequest(action: "clientCheck", runID: id.uuidString), .clientCheck)
            case ["client", "plan"]:
                let allowed: Set<Option> = [.runtime, .origin, .runtimeVersion, .project, .flow, .grant, .json, .setup]
                guard line.allows(allowed),
                      let plan = CLIClientPlan(runtime: options[.runtime], origin: options[.origin],
                                               version: options[.runtimeVersion], project: options[.project]) else { return nil }
                guard options[.setup] != nil else {
                    return doctor(line, ids: options[.flow].map { [$0] } ?? [], allowed: allowed, plan: plan)
                }
                guard options[.flow] == nil, !plan.origin.isIP else { return nil }
                return (setupRequest(plan), .clientSetup(plan))
            default:
                return nil
            }
        }

        private static func clientRun(_ line: Line, child: [String]) -> Parsed? {
            let options = line.options
            guard line.positionals == ["client", "run"],
                  line.allows([.runtime, .origin, .ca, .timeout, .grant, .json, .observe]),
                  let plan = CLIClientPlan(runtime: options[.runtime], origin: options[.origin], version: nil),
                  !plan.origin.isIP, let ca = options[.ca],
                  let seconds = Self.seconds(options[.timeout] ?? "30"),
                  let run = CLIClientRun(plan: plan, ca: ca, timeout: seconds, command: child,
                                         observe: options[.observe] != nil) else { return nil }
            return (setupRequest(plan), .clientRun(run))
        }

        private static func setupRequest(_ plan: CLIClientPlan) -> CLIRequest {
            CLIRequest(action: "clientSetupPlan", setupOrigin: plan.origin.url, setupRuntime: plan.runtime.rawValue)
        }

        private static func doctor(_ line: Line, ids: [String], allowed: Set<Option>, plan: CLIClientPlan? = nil) -> Parsed? {
            guard ids.count <= 1, ids.allSatisfy(validID), line.allows(allowed) else { return nil }
            return (CLIRequest(action: ids.isEmpty ? "status" : "show", ids: ids), .doctor(plan))
        }

        private static func status(_ line: Line) -> Parsed? {
            guard line.positionals.count == 1, line.allows([.grant, .json]) else { return nil }
            return (CLIRequest(action: "status"), .read)
        }

        private static func capture(_ line: Line) -> Parsed? {
            guard line.positionals.count == 2, line.allows([.grant, .json]) else { return nil }
            let verb = line.positionals[1]
            if verb == "status" { return (CLIRequest(action: "status"), .read) }
            guard let action = CaptureAction(rawValue: verb) else { return nil }
            return (CLIRequest(action: action.requestName), .capture(action))
        }

        private static func runs(_ line: Line) -> Parsed? {
            guard line.positionals.count >= 2 else { return nil }
            let ids = line.positionals.dropFirst(2)
            let action: RunAction
            switch line.positionals[1] {
            case "begin":
                guard ids.isEmpty, line.allows([.grant, .json, .timeout]),
                      let seconds = Self.seconds(line.options[.timeout]) else { return nil }
                return (CLIRequest(action: RunAction.begin.rawValue, timeoutSeconds: seconds), .run(.begin))
            case "end": action = .end
            case "cancel": action = .cancel
            default: return nil
            }
            guard ids.count == 1, let id = ids.first, line.allows([.grant, .json]), parseUUID(id) != nil else { return nil }
            return (CLIRequest(action: action.rawValue, runID: id), .run(action))
        }

        private static func flows(_ line: Line) -> Parsed? {
            guard line.positionals.count >= 2 else { return nil }
            let verb = line.positionals[1]
            let ids = Array(line.positionals.dropFirst(2))
            let options = line.options
            if verb == "list", let id = options[.run] {
                guard ids.isEmpty, line.allows([.grant, .json, .run]), parseUUID(id) != nil else { return nil }
                return (CLIRequest(action: RunAction.list.rawValue, runID: id), .run(.list))
            }

            let allowed: Set<Option>
            switch verb {
            case "list":
                guard ids.isEmpty else { return nil }
                allowed = [.grant, .json, .status, .method, .state, .flag, .limit]
            case "show":
                guard ids.count == 1 else { return nil }
                allowed = [.grant, .json]
            case "explain", "offer":
                guard ids.count == 1, parseUUID(ids[0]) != nil else { return nil }
                allowed = [.grant, .json]
            case "wait":
                guard ids.count == 1 else { return nil }
                allowed = [.grant, .json, .timeout]
            case "body":
                guard ids.count == 1, options[.field] == "error" else { return nil }
                allowed = [.grant, .json, .field]
            case "diff":
                guard ids.count == 2 else { return nil }
                allowed = [.grant, .json]
            case "watch":
                guard ids.isEmpty, options[.from] == nil || options[.from] == "now" else { return nil }
                allowed = [.grant, .jsonl, .status, .method, .flag, .from, .timeout]
            default:
                return nil
            }
            guard line.allows(allowed), ids.allSatisfy(validID) else { return nil }

            let status = options[.status]
            let method = options[.method]
            let state = options[.state]
            let flag = options[.flag]
            if let status, !validStatus(status) { return nil }
            if let method, !CLIRow.filterMethods.contains(method) { return nil }
            if let state, !CLIRow.listStates.contains(state) { return nil }
            if let flag, !CLIRow.filterFlags.contains(flag) { return nil }
            var limit = 20
            if let raw = options[.limit] {
                guard let value = integer(raw, in: 1...100) else { return nil }
                limit = value
            }

            let action: Action
            switch verb {
            case "wait", "watch":
                guard let seconds = Self.seconds(options[.timeout]) else { return nil }
                action = verb == "wait" ? .wait(seconds: seconds) : .watch(seconds: seconds)
            case "offer": action = .offer
            default: action = .read
            }
            let wireAction = switch verb {
            case "explain": "flowExplain"
            case "wait": "show"
            case "list" where flag != nil: CLIRequest.FilterAction.flagList.rawValue
            case "watch" where flag != nil: CLIRequest.FilterAction.flagWatch.rawValue
            case "list" where method != nil || state != nil: CLIRequest.FilterAction.list.rawValue
            case "watch" where method != nil: CLIRequest.FilterAction.watch.rawValue
            default: verb
            }
            return (CLIRequest(action: wireAction, ids: ids, status: status, method: method, state: state, flag: flag,
                               limit: limit, field: options[.field]), action)
        }

        private static func validStatus(_ status: String) -> Bool {
            status.utf8.count == 3 && (integer(status, in: 100...599) != nil ||
                (status.hasSuffix("xx") && integer(String(status.prefix(1)), in: 1...5) != nil))
        }

        private static func seconds(_ raw: String?) -> Int? {
            guard let raw else { return nil }
            return integer(raw.hasSuffix("s") ? String(raw.dropLast()) : raw, in: 1...60)
        }

        private static func integer(_ value: String, in range: ClosedRange<Int>) -> Int? {
            guard value.utf8.allSatisfy({ (48...57).contains($0) }), let number = Int(value),
                  range.contains(number) else { return nil }
            return number
        }
    }

    enum CaptureAction: String {
        case start, pause, resume, stop

        var requestName: String {
            switch self {
            case .start: "captureStart"
            case .pause: "capturePause"
            case .resume: "captureResume"
            case .stop: "captureStop"
            }
        }

        var confirmedState: String {
            switch self {
            case .start, .resume: "live"
            case .pause: "paused"
            case .stop: "stopped"
            }
        }

        func canBePending(in state: String) -> Bool {
            switch self {
            case .start: state == "starting"
            case .pause, .resume: state == "live" || state == "paused"
            case .stop: state == "stopping"
            }
        }
    }

    enum RunAction: String {
        case begin = "runBegin"
        case end = "runEnd"
        case cancel = "runCancel"
        case list = "runList"
    }
}
