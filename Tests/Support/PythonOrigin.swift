import Foundation
import XCTest

/// A Python origin in Tests that prints its port on its first line. It stops when the test ends.
enum PythonOrigin {
    /// Starts `script` with `arguments` and returns its base URL, http://127.0.0.1:<port>.
    static func start(_ script: String, _ arguments: [String] = [], in test: XCTestCase,
                      file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        process.arguments = [tests.appendingPathComponent(script).path] + arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        test.addTeardownBlock { process.terminate(); process.waitUntilExit() }
        var port = Data()
        while let byte = try output.fileHandleForReading.read(upToCount: 1), byte != Data([10]), !byte.isEmpty { port.append(byte) }
        let number = try XCTUnwrap(Int(String(decoding: port, as: UTF8.self)), "\(script) printed no port", file: file, line: line)
        return "http://127.0.0.1:\(number)"
    }
}
