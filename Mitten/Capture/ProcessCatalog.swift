import Foundation
import Darwin

struct ProcessIdentity: Identifiable, Equatable, Sendable {
    let id: pid_t
    let parent: pid_t
    let startSeconds: UInt64
    let startMicros: UInt64
    let pidVersion: Int32
    let path: String

    func isSameProcess(as other: Self) -> Bool {
        id == other.id && pidVersion == other.pidVersion && startSeconds == other.startSeconds
            && startMicros == other.startMicros && path == other.path
    }
}

enum ProcessCatalog {
    private typealias CodeStatus = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer, Int) -> Int32

    private static let codeStatus: CodeStatus? = {
        guard let process = dlopen(nil, RTLD_LAZY), let symbol = dlsym(process, "csops") else { return nil }
        return unsafeBitCast(symbol, to: CodeStatus.self)
    }()

    static func runningCodeHash(for origin: FlowEvent.Origin) -> String? {
        guard let pid = origin.pid, pid > 0, let version = origin.pidVersion, let codeStatus,
              pidVersion(pid).map(UInt32.init(bitPattern:)) == version else { return nil }
        // XNU's CS_OPS_CDHASH returns the running executable's 20-byte CodeDirectory hash.
        var digest = [UInt8](repeating: 0, count: 20)
        let status = digest.withUnsafeMutableBytes { codeStatus(pid, 5, $0.baseAddress!, $0.count) }
        guard status == 0, pidVersion(pid).map(UInt32.init(bitPattern:)) == version else { return nil }
        return digest.hex()
    }

    static func identity(_ pid: pid_t) -> ProcessIdentity? {
        guard pid > 0, let version = pidVersion(pid) else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid() else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        let executable = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        var confirmed = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &confirmed, size) == size,
              confirmed.pbi_uid == info.pbi_uid,
              confirmed.pbi_start_tvsec == info.pbi_start_tvsec,
              confirmed.pbi_start_tvusec == info.pbi_start_tvusec,
              pidVersion(pid) == version else { return nil }
        return ProcessIdentity(id: pid, parent: pid_t(confirmed.pbi_ppid), startSeconds: info.pbi_start_tvsec,
                               startMicros: info.pbi_start_tvusec, pidVersion: version, path: executable)
    }

    private static func pidVersion(_ pid: pid_t) -> Int32? {
        // XNU proc_uniqidentifierinfo. The public SDK omits this libproc flavor.
        let uniqueIdentifierFlavor: Int32 = 17
        let pidVersionOffset = 32
        var words = [UInt64](repeating: 0, count: 7)
        return words.withUnsafeMutableBytes { buffer in
            let size = Int32(buffer.count)
            guard proc_pidinfo(pid, uniqueIdentifierFlavor, 0, buffer.baseAddress, size) == size else { return nil }
            return buffer.load(fromByteOffset: pidVersionOffset, as: Int32.self)
        }
    }

}
