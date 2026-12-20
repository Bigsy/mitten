import CoreFoundation
import Darwin
import Foundation

struct RequestImport: Sendable {
    struct ManualURL: Sendable {
        let reason: String
        let target: String
    }

    struct Entry: Identifiable, Sendable {
        let id: Int
        let name: String
        let context: String?
        let request: Result<ReplayDraft, Problem>
        var manualURL: ManualURL? = nil
    }

    typealias Problem = MessageError

    typealias Object = [String: Any]
    static let maximumBytes = 8 * 1024 * 1024
    let name: String
    let entries: [Entry]

    static func readJSON(from url: URL, invalid: Problem) throws -> Object {
        try Task.checkCancellation()
        guard url.isFileURL else { throw Problem("Choose a local JSON file.") }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let tooLarge = Problem("JSON import files can be up to \(ByteSize.text(maximumBytes)).")
        let file: RegularFile
        do { file = try RegularFile.open(url, limit: maximumBytes) }
        catch RegularFile.Failure.unopenable { throw Problem("Could not open the JSON file.") }
        catch RegularFile.Failure.tooLarge { throw tooLarge }
        catch { throw Problem("Choose a regular JSON file.") }
        defer { file.close() }
        let data: Data
        do { data = try file.readBounded(limit: maximumBytes, checkCancellation: true) }
        catch RegularFile.Failure.tooLarge { throw tooLarge }
        try Task.checkCancellation()
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? Object else { throw invalid }
        return object
    }

    static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func label(_ value: Any?, fallback: String) -> String {
        guard let text = value as? String, !text.isEmpty else { return fallback }
        return String(text.prefix(160))
    }
}
