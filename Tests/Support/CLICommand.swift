import Foundation
import XCTest
@testable import Mitten

/// Serve the authenticated socket on the main actor while the command runs in a child process.
func cliInvocation(grant: String, diagnostics: URL? = nil) throws -> @Sendable ([String]) async throws -> (exit: Int32, stdout: Data) {
    let executable = try XCTUnwrap(Bundle.main.executableURL)
    if let diagnostics { try PrivateFS.writeExclusive(Data(), to: diagnostics.path) }
    return { arguments in
        try await Task.detached {
            let child = Process()
            let output = Pipe()
            child.executableURL = executable
            child.arguments = ["--cli", "--grant", grant] + arguments
            child.environment = [:]
            child.standardOutput = output
            // Optional private file avoids pipe backpressure while retaining the helper's default stderr behavior.
            let diagnostic = try diagnostics.map { try FileHandle(forWritingTo: $0) }
            defer { try? diagnostic?.close() }
            try diagnostic?.truncate(atOffset: 0)
            if let diagnostic { child.standardError = diagnostic }
            try child.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            child.waitUntilExit()
            return (child.terminationStatus, data)
        }.value
    }
}

func cliCommand(grant: String) throws -> @Sendable ([String]) async throws -> CLIReply {
    let invoke = try cliInvocation(grant: grant)
    return { arguments in
        let result = try await invoke(arguments)
        guard result.exit == 0 else { throw CocoaError(.executableRuntimeMismatch) }
        return try JSONDecoder().decode(CLIReply.self, from: result.stdout)
    }
}
