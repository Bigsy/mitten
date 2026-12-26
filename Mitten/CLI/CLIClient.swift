import Foundation
import Synchronization

enum CLIClient {
    private static let runRowLimit = 100

    private static let usage = """
        Usage: mitten [--grant PATH] status [--json]
               mitten [--grant PATH] doctor [FLOW_ID] [--json]
               mitten [--grant PATH] client plan --runtime curl|node --origin HTTPS_ORIGIN [--runtime-version X.Y.Z] [--project DIRECTORY] [--flow ID] [--json]
               mitten [--grant PATH] client plan --setup --runtime curl|node --origin HTTPS_ORIGIN [--runtime-version X.Y.Z] [--project DIRECTORY] [--json]
               mitten [--grant PATH] client run [--observe] --runtime curl|node --origin HTTPS_ORIGIN --ca PUBLIC_CA [--timeout 1..60s] [--json] -- COMMAND ...
               mitten [--grant PATH] client check --run RUN_ID [--json]
               mitten [--grant PATH] capture status [--json]
               mitten [--grant PATH] capture start|pause|resume|stop [--json]
               mitten [--grant PATH] flows list [--status STATUS] [--method METHOD] [--state STATE] [--flag FLAG] [--limit 1..100] [--json]
               mitten [--grant PATH] flows show ID [--json]
               mitten [--grant PATH] flows explain ID [--json]
               mitten [--grant PATH] flows offer ID [--json]
               mitten [--grant PATH] flows wait ID --timeout 1..60s [--json]
               mitten [--grant PATH] flows body ID --field error [--json]
               mitten [--grant PATH] flows diff BEFORE AFTER [--json]
               mitten [--grant PATH] flows watch [--status STATUS] [--method METHOD] [--flag FLAG] [--from now] --timeout 1..60s [--jsonl]
               mitten [--grant PATH] runs begin --timeout 1..60s [--json]
               mitten [--grant PATH] runs end ID [--json]
               mitten [--grant PATH] runs cancel ID [--json]
               mitten [--grant PATH] flows list --run ID [--json]
               mitten [--grant PATH] saved status [--json]
               mitten [--grant PATH] saved flows list [--status STATUS] [--method METHOD] [--state STATE] [--limit 1..100] [--json]
               mitten [--grant PATH] saved flows show ALIAS [--json]
               mitten [--grant PATH] saved flows diff BEFORE AFTER [--json]
               mitten [--grant PATH] ws list [--limit 1..100] [--after N] [--json]
               mitten [--grant PATH] ws show ID [--json]
               mitten [--grant PATH] ws messages ID [--after N] [--limit 1..100] [--direction sent|received] [--json]
               mitten [--grant PATH] ws search ID --text QUERY [--after N] [--limit 1..100] [--direction sent|received] [--json]
               mitten [--grant PATH] ws watch ID [--timeout 1..60s] [--direction sent|received] [--json|--jsonl]
               mitten [--grant PATH] ws send ID (--text TEXT|--base64 BASE64) [--direction sent|received] [--json]
               mitten [--grant PATH] ws replay ID --message N [--json]
               mitten [--grant PATH] ws break ID --direction sent|received [--json]
               mitten [--grant PATH] ws cancel ID [--json]
               mitten [--grant PATH] ws resume ID --message N [--text TEXT|--base64 BASE64] [--json]
               mitten [--grant PATH] ws drop ID --message N [--json]

        Set MITTEN_GRANT to the absolute grant path shown in Mitten’s CLI Access
        sheet, or supply it with --grant. STATUS accepts 422 or a class such as 4xx.
        Filters match shared row metadata. Method and state names are case-sensitive.
        Use --state with flows list.
        Saved commands require a separate five-minute grant for one exact host
        in an opened native capture. Saved states accept decoded, failed,
        interrupted, opaqueEnded, opaqueClosed and opaqueError. Results contain
        recorded metadata only. Saved grants do not allow other commands.
        One case-sensitive FLAG accepts mocked, mapped or streamed; it requires a true
        recorded flag and combines with other filters. False does not prove a rule
        failed to match. Flags identify no rule or destination and expand no access.
        Flag filters require a supporting app and cannot be used with marked runs.
        Watch starts from readiness, includes later matching transitions and reports
        the previous row as removed when it leaves the filter or is evicted.
        Watch has no state filter so pending-to-completed transitions remain visible.
        flows offer leaves one shared request in Capture → Manage CLI Access…
        for the user to open within a minute. It never selects or opens a row.
        Doctor explains one status or shared flow reply without probing or changing capture.
        Client plan adds local setup advice to one doctor read. Supply an exact HTTPS
        origin with optional port and a version from the selected tool if known.
        It checks PATH without launching the client. No traffic or settings change.
        With --runtime node, --project reads version and dependency hints from
        .node-version, .nvmrc and package.json in the selected directory.
        Client plan --setup reads the loopback listener settings for one approved HTTPS
        origin and runtime. Supply a separate Client Setup grant from Mitten.
        Use a DNS hostname, such as localhost. The grant only shares these settings.
        Client run also requires your approval in a local terminal for one direct
        node SCRIPT.js ... (built-in fetch) or curl [options] HTTPS_URL command.
        Check the public CA export and listener port. Never put secrets in arguments.
        One proxy connection, 30 seconds by default. Child output is discarded.
        Check clientRun.state, exitCode, connection and cleanedUp separately.
        A connected tunnel alone cannot confirm inspection or an HTTP status.
        With separate permission in Client Setup, add --observe to mark the
        proxy connection. Use client check --run with the returned clientRun.id
        for a snapshot of the latest observed run before the grant ends.
        Only decoded includes a status. Check mocked, mapped and streamed.
        flows explain makes one read of recorded actions and app queue phases for
        an exact shared alias, with separate All Apps read-only consent in Mitten.
        Missing decisions do not mean no rule acted. Observed-empty means absent
        from the app queue at this read; unavailable supplies no queue conclusion.
        Recorded held outcomes do not establish a current pause. Evidence can be
        incomplete and does not prove delivery, engine state or future actionability.
        METHOD accepts \(CLIRow.filterMethods.sorted().joined(separator: ", ")).
        STATE accepts \(CLIRow.listStates.sorted().joined(separator: ", ")).

        Use flows wait with an ID from the current grant. It prints one JSON
        record when the flow finishes and exits 8 if the wait times out.

        Capture controls require explicit CLI Access approval in Mitten for one
        All Apps or proxy listener capture. The host limits CLI evidence. Pause suspends
        recording while routing continues. Stop ends routing and sharing.
        If an outcome is unknown, check capture status or the app before retrying.

        Marked runs require a grant with an HTTPS runOrigin in status. Wait for
        runs begin to report ready, then configure the test client for project
        routing and send the returned marker in its X-Mitten-Run header.
        Check run.state and run.reasons in the JSON. A completed command exits 0
        even for empty, partial or cancelled observations. Check the test's exit
        status separately.

        Export a separate WebSocket grant to use ws. Use an ID from ws list with
        that grant, and return the cursor as --after to continue a page. Saved
        WebSocket grants support list, show, messages and search. Live watch
        starts at readiness and follows new messages for 30 seconds by default.
        Watch outputs a JSON array, or one observation per line with --jsonl.
        For a value starting with a hyphen, use --text=VALUE, e.g. --text=-ping.
        WebSocket commands exit 0 on success, 2 for invalid arguments, 3 for a
        missing or invalid grant file, 4 for unavailable transport, 5 for denied
        or expired access, 6 for a changed session, 7 for an incompatible reply,
        or 8 for an unavailable result, transcript gap or unconfirmed action.
        """

    static func main(_ arguments: [String]) -> Int32 {
        run(arguments, grantFromEnvironment: ProcessInfo.processInfo.environment["MITTEN_GRANT"],
            readGrant: CLITransport.readGrant,
            write: { try FileHandle.standardOutput.write(contentsOf: $0) },
            diagnose: { try? FileHandle.standardError.write(contentsOf: Data($0.utf8)) })
    }

    static func run(_ arguments: [String], grantFromEnvironment: String?,
                    readGrant: (String) throws -> String,
                    write: (Data) throws -> Void, diagnose: (String) -> Void,
                    now: () -> ContinuousClock.Instant = { .now },
                    sleep: (Duration) -> Void = CLIClient.sleep) -> Int32 {
        if CLISavedClient.isSaved(arguments) {
            return CLISavedClient.run(arguments, grantFromEnvironment: grantFromEnvironment,
                                      readGrant: readGrant, write: write, diagnose: diagnose)
        }
        if CLIWebSocketClient.isWebSocket(arguments) {
            return CLIWebSocketClient.run(arguments, grantFromEnvironment: grantFromEnvironment,
                                          readGrant: readGrant, call: CLITransport.callWebSocket,
                                          write: write, diagnose: diagnose, now: now, sleep: sleep)
        }
        let command = Command(arguments)
        return run(arguments, grantFromEnvironment: grantFromEnvironment, readGrant: readGrant,
                   call: { request, grant, budget in
                       if command?.isDoctor == true {
                           return try CLITransport.call(request, grant: grant, validateReply: CLIDoctor.validateWireReply)
                       }
                       if command?.request.action == "flowExplain" {
                           return try CLITransport.call(request, grant: grant, validateReply: CLIExplain.validateWireReply)
                       }
                       return try exchange(request, grant: grant, budget: budget)
                   }, write: write, diagnose: diagnose, now: now, sleep: sleep)
    }

    static func run(_ arguments: [String], grantFromEnvironment: String?,
                    readGrant: (String) throws -> String,
                    call: (CLIRequest, String, Duration?) throws -> CLIReply,
                    callSetup: (CLIRequest, String) throws -> CLISetupReply = { try CLITransport.callSetup($0, grant: $1) },
                    callWebSocket: (CLIWebSocketRequest, String) throws -> CLIWebSocketReply = CLITransport.callWebSocket,
                    write: (Data) throws -> Void, diagnose: (String) -> Void,
                    now: () -> ContinuousClock.Instant = { .now },
                    sleep: (Duration) -> Void = CLIClient.sleep) -> Int32 {
        if CLIWebSocketClient.isWebSocket(arguments) {
            return CLIWebSocketClient.run(arguments, grantFromEnvironment: grantFromEnvironment,
                                          readGrant: readGrant, call: callWebSocket,
                                          write: write, diagnose: diagnose, now: now, sleep: sleep)
        }
        do {
            if arguments == ["--help"] || arguments == ["-h"] {
                try write(Data((usage + "\n").utf8))
                return 0
            }
            guard let command = Command(arguments) else {
                throw Failure(2, "Invalid arguments. See mitten --help.")
            }
            let (path, grant) = try loadGrant(for: command, fromEnvironment: grantFromEnvironment, read: readGrant)
            let request = command.request
            func send(_ request: CLIRequest, budget: Duration?) throws -> CLIReply {
                try reply(to: request, for: command) { try call(request, grant, budget) }
            }

            switch command.action {
            case .clientCheck:
                let setup = try setupReply(to: request) { try callSetup(request, grant) }
                guard let check = setup.check else { throw Failure.incompatible }
                try write(jsonLine(CLIClientCheckOutput(scope: setup.scope, receipt: setup.receipt, check: check)))
            case .clientSetup(let plan):
                let setup = try setupReply(to: request) { try callSetup(request, grant) }
                try write(jsonLine(plan.output(scope: setup.scope, receipt: setup.receipt)))
            case .clientRun(let run):
                let setup = try setupReply(to: request) { try callSetup(request, grant) }
                let result = try run.execute(scope: setup.scope, receipt: setup.receipt, request: request,
                                             grant: grant, grantPath: path)
                try write(jsonLine(result))
                return result.completed ? 0 : 8
            case .doctor(let plan):
                try write(jsonLine(diagnosis(send(request, budget: nil), plan: plan)))
            case .offer:
                try write(jsonLine(offerReply(to: request, send: send)))
            case .capture(let action):
                try write(jsonLine(captureReply(for: action, request: request, send: send, now: now, sleep: sleep)))
            case .run(let action):
                try write(jsonLine(runReply(for: action, request: request, send: send, now: now, sleep: sleep)))
            case .wait(let seconds):
                try write(jsonLine(waitForFlow(request, seconds: seconds, send: send, now: now, sleep: sleep)))
            case .watch(let seconds):
                try watch(request, seconds: seconds, send: send, write: write, now: now, sleep: sleep)
            case .read:
                let reply = try send(request, budget: nil)
                if request.action == "status", reply.scope?.captureControl == true, captureScope(reply) == nil {
                    throw Failure.incompatible
                }
                try write(jsonLine(reply))
            }
            return 0
        } catch let failure as Failure {
            diagnose("mitten: \(failure.message)\n")
            return failure.code
        } catch {
            diagnose("mitten: The CLI output could not be written.\n")
            return 8
        }
    }

    private static func loadGrant(for command: Command, fromEnvironment: String?,
                                  read: (String) throws -> String) throws -> (path: String, grant: String) {
        guard let path = command.grantPath ?? fromEnvironment, !path.isEmpty else {
            switch command.action {
            case .clientCheck, .clientSetup, .clientRun:
                throw Failure(3, "Share Client Setup from CLI Access in Mitten and supply the grant path with --grant or MITTEN_GRANT.")
            case .doctor:
                throw Failure(3, "Open Capture → CLI Access… in Mitten and supply the grant path with --grant or MITTEN_GRANT.")
            default:
                throw Failure(3, "Supply a grant file with --grant or MITTEN_GRANT.")
            }
        }
        do { return (path, try read(path)) }
        catch {
            throw Failure(3, command.isDoctor
                          ? "The grant file is missing or invalid. Request a fresh grant path from CLI Access in Mitten."
                          : "The grant file could not be read or validated.")
        }
    }

    private static func setupReply(to request: CLIRequest, call: () throws -> CLISetupReply) throws
        -> (scope: CLIStatus, receipt: CLISetupReceipt, check: CLIClientCheck?) {
        let reply: CLISetupReply
        do {
            reply = try call()
            try CLISetupWire.validate(reply, for: request)
        } catch is CLISetupWire.InvalidMessage {
            throw Failure.incompatible
        } catch CLITransport.Failure.invalidMessage {
            throw Failure.incompatible
        } catch CLITransport.Failure.wrongGrantKind {
            throw Failure.standardGrantRequired
        } catch {
            throw Failure(4, "Mitten CLI is unavailable or the grant was revoked.")
        }
        if reply.error == "denied", request.action == "clientCheck" {
            throw Failure(5, "Check the most recent observed run ID and its Client Setup permission in Mitten.")
        }
        if let error = reply.error { throw Failure.setupServer(error) }
        guard let scope = reply.scope, let receipt = reply.clientSetup else { throw Failure.incompatible }
        return (scope, receipt, reply.clientCheck)
    }

    /// Makes one exchange and checks that the reply fits the command before anything prints it.
    private static func reply(to request: CLIRequest, for command: Command, call: () throws -> CLIReply) throws -> CLIReply {
        let explains = request.action == "flowExplain"
        let reply: CLIReply
        do { reply = try call() }
        catch is CLIDoctor.InvalidReply { throw Failure.incompatible }
        catch is CLIExplain.InvalidReply { throw Failure.incompatible }
        catch CLITransport.Failure.invalidMessage where command.isDoctor || request.flag != nil || explains { throw Failure.incompatible }
        catch CLITransport.Failure.wrongGrantKind { throw Failure.standardGrantRequired }
        catch let failure as Failure { throw failure }
        catch {
            throw Failure(4, command.isDoctor
                          ? "Mitten CLI is unavailable or the grant was revoked. Check the issuing app is running and CLI Access is still active."
                          : "Mitten CLI is unavailable or the grant was revoked.")
        }
        guard reply.version == request.version else { throw Failure.incompatible }
        // Optional evidence must never pass through an unrelated encoder,
        // including errors and commands that poll or submit operations.
        guard reply.explanation == nil || (explains && reply.error == nil) else { throw Failure.incompatible }
        if explains {
            do { try CLIExplain.validate(reply, id: request.ids[0]) }
            catch { throw Failure.incompatible }
        }
        // An error and a receipt cannot both describe the same submission.
        guard reply.offer == nil || (request.action == "offer" && reply.error == nil) else {
            throw Failure.incompatible
        }
        if command.isDoctor {
            do { try CLIDoctor.validate(reply, id: request.ids.first) }
            catch { throw Failure.incompatible }
        }
        if let error = reply.error { throw failure(error, in: reply, to: request, for: command.action) }
        if case .run = command.action {} else if reply.run != nil { throw Failure.incompatible }
        if case .capture = command.action {} else if reply.operation != nil { throw Failure.incompatible }
        if request.filterAction != nil {
            guard reply.value == nil, reply.scope?.runOrigin == nil, reply.rows.allSatisfy(request.matches) else {
                throw Failure.incompatible
            }
        }
        if request.flag != nil { try validateFlagReply(reply, for: request) }
        return reply
    }

    /// What an error reply means to the command that received it.
    private static func failure(_ error: String, in reply: CLIReply, to request: CLIRequest,
                                for action: Command.Action) -> Failure {
        if request.action == "flowExplain" {
            switch error {
            case "denied", "expired", "staleSession", "notFound": return .server(error)
            default: return .incompatible
            }
        }
        let carriesEvidence = reply.scope != nil || !reply.rows.isEmpty || reply.cursor != nil || reply.value != nil
            || reply.truncated || reply.operation != nil || reply.run != nil
        if request.flag != nil, carriesEvidence { return .incompatible }
        switch action {
        case .doctor:
            switch error {
            case "denied":
                return Failure(5, request.ids.isEmpty
                               ? "The grant does not allow this access. Check CLI Access in Mitten."
                               : "Flow reads are unavailable for this grant type or capture state. Run mitten doctor without an ID or check CLI Access in Mitten.")
            case "notFound":
                return Failure(8, "The requested alias is unavailable or evicted. Check the current grant and use flows list for its shared aliases.")
            case "expired", "staleSession", "unsupportedVersion": return .server(error)
            default: return .incompatible
            }
        case .capture:
            return .captureServer(error)
        case .run where error == "invalidRequest":
            // A v1 app predating marked runs rejects these locally valid actions.
            return .runUnsupported
        case .offer:
            if carriesEvidence { return .incompatible }
            switch error {
            case "invalidRequest": return .offerUnsupported
            case "unsupportedVersion": return Failure(7, "The running app does not support this CLI protocol version.")
            default: return .server(error)
            }
        default:
            if request.filterAction != nil, error == "invalidRequest" {
                return request.flag == nil ? .filtersUnsupported : .flagsUnsupported
            }
            return .server(error)
        }
    }

    private static func diagnosis(_ reply: CLIReply, plan: CLIClientPlan?) throws -> CLIDoctor.Output {
        var output = CLIDoctor.explain(reply)
        guard let plan else { return output }
        guard let scope = output.scope else { throw Failure.incompatible }
        guard plan.matches(scope) else {
            throw Failure(5, "The origin is outside the shared host or marked project origin. Check CLI Access in Mitten.")
        }
        output.clientPlan = plan.output(scope: scope, row: output.rows.first)
        return output
    }

    private static func offerReply(to request: CLIRequest,
                                   send: (CLIRequest, Duration?) throws -> CLIReply) throws -> CLIReply {
        var request = request
        request.operationID = UUID().uuidString
        let reply: CLIReply
        do { reply = try send(request, nil) }
        catch let failure as Failure {
            if failure.code == 4 || failure == .incompatible { throw Failure.unknownOffer(failure.code) }
            throw failure
        }
        guard let receipt = reply.offer, parseUUID(receipt.id) == parseUUID(request.operationID),
              receipt.state == "offered", reply.rows.isEmpty, reply.cursor == nil, reply.value == nil,
              !reply.truncated, reply.run == nil, reply.operation == nil,
              let scope = reply.scope, validID(scope.session), (0...300).contains(scope.expiresIn),
              AppIdentity.domainKey(scope.host) == scope.host,
              scope.field == nil || scope.field == "error",
              scope.tlsFailure == nil || ["clientTLS", "serverTLS"].contains(scope.tlsFailure!),
              ["live", "paused", "offline"].contains(scope.state),
              ["allApps", "proxyListener", "project", "parcel"].contains(scope.mode),
              (scope.mode == "parcel") == (scope.state == "offline"),
              scope.captureControl != true || (scope.supportsCaptureControl && scope.runOrigin == nil) else {
            throw Failure.unknownOffer(7)
        }
        if let origin = scope.runOrigin {
            guard scope.mode == "project", scope.host == "127.0.0.1", scope.field == nil,
                  scope.tlsFailure == nil, scope.hostInspectionActive == nil,
                  let port = UInt16(origin.dropFirst("https://127.0.0.1:".count)), port > 0,
                  origin == "https://127.0.0.1:\(port)" else { throw Failure.unknownOffer(7) }
        }
        return reply
    }

    /// Decide whether this is the final observation before the exchange or its output can block.
    /// A late reply can describe an earlier snapshot and cannot stand in for a missed final poll.
    static func waitForWatchPoll(until deadline: ContinuousClock.Instant, interval: Duration,
                                 now: () -> ContinuousClock.Instant, sleep: (Duration) -> Void) throws -> Bool {
        let remaining = now().duration(to: deadline)
        guard remaining > .zero else {
            throw Failure(8, "Watch coverage is partial because the deadline passed before the final observation. Start a new watch.")
        }
        if interval > .zero { sleep(min(interval, remaining)) }
        return now() >= deadline
    }

    private static func watch(_ request: CLIRequest, seconds: Int,
                              send: (CLIRequest, Duration?) throws -> CLIReply, write: (Data) throws -> Void,
                              now: () -> ContinuousClock.Instant, sleep: (Duration) -> Void) throws {
        var request = request
        let ready = try send(request, nil)
        guard let cursor = ready.cursor, cursor >= 0, ready.rows.isEmpty else { throw Failure.incompatible }
        try write(jsonLine(ready))
        request.cursor = cursor
        let deadline = now() + .seconds(seconds)
        var scope = ready.scope
        while true {
            let finalObservation = try waitForWatchPoll(until: deadline, interval: .milliseconds(500), now: now, sleep: sleep)
            let reply = try send(request, nil)
            guard let next = reply.cursor, let previous = request.cursor,
                  next >= previous, reply.rows.isEmpty || next > previous else { throw Failure.incompatible }
            if request.flag != nil {
                guard next - previous <= CLIReply.journalCapacity, reply.rows.count <= next - previous,
                      let prior = scope, let current = reply.scope,
                      current.session == prior.session, current.host == prior.host, current.mode == prior.mode,
                      current.field == prior.field, current.captureControl == prior.captureControl else {
                    throw Failure.incompatible
                }
            }
            request.cursor = next
            let scopeChanged = reply.scope?.state != scope?.state || reply.scope?.tlsFailure != scope?.tlsFailure
                || reply.scope?.hostInspectionActive != scope?.hostInspectionActive
            scope = reply.scope
            if !reply.rows.isEmpty || scopeChanged { try write(jsonLine(reply)) }
            // The final record must still be written successfully, even if its
            // delivery extends past the observation window.
            if finalObservation { return }
        }
    }

    private static func waitForFlow(_ request: CLIRequest, seconds: Int,
                                    send: (CLIRequest, Duration?) throws -> CLIReply,
                                    now: () -> ContinuousClock.Instant, sleep: (Duration) -> Void) throws -> CLIReply {
        let deadline = now() + .seconds(seconds)
        var observed: (scope: CLIStatus, sequence: Int)?
        while true {
            let remaining = now().duration(to: deadline)
            guard remaining > .zero else { throw Failure.waitTimedOut }
            let received = Result { try send(request, remaining) }
            guard now() < deadline else { throw Failure.waitTimedOut }
            let reply = try received.get()
            guard let scope = flowScope(reply), reply.rows.count == 1, let row = reply.rows.first,
                  row.id == request.ids.first, row.sequence > 0 else { throw Failure.incompatible }
            if let observed {
                let prior = observed.scope
                guard scope.session == prior.session, scope.host == prior.host, scope.mode == prior.mode,
                      scope.field == prior.field, scope.captureControl == prior.captureControl,
                      row.sequence == observed.sequence else { throw Failure.server("staleSession") }
            }

            switch row.state {
            case "decoded", "failed", "opaqueClosed", "opaqueError": return reply
            case "pending", "opaque":
                observed = (scope, row.sequence)
                sleep(min(.milliseconds(200), max(.zero, now().duration(to: deadline))))
            default: throw Failure.incompatible
            }
        }
    }

    private static func flowScope(_ reply: CLIReply) -> CLIStatus? {
        guard reply.cursor == nil, reply.value == nil, !reply.truncated,
              let scope = reply.scope, scope.runOrigin == nil,
              scope.captureControl != true || scope.supportsCaptureControl,
              scope.field == nil || scope.field == "error",
              AppIdentity.domainKey(scope.host) == scope.host, validID(scope.session),
              (0...300).contains(scope.expiresIn),
              scope.tlsFailure == nil || scope.tlsFailure == "clientTLS" || scope.tlsFailure == "serverTLS" else {
            return nil
        }
        switch (scope.mode, scope.state) {
        case ("allApps", "live"), ("allApps", "paused"), ("proxyListener", "live"), ("proxyListener", "paused"),
             ("project", "live"), ("parcel", "offline"): return scope
        default: return nil
        }
    }

    /// Validate only the new action contract; keep legacy v1 command decoding unchanged.
    private static func validateFlagReply(_ reply: CLIReply, for request: CLIRequest) throws {
        var metadata = reply
        metadata.cursor = nil
        metadata.truncated = false
        guard let scope = flowScope(metadata), let cursor = reply.cursor, cursor >= 0,
              reply.offer == nil, reply.operation == nil, reply.run == nil else { throw Failure.incompatible }
        let watching = request.filterAction == .flagWatch
        guard watching ? (!reply.truncated && reply.rows.count <= CLIReply.journalCapacity) :
                (reply.rows.count <= request.limit && (!reply.truncated || reply.rows.count == request.limit)),
              watching || Set(reply.rows.map(\.id)).count == reply.rows.count else { throw Failure.incompatible }
        for row in reply.rows {
            guard validID(row.id), row.sequence > 0, CLIRow.filterMethods.contains(row.method),
                  row.method != "TLS", ["pending", "decoded", "failed"].contains(row.state) || (watching && row.state == "removed"),
                  row.state != "pending" || (scope.mode != "parcel" && row.status == nil && row.milliseconds == nil),
                  row.state != "decoded" || row.status != nil,
                  row.status.map({ (100...999).contains($0) }) ?? true,
                  row.milliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
                  row.replayOf.map({ validID($0) && $0 != row.id && scope.mode == "parcel" }) ?? true,
                  row.app.map({ label in
                      label.utf8.count <= 80 && !label.hasPrefix("PID ") && !label.contains("/") &&
                          label.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) &&
                              !CharacterSet.illegalCharacters.contains($0) &&
                              ![.format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
                  }) ?? true else { throw Failure.incompatible }
        }
    }

    private static func captureReply(for action: CaptureAction, request: CLIRequest,
                                     send: (CLIRequest, Duration?) throws -> CLIReply,
                                     now: () -> ContinuousClock.Instant, sleep: (Duration) -> Void) throws -> CLIReply {
        let id = UUID()
        var request = request
        request.operationID = id.uuidString
        let deadline = now() + .seconds(20)
        var pendingScope: CLIStatus?
        while true {
            let remaining = now().duration(to: deadline)
            guard remaining > .zero else { throw Failure.captureTimedOut }
            let received = Result { try send(request, min(.seconds(2), remaining)) }
            guard now() < deadline else { throw Failure.captureTimedOut }
            let reply: CLIReply
            do { reply = try received.get() }
            catch let failure as Failure {
                if failure == .captureTimedOut { throw failure }
                if pendingScope != nil || failure.code == 4 || failure.code == 6 || failure.code == 7
                    || failure == .captureUnconfirmed {
                    throw failure.withUnknownCaptureOutcome()
                }
                throw failure
            }

            guard let scope = captureScope(reply), let operation = reply.operation,
                  let operationID = parseUUID(operation.id),
                  operation.action == action.requestName else {
                throw Failure.incompatible.withUnknownCaptureOutcome()
            }
            guard operationID == id else { throw Failure.staleOperation.withUnknownCaptureOutcome() }
            if let previous = pendingScope {
                guard scope.session == previous.session, scope.host == previous.host, scope.field == previous.field,
                      scope.mode == previous.mode else {
                    throw Failure.staleCaptureScope.withUnknownCaptureOutcome()
                }
            }

            switch operation.state {
            case "succeeded" where scope.state == action.confirmedState:
                return reply
            case "failed":
                throw Failure(8, "Mitten reported that the capture operation failed. Check mitten capture status or the app.")
            case "pending" where action.canBePending(in: scope.state):
                pendingScope = scope
                request.action = "captureResult"
                sleep(min(.milliseconds(200), max(.zero, now().duration(to: deadline))))
            default:
                throw Failure.incompatible.withUnknownCaptureOutcome()
            }
        }
    }

    private static func captureScope(_ reply: CLIReply) -> CLIStatus? {
        guard reply.rows.isEmpty, reply.cursor == nil, reply.value == nil, !reply.truncated, reply.run == nil,
              let scope = reply.scope, scope.captureControl == true, scope.supportsCaptureControl,
              scope.runOrigin == nil, scope.field == nil || scope.field == "error",
              AppIdentity.domainKey(scope.host) == scope.host, validID(scope.session),
              (0...300).contains(scope.expiresIn),
              scope.tlsFailure == nil || scope.tlsFailure == "clientTLS" || scope.tlsFailure == "serverTLS",
              ["ready", "starting", "live", "paused", "stopping", "stopped", "failed"].contains(scope.state) else {
            return nil
        }
        return scope
    }

    private static func runReply(for action: RunAction, request: CLIRequest,
                                 send: (CLIRequest, Duration?) throws -> CLIReply,
                                 now: () -> ContinuousClock.Instant, sleep: (Duration) -> Void) throws -> CLIReply {
        guard action == .end else {
            let reply = try send(request, nil)
            _ = try validateRunReply(reply, for: action, request: request)
            return reply
        }

        let deadline = now() + .seconds(7)
        while true {
            let remaining = now().duration(to: deadline)
            guard remaining > .zero else { throw Failure.runEndTimedOut }
            let reply = try send(request, remaining)
            guard now() < deadline else { throw Failure.runEndTimedOut }
            let run = try validateRunReply(reply, for: action, request: request)
            if run.state != "draining" { return reply }
            sleep(min(.milliseconds(200), max(.zero, now().duration(to: deadline))))
        }
    }

    private static func validateRunReply(_ reply: CLIReply, for action: RunAction,
                                         request: CLIRequest) throws -> CLIRunSummary {
        guard let run = reply.run, let id = parseUUID(run.id),
              reply.cursor == nil, reply.value == nil,
              action == .list || (reply.rows.isEmpty && !reply.truncated),
              run.matched >= 0, (0...min(runRowLimit, run.matched)).contains(run.pending),
              reply.rows.count <= min(runRowLimit, run.matched) else { throw Failure.incompatible }
        if action == .list, run.pending != reply.rows.count(where: { $0.state == "pending" }) {
            throw Failure.incompatible
        }

        if let scope = reply.scope {
            let originPrefix = "https://127.0.0.1:"
            guard scope.mode == "project", scope.host == "127.0.0.1",
                  let origin = scope.runOrigin, origin.hasPrefix(originPrefix),
                  let port = Int(origin.dropFirst(originPrefix.count)), (1...65535).contains(port),
                  origin == originPrefix + String(port),
                  scope.field == nil, scope.tlsFailure == nil, scope.hostInspectionActive == nil else {
                throw Failure.incompatible
            }
        }

        if action == .begin {
            guard let scope = reply.scope, scope.state == "live", run.state == "ready",
                  let marker = parseUUID(run.marker), marker != id,
                  let lifetime = run.expiresIn, let timeout = request.timeoutSeconds, (0...timeout).contains(lifetime),
                  lifetime <= scope.expiresIn,
                  run.matched == 0, run.pending == 0, run.reasons.isEmpty else { throw Failure.incompatible }
            return run
        }

        guard parseUUID(request.runID) == id, run.marker == nil else { throw Failure.incompatible }
        let capped = reply.truncated || run.matched > runRowLimit
        switch run.state {
        case "observed":
            guard !capped, run.matched > 0, run.pending == 0, run.reasons.isEmpty,
                  action != .list || reply.rows.count == run.matched else { throw Failure.incompatible }
        case "empty":
            guard !capped, run.matched == 0, run.reasons.isEmpty else { throw Failure.incompatible }
        case "partial":
            guard !run.reasons.isEmpty, !capped || run.reasons.contains("limit"),
                  run.pending == 0 || run.reasons.contains("pending") else { throw Failure.incompatible }
        case "cancelled":
            guard reply.rows.isEmpty, !reply.truncated, run.pending == 0 else { throw Failure.incompatible }
        case "draining" where action == .end: break
        default: throw Failure.incompatible
        }
        return run
    }

    static func parseUUID(_ raw: String?) -> UUID? {
        guard let raw, raw.utf8.count == 36 else { return nil }
        return UUID(uuidString: raw)
    }

    static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy {
            switch $0 {
            case 48...57, 65...90, 97...122, 45, 46, 58, 95: return true
            default: return false
            }
        }
    }

    private static func exchange(_ request: CLIRequest, grant: String, budget: Duration?) throws -> CLIReply {
        guard let budget else { return try CLITransport.call(request, grant: grant) }
        let capture = request.operationID != nil
        if capture, budget >= .seconds(2) { return try CLITransport.call(request, grant: grant) }
        // The transport owns its two-second I/O deadline. A command with less
        // time left can stop waiting sooner on its final poll.
        let (seconds, attoseconds) = budget.components
        let nanoseconds = Int(seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
        let deadline = DispatchTime.now() + .nanoseconds(nanoseconds)
        let result = Mutex<Result<CLIReply, any Error>?>(nil)
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            guard DispatchTime.now() < deadline else {
                finished.signal()
                return
            }
            let reply = Result { try CLITransport.call(request, grant: grant) }
            result.withLock { $0 = reply }
            finished.signal()
        }
        guard finished.wait(timeout: deadline) == .success, let reply = result.withLock({ $0 }) else {
            if request.action == "show" { throw Failure.waitTimedOut }
            throw capture ? Failure.captureTimedOut : Failure.runEndTimedOut
        }
        return try reply.get()
    }

    private static func sleep(_ duration: Duration) {
        let (seconds, attoseconds) = duration.components
        Thread.sleep(forTimeInterval: Double(seconds) + Double(attoseconds) / 1e18)
    }

    static func jsonLine(_ reply: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try encoder.encode(reply)
        var line = String()
        line.reserveCapacity(json.count + 1)
        // JSONEncoder escapes ASCII controls. Escape Unicode controls too so
        // authorized evidence can be printed in a terminal without acting on it.
        for scalar in String(decoding: json, as: UTF8.self).unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                for unit in String(scalar).utf16 { line += String(format: "\\u%04X", unit) }
            default:
                line.unicodeScalars.append(scalar)
            }
        }
        line.append("\n")
        return Data(line.utf8)
    }

    struct Failure: Error, Equatable {
        let code: Int32
        let message: String

        init(_ code: Int32, _ message: String) {
            self.code = code
            self.message = message
        }

        static let incompatible = Self(7, "The running app returned an incompatible CLI response.")
        static let standardGrantRequired = Self(5, "Use a traffic or Client Setup grant for this command. Use the WebSocket grant with mitten ws.")
        static let filtersUnsupported = Self(7, "The running app does not support method or state filters.")
        static let flagsUnsupported = Self(7, "The running app does not support flag filters.")
        static let offerUnsupported = Self(7, "The running app does not support flows offer.")
        static let waitTimedOut = Self(8, "Timed out waiting for the requested flow to finish.")
        static let runUnsupported = Self(7, "The running app does not support this marked run command.")
        static let runEndTimedOut = Self(8, "Timed out waiting for Mitten to finish the marked run.")
        static let staleOperation = Self(6, "Mitten no longer has the requested capture operation.")
        static let staleCaptureScope = Self(6, "The capture operation's scope changed.")
        static let captureUnconfirmed = Self(8, "Mitten could not confirm the capture operation.")
        static let captureTimedOut = Self(8, "Timed out waiting for the capture operation. Check mitten capture status or the app.")
        static let setupDenied = Self(5, "The grant does not allow Client Setup for this origin and runtime. Check CLI Access in Mitten.")

        static func unknownOffer(_ code: Int32) -> Self {
            Self(code, "The offer outcome is unknown. Check Manage CLI Access in Mitten before offering again.")
        }

        func withUnknownCaptureOutcome() -> Self {
            Self(code, "\(message) The capture outcome is unknown. Check mitten capture status or the app.")
        }

        static func captureServer(_ error: String) -> Self {
            switch error {
            case "invalidRequest": Self(7, "The running app does not support this capture command.")
            case "staleOperation": staleOperation
            case "captureBusy": Self(8, "Mitten is still handling another capture operation.")
            case "captureUnavailable": Self(8, "Mitten cannot perform this capture operation in the current state.")
            case "denied", "expired", "staleSession", "unsupportedVersion": server(error)
            default: captureUnconfirmed
            }
        }

        static func setupServer(_ error: String) -> Self {
            switch error {
            case "denied": setupDenied
            case "expired", "staleSession": server(error)
            default: incompatible
            }
        }

        static func server(_ error: String) -> Self {
            switch error {
            case "denied": return Self(5, "The grant does not allow this access.")
            case "expired": return Self(5, "The grant expired. Export a fresh grant in Mitten.")
            case "staleSession": return Self(6, "The capture session changed. Export a fresh grant in Mitten.")
            case "cursorLost": return Self(6, "The watch fell behind retained events. Start a new watch.")
            case "staleRun": return Self(6, "Mitten no longer has the requested marked run.")
            case "runBusy": return Self(8, "The marked run is still open or draining.")
            case "unsupportedVersion": return incompatible
            case "invalidRequest": return Self(8, "Mitten rejected the CLI request.")
            case "notFound": return Self(8, "The requested evidence is unavailable.")
            case "offerLimit": return Self(8, "The offer limit was reached. Wait a second or share a fresh grant in Mitten.")
            default: return Self(8, "Mitten could not complete the request.")
            }
        }
    }
}
