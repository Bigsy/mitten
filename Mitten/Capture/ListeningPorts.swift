import Darwin
import Foundation

/// A TCP port that one of the user's processes listens on.
struct ListeningPort: Identifiable, Equatable, Sendable {
    let port: UInt16
    /// The app's name, or the executable's.
    let process: String
    /// The working directory's name, which tells one `node` from another. Nil for apps.
    var directory: String? = nil
    /// An ordinary app, such as a music player, rather than a command-line server or a container runtime.
    var isApp = false

    var id: UInt16 { port }
}

enum ListeningPorts {
    /// Well-known servers that do not speak HTTP. They can still be watched by number.
    static let otherProtocols: Set<UInt16> = [22, 25, 53, 1433, 1521, 2181, 3306, 5432, 5672, 5900, 6379, 9042, 9092, 11211, 27017]

    /// Apps whose ports are the containers' own.
    private static let containerRuntimes: Set<String> = ["bundle:com.docker.docker", "bundle:dev.kdrag0n.MacVirt"]

    /// The ports 127.0.0.1 or ::1 reaches on this user's processes, in ascending order, without macOS's own
    /// services, Mitten's, and the protocols above. Reads every process, so call it off the main actor.
    static func read(excluding bundle: String = Bundle.main.bundlePath) -> [ListeningPort] {
        var found: [UInt16: ListeningPort] = [:]
        for pid in processes() {
            let ports = listening(pid).subtracting(otherProtocols).filter { found[$0] == nil }
            guard !ports.isEmpty, let path = ProcessCatalog.identity(pid)?.path, !AppIdentity.isSystem(path),
                  !path.hasPrefix(bundle + "/") else { continue }
            let app = AppIdentity.resolve(path: path)
            let directory = app.bundleURL == nil ? workingDirectory(pid) : nil
            let isApp = app.bundleURL != nil && !containerRuntimes.contains(app.identity)
            for port in ports {
                found[port] = ListeningPort(port: port, process: app.name, directory: directory, isApp: isApp)
            }
        }
        return found.values.sorted { $0.port < $1.port }
    }

    private static func processes() -> [pid_t] {
        let stride = MemoryLayout<pid_t>.stride
        let needed = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard needed > 0 else { return [] }
        // Processes can start between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(needed) / stride + 64)
        let used = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * stride))
        return pids.prefix(max(0, Int(used)) / stride).filter { $0 > 0 }
    }

    /// The ports a process listens on at an address loopback reaches.
    static func listening(_ pid: pid_t) -> Set<UInt16> {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        var ports = Set<UInt16>()
        for file in files.prefix(max(0, Int(used)) / stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN), reachable(tcp.tcpsi_ini) else { continue }
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            if port > 0 { ports.insert(port) }
        }
        return ports
    }

    /// Whether a listener's address is the wildcard or loopback, so 127.0.0.1 or ::1 connects to it.
    private static func reachable(_ socket: in_sockinfo) -> Bool {
        if Int32(socket.insi_vflag) & INI_IPV4 != 0 {
            let address = UInt32(bigEndian: socket.insi_laddr.ina_46.i46a_addr4.s_addr)
            if address == INADDR_ANY || address == INADDR_LOOPBACK { return true }
        }
        guard Int32(socket.insi_vflag) & INI_IPV6 != 0 else { return false }
        let bytes = withUnsafeBytes(of: socket.insi_laddr.ina_6) { Array($0) }
        return bytes.dropLast().allSatisfy { $0 == 0 } && (bytes.last ?? 2) <= 1
    }

    /// The name of a process's working directory. The home and root directories say nothing about it.
    private static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard path.hasPrefix("/"), path != "/", path != NSHomeDirectory() else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
    }
}
