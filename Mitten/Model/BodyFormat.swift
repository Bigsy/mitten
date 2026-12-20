import CryptoKit
import Darwin
import Foundation

/// Encryption at rest. Every body file is a 41-byte
/// header, then AES-256-GCM chunks of 64 KiB of plaintext under a key derived for that file alone.
/// The engine's writer (`Engine/mitten_events.py`) writes exactly these bytes.
///
/// - Header: `MTNB`, version 1, the plaintext chunk size (4 bytes, big-endian) and a random 32-byte salt.
/// - File key: HKDF-SHA256 of the presentation key, with the salt and `Mitten body v1\0<file name>`.
/// - Chunk `i`: nonce `i` (8 bytes, big-endian), three zero bytes and a final flag; the header is the
///   associated data. Each chunk is its ciphertext and 16-byte tag. Only the last chunk is final.
enum BodyFormat {
    static let magic = Data("MTNB".utf8) + Data([1])
    static let chunkSize = 64 * 1024
    static let tagSize = 16
    static let saltSize = 32
    static let headerSize = magic.count + 4 + saltSize
    static let sealedChunk = chunkSize + tagSize
    static let info = Data("Mitten body v1".utf8) + Data([0])

    /// The size of a body file holding this much plaintext. An empty body has no file.
    static func diskSize(_ plaintext: Int) -> Int {
        guard plaintext > 0 else { return 0 }
        // Far beyond any cap; saturates rather than overflowing.
        guard plaintext <= Int.max / 2 else { return Int.max }
        return headerSize + plaintext + tagSize * (plaintext / chunkSize + (plaintext % chunkSize == 0 ? 0 : 1))
    }

    /// The most plaintext whose body file fits within `disk` bytes.
    static func plaintextLimit(_ disk: Int) -> Int {
        let room = disk - headerSize
        guard room > tagSize else { return 0 }
        return room / sealedChunk * chunkSize + max(0, room % sealedChunk - tagSize)
    }

    static func header(salt: Data) -> Data {
        var size = UInt32(chunkSize).bigEndian
        return magic + Data(bytes: &size, count: 4) + salt
    }

    static func fileKey(_ key: SymmetricKey, salt: Data, name: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: info + Data(name.utf8), outputByteCount: 32)
    }

    static func nonce(_ index: Int, final: Bool) -> AES.GCM.Nonce {
        var counter = UInt64(index).bigEndian
        let bytes = Data(bytes: &counter, count: 8) + Data([0, 0, 0, final ? 1 : 0])
        // A 12-byte nonce is always accepted.
        return try! AES.GCM.Nonce(data: bytes)
    }
}

/// Reads one body file, verifying every chunk it returns. Opening verifies the final chunk, so a
/// truncated file fails at once. Consumers see plaintext only, never ciphertext or keys.
final class BodyReader: @unchecked Sendable {
    enum Failure: Error, Equatable {
        /// A wrong key, a changed byte, swapped or reordered chunks, or a file renamed to another body.
        case corrupt
        /// The file ends at a chunk boundary: its last chunk verifies, but not as the final one.
        case truncated
    }

    /// The plaintext length.
    let length: Int
    let chunkCount: Int
    private let fd: Int32
    private let fileSize: Int
    private let header: Data
    private let key: SymmetricKey

    let file: BodyFileName
    let inode: BodyInode
    private let release: @Sendable () -> Void

    /// Takes ownership of the registered descriptor, including when verification throws.
    init(descriptor fd: Int32, file: BodyFileName, info: stat, key presentationKey: SymmetricKey,
                     release: @escaping @Sendable () -> Void) throws {
        self.fd = fd
        self.file = file
        inode = BodyInode(info)
        self.release = release
        fileSize = Int(info.st_size)
        let header = (try? Self.read(fd, at: 0, count: BodyFormat.headerSize)) ?? Data()
        self.header = header
        key = header.count == BodyFormat.headerSize
            ? BodyFormat.fileKey(presentationKey, salt: header.suffix(BodyFormat.saltSize), name: file.name)
            : SymmetricKey(size: .bits256)
        let body = fileSize - BodyFormat.headerSize
        chunkCount = body > 0 ? (body + BodyFormat.sealedChunk - 1) / BodyFormat.sealedChunk : 0
        length = max(0, chunkCount - 1) * BodyFormat.chunkSize
            + max(0, body - max(0, chunkCount - 1) * BodyFormat.sealedChunk - BodyFormat.tagSize)
        guard header.count == BodyFormat.headerSize, header.prefix(BodyFormat.magic.count) == BodyFormat.magic,
              header == BodyFormat.header(salt: header.suffix(BodyFormat.saltSize)) else {
            // Fully initialized: deinit closes the descriptor.
            throw Failure.corrupt
        }
        // A header with no chunk after it lost its final chunk.
        guard chunkCount > 0 else { throw Failure.truncated }
        _ = try chunk(chunkCount - 1)
    }

    deinit {
        close(fd)
        release()
    }

    /// Chunk `index`, decrypted and verified.
    func chunk(_ index: Int) throws -> Data {
        guard (0..<chunkCount).contains(index) else { throw POSIXError(.EINVAL) }
        let final = index == chunkCount - 1
        let offset = BodyFormat.headerSize + index * BodyFormat.sealedChunk
        let size = final ? fileSize - offset : BodyFormat.sealedChunk
        let sealed = try Self.read(fd, at: offset, count: size)
        guard sealed.count == size, size > BodyFormat.tagSize else { throw Failure.corrupt }
        if let plaintext = open(sealed, index: index, final: final) { return plaintext }
        if final, open(sealed, index: index, final: false) != nil { throw Failure.truncated }
        throw Failure.corrupt
    }

    /// Plaintext bytes in `range`, clamped to the body, reading only the chunks it covers.
    func read(_ range: Range<Int>) throws -> Data {
        let range = range.clamped(to: 0..<length)
        guard !range.isEmpty else { return Data() }
        var result = Data(capacity: range.count)
        for index in (range.lowerBound / BodyFormat.chunkSize)...((range.upperBound - 1) / BodyFormat.chunkSize) {
            let plaintext = try chunk(index)
            let start = index * BodyFormat.chunkSize
            let wanted = range.clamped(to: start..<(start + plaintext.count))
            result.append(plaintext.subdata(in: (wanted.lowerBound - start)..<(wanted.upperBound - start)))
        }
        return result
    }

    /// The whole body. For tests: the app reads in ranges.
    func readAll() throws -> Data {
        try read(0..<length)
    }

    private func open(_ sealed: Data, index: Int, final: Bool) -> Data? {
        let split = sealed.count - BodyFormat.tagSize
        guard let box = try? AES.GCM.SealedBox(nonce: BodyFormat.nonce(index, final: final),
                                               ciphertext: sealed.prefix(split), tag: sealed.suffix(BodyFormat.tagSize)) else {
            return nil
        }
        return try? AES.GCM.open(box, using: key, authenticating: header)
    }

    private static func read(_ fd: Int32, at offset: Int, count: Int) throws -> Data {
        var data = Data(count: count)
        var done = 0
        try data.withUnsafeMutableBytes { buffer in
            while done < count {
                let read = pread(fd, buffer.baseAddress! + done, count - done, off_t(offset + done))
                if read < 0 && errno == EINTR { continue }
                guard read >= 0 else { throw POSIXError.current }
                if read == 0 { break }
                done += read
            }
        }
        return data.prefix(done)
    }
}

/// Writes one body file in the slice 2 format, as the engine's writer does: each chunk is sealed once,
/// and the last full chunk waits until more data or the end shows whether it is final.
struct BodyWriter: ~Copyable {
    private let fd: Int32
    private let key: SymmetricKey
    private let header: Data
    private var pending = Data()
    private var index = 0
    private var finished = false
    private(set) var plaintext = 0
    private(set) var diskBytes = 0

    /// Writes the header to `fd`, which the caller owns and closes.
    init(descriptor fd: Int32, name: String, key presentationKey: SymmetricKey) throws {
        self.fd = fd
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        header = BodyFormat.header(salt: salt)
        key = BodyFormat.fileKey(presentationKey, salt: salt, name: name)
        try put(header)
    }

    mutating func write(_ data: Data) throws {
        guard !finished else { throw POSIXError(.EINVAL) }
        // Keep one full chunk until the next byte proves it is not the final chunk.
        // Clearing the buffer reuses its storage instead of advancing a Data slice.
        var offset = data.startIndex
        while offset < data.endIndex {
            if pending.count == BodyFormat.chunkSize {
                try seal(pending, final: false)
                pending.removeAll(keepingCapacity: true)
            }
            let room = BodyFormat.chunkSize - pending.count
            let end = data.index(offset, offsetBy: min(room, data.endIndex - offset))
            pending.append(data[offset..<end])
            offset = end
        }
    }

    /// Seals what is left as the final chunk. A body with no plaintext must not be finished: an empty
    /// body has no file.
    mutating func finish() throws {
        guard !finished, !pending.isEmpty else { throw POSIXError(.EINVAL) }
        // Terminal even if sealing fails: no nonce is ever used twice.
        finished = true
        try seal(pending, final: true)
        pending.removeAll()
    }

    private mutating func seal(_ chunk: Data, final: Bool) throws {
        let box = try AES.GCM.seal(chunk, using: key, nonce: BodyFormat.nonce(index, final: final), authenticating: header)
        try put(box.ciphertext + box.tag)
        index += 1
        plaintext += chunk.count
    }

    private mutating func put(_ data: Data) throws {
        try writeAll(fd, data)
        diskBytes += data.count
    }
}
