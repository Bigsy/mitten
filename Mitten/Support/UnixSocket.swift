import Darwin
import Foundation

/// Unix-domain socket addresses and peer identity.
enum UnixSocket {
    /// The most bytes a path can have: sun_path holds the path and its terminating NUL.
    static let pathLimit = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    /// Calls `body` (bind or connect) with an address for `path` and returns its result. A path that is not
    /// absolute or does not fit sun_path returns -1 without calling `body`, with errno EINVAL or ENAMETOOLONG.
    static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard path.hasPrefix("/") else {
            errno = EINVAL
            return -1
        }
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            errno = ENAMETOOLONG
            return -1
        }
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    /// The connected peer's process ID as the kernel reports it (LOCAL_PEERPID), not anything the peer sent.
    /// Nil when the kernel can't say, or for PID 0 or 1.
    static func peerPID(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout.size(ofValue: pid))
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 && pid > 1 ? pid : nil
    }
}
