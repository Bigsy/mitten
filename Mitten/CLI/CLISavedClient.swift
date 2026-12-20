import Foundation

enum CLISavedClient {
    /// Locate the command family without reading a credential or touching a listener.
    static func isSaved(_ arguments: [String]) -> Bool {
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            if argument == "--json" || argument == "--jsonl" { continue }
            if argument.hasPrefix("-") { _ = remaining.popFirst(); continue }
            return argument == "saved"
        }
        return false
    }

    static func run(_ arguments: [String], grantFromEnvironment: String?,
                    readGrant: (String) throws -> String,
                    call: (CLIRequest, String) throws -> CLISavedReply = CLITransport.callSaved,
                    write: (Data) throws -> Void, diagnose: (String) -> Void) -> Int32 {
        func fail(_ code: Int32, _ message: String) -> Int32 {
            diagnose("mitten: " + message + "\n")
            return code
        }
        guard let command = Command(arguments) else { return fail(2, "Invalid arguments. See mitten --help.") }
        guard let path = command.grantPath ?? grantFromEnvironment, !path.isEmpty else {
            return fail(3, "Supply a grant file with --grant or MITTEN_GRANT.")
        }
        let grant: String
        do { grant = try readGrant(path) }
        catch { return fail(3, "The grant file could not be read or validated.") }
        let reply: CLISavedReply
        do {
            // Tests may supply typed replies; production callSaved also validates the original raw bytes.
            let data = try JSONEncoder().encode(call(command.request, grant))
            reply = try CLISavedWire.validateReply(data, for: command.request)
        } catch is CLISavedWire.InvalidMessage {
            return fail(7, "The running app returned an incompatible saved CLI response.")
        } catch CLITransport.Failure.invalidMessage {
            return fail(7, "The running app returned an incompatible saved CLI response.")
        } catch CLITransport.Failure.oversized {
            return fail(7, "The running app returned an incompatible saved CLI response.")
        } catch CLITransport.Failure.wrongGrantKind {
            return fail(5, "This command requires a saved inspection grant. Use the WebSocket grant with mitten ws.")
        } catch is EncodingError {
            return fail(7, "The running app returned an incompatible saved CLI response.")
        } catch {
            return fail(4, "Mitten CLI is unavailable or the grant was revoked.")
        }
        if let error = reply.error {
            switch error {
            case "denied": return fail(5, "The grant does not allow this access.")
            case "expired": return fail(5, "The grant expired. Export a fresh grant in Mitten.")
            case "staleSession": return fail(6, "The capture session changed. Export a fresh grant in Mitten.")
            case "notFound": return fail(8, "The requested evidence is unavailable.")
            default: return fail(7, "The running app does not support this saved CLI response or command.")
            }
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try write(encoder.encode(reply) + Data([10]))
            return 0
        } catch { return fail(4, "Could not write the saved CLI response.") }
    }

    private struct Command {
        let request: CLIRequest
        let grantPath: String?

        init?(_ arguments: [String]) {
            var positionals: [String] = []
            var options: [String: String] = [:]
            var remaining = arguments[...]
            while let argument = remaining.popFirst() {
                guard argument.hasPrefix("-") else { positionals.append(argument); continue }
                guard ["--grant", "--json", "--method", "--state", "--status", "--limit"].contains(argument),
                      options[argument] == nil else { return nil }
                if argument == "--json" { options[argument] = "" }
                else {
                    guard let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("-") else { return nil }
                    options[argument] = value
                }
            }
            grantPath = options["--grant"]
            guard positionals.first == "saved" else { return nil }
            let action: String
            let ids: [String]
            if positionals == ["saved", "status"] { action = "savedStatus"; ids = [] }
            else {
                guard positionals.count >= 3, positionals[1] == "flows" else { return nil }
                switch positionals[2] {
                case "list": action = "savedList"
                case "show": action = "savedShow"
                case "diff": action = "savedDiff"
                default: return nil
                }
                ids = Array(positionals.dropFirst(3))
            }
            let allowed: Set<String> = action == "savedList"
                ? ["--grant", "--json", "--method", "--state", "--status", "--limit"] : ["--grant", "--json"]
            guard Set(options.keys).isSubset(of: allowed) else { return nil }
            var limit = 20
            if let raw = options["--limit"] {
                guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let parsed = Int(raw) else { return nil }
                limit = parsed
            }
            let request = CLIRequest(action: action, ids: ids, status: options["--status"],
                                     method: options["--method"], state: options["--state"], limit: limit)
            guard CLISavedWire.valid(request) else { return nil }
            self.request = request
        }
    }
}
