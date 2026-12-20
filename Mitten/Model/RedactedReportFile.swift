import Darwin
import Foundation

/// The dedicated, read-only report format. Each record uses compact sorted-key JSON; the envelope is
/// fixed, and a single newline marks completion. No capture decoder is involved in reading this file.
enum RedactedReportFile {
    static let maximumBytes = 16 * 1024 * 1024
    static let recordLimit = 2 * 1024
    static let filenameExtension = "mittenreport"

    enum Error: LocalizedError, Equatable {
        case invalid, cannotRead, cannotSave

        var errorDescription: String? {
            switch self {
            case .invalid: "Invalid or unsupported redacted report."
            case .cannotRead: "The redacted report could not be read."
            case .cannotSave: "The redacted report could not be saved."
            }
        }
    }

    private static let prefix = Data("{\"format\":\"\(RedactedReport.formatIdentifier)\",\"rows\":[".utf8)
    private static func suffix(_ scope: RedactedReport.Scope) -> Data {
        Data("],\"scope\":\"\(scope.rawValue)\",\"version\":\(RedactedReport.currentVersion)}\n".utf8)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func supported(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == filenameExtension
    }

    static func stage(_ report: RedactedReport, to url: URL) throws -> StagedFile {
        guard supported(url) else { throw Error.cannotSave }
        do {
            try Task.checkCancellation()
            try report.validate()
            let encoder = encoder()
            var data = prefix
            for (index, row) in report.rows.enumerated() {
                try Task.checkCancellation()
                let record = try encoder.encode(row)
                guard record.count <= recordLimit else { throw Error.invalid }
                if index != 0 { data.append(44) }
                data.append(record)
            }
            data.append(suffix(report.scope))
            guard data.count <= maximumBytes else { throw Error.invalid }
            return try StagedFile(newFileAt: url) { file in
                try Task.checkCancellation()
                try file.write(contentsOf: data)
                try Task.checkCancellation()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Error.cannotSave
        }
    }

    static func read(from url: URL) throws -> RedactedReport {
        try read(from: url, afterSizeCheck: {})
    }

    /// The observation point lets tests change a file after its initial descriptor and size checks.
    static func read(from url: URL, afterSizeCheck: () throws -> Void) throws -> RedactedReport {
        guard supported(url) else { throw Error.invalid }
        do {
            let data = try readRegularFile(url, afterSizeCheck: afterSizeCheck)
            return try decode(data)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as Error {
            throw error
        } catch {
            // Codable errors can contain untrusted field names and values.
            throw Error.invalid
        }
    }

    private static func readRegularFile(_ url: URL, afterSizeCheck: () throws -> Void) throws -> Data {
        try Task.checkCancellation()
        return try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw Error.cannotRead }
            var entry = stat()
            guard lstat(path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG else { throw Error.cannotRead }
            let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Error.cannotRead }
            defer { close(fd) }
            var initial = stat()
            guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG,
                  initial.st_ino == entry.st_ino, initial.st_dev == entry.st_dev else { throw Error.cannotRead }
            guard initial.st_size > 0, initial.st_size <= maximumBytes else { throw Error.invalid }
            try afterSizeCheck()
            var data = Data(count: Int(initial.st_size))
            try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                var offset = 0
                while offset < bytes.count {
                    try Task.checkCancellation()
                    let count = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), min(64 * 1024, bytes.count - offset))
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw Error.cannotRead }
                    offset += count
                }
            }
            var extra: UInt8 = 0
            var count: Int
            repeat {
                try Task.checkCancellation()
                count = Darwin.read(fd, &extra, 1)
            } while count < 0 && errno == EINTR
            var final = stat()
            guard count == 0, fstat(fd, &final) == 0, initial.st_size == final.st_size,
                  initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec,
                  initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec,
                  initial.st_ctimespec.tv_sec == final.st_ctimespec.tv_sec,
                  initial.st_ctimespec.tv_nsec == final.st_ctimespec.tv_nsec else { throw Error.cannotRead }
            return data
        }
    }

    private static func decode(_ data: Data) throws -> RedactedReport {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard bytes.starts(with: prefix) else { throw Error.invalid }
            var offset = prefix.count
            let decoder = JSONDecoder()
            let encoder = encoder()
            var rows: [RedactedReport.Row] = []
            while offset < bytes.count, bytes[offset] == 123 {
                try Task.checkCancellation()
                guard rows.count < RedactedReport.rowLimit else { throw Error.invalid }
                let start = offset
                offset = try rowEnd(in: bytes, from: start)
                let record = Data(bytes[start..<offset])
                let row = try decoder.decode(RedactedReport.Row.self, from: record)
                // The decoder may tolerate unknown and duplicate keys. Exact canonical bytes are mandatory.
                guard try encoder.encode(row) == record else { throw Error.invalid }
                rows.append(row)
                guard offset < bytes.count else { throw Error.invalid }
                if bytes[offset] != 44 { break }
                offset += 1
                guard offset < bytes.count, bytes[offset] == 123 else { throw Error.invalid }
            }
            let scope: RedactedReport.Scope
            if bytes[offset...].elementsEqual(suffix(.selection)) { scope = .selection }
            else if bytes[offset...].elementsEqual(suffix(.filtered)) { scope = .filtered }
            else { throw Error.invalid }
            let report = RedactedReport(scope: scope, rows: rows)
            try report.validate()
            try Task.checkCancellation()
            return report
        }
    }

    /// Row fields are bounded scalars and nested objects with ASCII names and enum values. Bound both
    /// record length and nesting before passing a single record to Foundation's decoder.
    private static func rowEnd(in bytes: UnsafeRawBufferPointer, from start: Int) throws -> Int {
        var depth = 0
        var inString = false
        for index in start..<min(bytes.count, start + recordLimit) {
            let byte = bytes[index]
            guard (32...126).contains(byte), byte != 92 else { throw Error.invalid }
            if byte == 34 { inString.toggle(); continue }
            if inString { continue }
            switch byte {
            case 123:
                depth += 1
                guard depth <= 8 else { throw Error.invalid }
            case 125:
                depth -= 1
                if depth == 0 { return index + 1 }
            case 91, 93: throw Error.invalid
            default: break
            }
        }
        throw Error.invalid
    }
}
