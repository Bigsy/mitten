import Darwin
import Foundation

enum CLIClientProcess {
    struct Result: Codable {
        let state: String
        let exitCode: Int?
        let signal: Int?
        /// The direct child was reaped and no live member of its original process group remained.
        let cleanedUp: Bool

        fileprivate init(_ state: String, exitCode: Int? = nil, signal: Int? = nil, cleanedUp: Bool = true) {
            self.state = state
            self.exitCode = exitCode
            self.signal = signal
            self.cleanedUp = cleanedUp
        }
    }

    private static let runLock = NSLock()
    private static let cancellationSignals = [SIGINT, SIGHUP, SIGTERM]
    private static let pollInterval: Duration = .milliseconds(25)
    private static let authorizationInterval: Duration = .milliseconds(500)
    static let supervisorArgument = "--mitten-client-supervisor"
    private static let controlFD: Int32 = 4
    private static let frameLimit = 1 << 20

    private struct Launch: Codable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
        let hasCertificate: Bool

        var valid: Bool {
            executable.hasPrefix("/") && !executable.utf8.contains(0)
                && arguments.allSatisfy { !$0.utf8.contains(0) }
                && environment.allSatisfy { !$0.key.isEmpty && !$0.key.utf8.contains(0)
                    && !$0.key.utf8.contains(UInt8(ascii: "=")) && !$0.value.utf8.contains(0) }
        }
    }

    static func run(executable: String, arguments: [String], environment: [String: String],
                    certificateFD: Int32? = nil, deadline: ContinuousClock.Instant,
                    authorized: () -> Bool) -> Result {
        guard runLock.try() else { return Result("launchFailed") }
        defer { runLock.unlock() }
        let launch = Launch(executable: executable, arguments: arguments, environment: environment,
                            hasCertificate: certificateFD != nil)
        guard launch.valid, childCanBeReaped(), let payload = encode(launch),
              let ownPath = processPath(getpid()), let cancellation = Cancellation() else {
            return Result("launchFailed")
        }
        defer { withExtendedLifetime(cancellation) {} }

        if let stopped = cancellation.stopReason(deadline: deadline) { return stopped }
        let permitted = authorized()
        if let stopped = cancellation.stopReason(deadline: deadline) { return stopped }
        guard permitted else { return Result("accessLost") }

        guard let (socket, supervisor) = startSupervisor(ownPath: ownPath, certificateFD: certificateFD) else {
            return Result("launchFailed")
        }
        defer { close(socket) }
        return waitForSupervisor(supervisor, socket: socket, payload: payload, cancellation: cancellation,
                                 deadline: deadline, authorized: authorized)
    }

    /// The supervisor owns the child and keeps the group leader waitable until cleanup.
    /// The launcher owns the relay. The kernel closes its sockets even if it gets SIGKILL.
    static func supervise() -> Int32 {
        let parent = getppid()
        guard UnixSocket.peerPID(controlFD) == parent, let ownPath = processPath(getpid()),
              processPath(parent) == ownPath, parent == getppid(), childCanBeReaped() else { return 1 }
        defer { close(controlFD) }
        guard let payload = receive(from: controlFD, deadline: .now + .seconds(2)),
              let launch = try? JSONDecoder().decode(Launch.self, from: payload), launch.valid else { return 1 }
        let result = supervise(launch)
        guard let reply = encode(result), send(reply, to: controlFD, deadline: .now + .seconds(1)) else { return 1 }
        return 0
    }

    private static func startSupervisor(ownPath: String, certificateFD: Int32?) -> (Int32, pid_t)? {
        var pair = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { return nil }
        defer { close(pair[1]) }
        var handedOff = false
        defer { if !handedOff { close(pair[0]) } }
        guard pair.allSatisfy(configureSocket) else { return nil }

        // Keep the source away from the two reserved destination descriptors.
        let endpoint = fcntl(pair[1], F_DUPFD_CLOEXEC, controlFD + 1)
        guard endpoint >= 0 else { return nil }
        defer { close(endpoint) }
        guard let supervisor = spawn(executable: ownPath, arguments: [supervisorArgument], environment: [:],
                                     certificateFD: certificateFD, supervisorSocket: endpoint) else { return nil }
        handedOff = true
        return (pair[0], supervisor)
    }

    private static func supervise(_ launch: Launch) -> Result {
        // No further input is valid after the launch frame. Readability means stop or disconnect.
        guard socketEvents(controlFD, for: POLLIN, timeout: 0) == 0 else { return Result("stopped") }
        guard let child = spawn(executable: launch.executable, arguments: launch.arguments,
                                environment: launch.environment, certificateFD: launch.hasCertificate ? 3 : nil) else {
            return Result("launchFailed")
        }
        let outcome = waitForChild(child)
        return Result(outcome.state, exitCode: outcome.exitCode, signal: outcome.signal, cleanedUp: cleanUp(child))
    }

    private static func spawn(executable: String, arguments: [String], environment: [String: String],
                              certificateFD: Int32?, supervisorSocket: Int32? = nil) -> pid_t? {
        let argumentStrings = [executable] + arguments
        let environmentStrings = environment.map { "\($0.key)=\($0.value)" }
        var argv = argumentStrings.map { strdup($0) }
        var envp = environmentStrings.map { strdup($0) }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { return nil }
        argv.append(nil)
        envp.append(nil)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        guard configure(&actions, certificateFD: certificateFD), configure(&attributes) else { return nil }
        if let supervisorSocket, posix_spawn_file_actions_adddup2(&actions, supervisorSocket, controlFD) != 0 {
            return nil
        }

        var child: pid_t = 0
        return posix_spawn(&child, executable, &actions, &attributes, &argv, &envp) == 0 && child > 0 ? child : nil
    }

    private static func configure(_ actions: inout posix_spawn_file_actions_t?, certificateFD: Int32?) -> Bool {
        if let certificateFD {
            let result = certificateFD == 3
                ? posix_spawn_file_actions_addinherit_np(&actions, certificateFD)
                : posix_spawn_file_actions_adddup2(&actions, certificateFD, 3)
            guard result == 0 else { return false }
        }
        return posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0
            && posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0
            && posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
    }

    private static func configure(_ attributes: inout posix_spawnattr_t?) -> Bool {
        var defaults = sigset_t()
        for number in cancellationSignals { sigaddset(&defaults, number) }
        var mask = sigset_t()
        // The new session gives the child its own process group and no controlling terminal.
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        return posix_spawnattr_setflags(&attributes, Int16(flags)) == 0
            && posix_spawnattr_setsigdefault(&attributes, &defaults) == 0
            && posix_spawnattr_setsigmask(&attributes, &mask) == 0
    }

    private static func childCanBeReaped() -> Bool {
        var action = sigaction()
        guard sigaction(SIGCHLD, nil, &action) == 0, action.sa_flags & SA_NOCLDWAIT == 0 else { return false }
        // An auto-reaped leader cannot reserve its group ID through cleanup.
        return unsafeBitCast(action.__sigaction_u.__sa_handler, to: UInt.self) != unsafeBitCast(SIG_IGN, to: UInt.self)
    }

    private static func waitForSupervisor(_ supervisor: pid_t, socket: Int32, payload: Data, cancellation: Cancellation,
                                          deadline: ContinuousClock.Instant, authorized: () -> Bool) -> Result {
        var offset = 0
        var nextCheck = ContinuousClock.now + authorizationInterval
        var stop = cancellation.stopReason(deadline: deadline)
        while stop == nil {
            guard case .running = observe(supervisor) else { break }
            let now = ContinuousClock.now
            if now >= nextCheck {
                // The caller supplies a bounded synchronous check. The child keeps running during it.
                let permitted = authorized()
                stop = cancellation.stopReason(deadline: deadline) ?? (permitted ? nil : Result("accessLost"))
                nextCheck = .now + authorizationInterval
            } else {
                guard write(payload, offset: &offset, to: socket) else { break }
                let wait = min(pollInterval, max(.zero, now.duration(to: min(nextCheck, deadline))))
                stop = cancellation.event(timeout: wait) ?? cancellation.stopReason(deadline: deadline)
            }
        }

        shutdown(socket, SHUT_WR)
        let reply = supervisorReply(supervisor, socket: socket)
        if let reply, reply.state != "stopped" { return reply }
        return Result(stop?.state ?? "launchFailed", cleanedUp: reply?.cleanedUp ?? (offset < payload.count))
    }

    private static func supervisorReply(_ supervisor: pid_t, socket: Int32) -> Result? {
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            switch observe(supervisor) {
            case .finished:
                guard reap(supervisor), let payload = receive(from: socket, deadline: deadline) else { return nil }
                return try? JSONDecoder().decode(Result.self, from: payload)
            case .failed:
                return nil
            case .running:
                if .now >= deadline {
                    // Keep waiting off the caller's path. Killing the supervisor could orphan its child.
                    DispatchQueue.global().async {
                        while waitpid(supervisor, nil, 0) == -1 && errno == EINTR {}
                    }
                    return nil
                }
                usleep(10_000)
            }
        }
    }

    private static func waitForChild(_ child: pid_t) -> Result {
        while true {
            switch observe(child) {
            case .finished(let info):
                if info.si_code == CLD_EXITED { return Result("exited", exitCode: Int(info.si_status)) }
                return Result("signalled", signal: Int(info.si_status))
            case .failed:
                return Result("launchFailed")
            case .running:
                if socketEvents(controlFD, for: POLLIN, timeout: 25) != 0 { return Result("stopped") }
            }
        }
    }

    private static func processPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(validatingUTF8: buffer)
    }

    private static func configureSocket(_ fd: Int32) -> Bool {
        var enabled: Int32 = 1
        return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
            && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private static func encode<T: Encodable>(_ value: T) -> Data? {
        guard var bytes = try? JSONEncoder().encode(value), bytes.count < frameLimit else { return nil }
        bytes.append(UInt8(ascii: "\n"))
        return bytes
    }

    private static func send(_ bytes: Data, to fd: Int32, deadline: ContinuousClock.Instant) -> Bool {
        var offset = 0
        while offset < bytes.count, waitForSocket(fd, events: POLLOUT, deadline: deadline) {
            guard write(bytes, offset: &offset, to: fd) else { return false }
        }
        return offset == bytes.count
    }

    private static func write(_ bytes: Data, offset: inout Int, to fd: Int32) -> Bool {
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress?.advanced(by: offset), $0.count - offset, 0)
            }
            if count > 0 { offset += count }
            else { return count < 0 && retryableSocketError }
        }
        return true
    }

    private static func receive(from fd: Int32, deadline: ContinuousClock.Instant) -> Data? {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while bytes.count < frameLimit, waitForSocket(fd, events: POLLIN, deadline: deadline) {
            let count = recv(fd, &buffer, min(buffer.count, frameLimit - bytes.count), 0)
            if count > 0 {
                let chunk = buffer.prefix(count)
                if let end = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                    guard end == count - 1 else { return nil }
                    bytes.append(contentsOf: chunk[..<end])
                    return bytes
                }
                bytes.append(contentsOf: chunk)
            } else if count == 0 || !retryableSocketError {
                return nil
            }
        }
        return nil
    }

    private static var retryableSocketError: Bool { errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK }

    private static func waitForSocket(_ fd: Int32, events: Int32, deadline: ContinuousClock.Instant) -> Bool {
        while .now < deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            let ready = socketEvents(fd, for: events, timeout: Int32(clamping: max(1, milliseconds)))
            if ready != 0 { return ready > 0 && ready & Int32(events) != 0 }
        }
        return false
    }

    private static func socketEvents(_ fd: Int32, for events: Int32, timeout: Int32) -> Int32 {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        let ready = poll(&descriptor, 1, timeout)
        if ready < 0 { return errno == EINTR ? 0 : -1 }
        return Int32(descriptor.revents)
    }

    private enum ChildState {
        case running
        case finished(siginfo_t)
        case failed
    }

    private static func observe(_ child: pid_t) -> ChildState {
        var info = siginfo_t()
        var result: Int32
        repeat {
            result = waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT)
        } while result == -1 && errno == EINTR
        guard result == 0 else { return .failed }
        return info.si_pid == child ? .finished(info) : .running
    }

    private static func cleanUp(_ child: pid_t) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(500)
        repeat {
            // Keep the leader waitable until after signalling, so its PID cannot be reused.
            let state = observe(child)
            if case .failed = state { return false }
            kill(-child, SIGKILL)
            if case .finished = state, groupHasExited(child) { return reap(child) }
            usleep(10_000)
        } while .now < deadline
        if case .finished = observe(child) { _ = reap(child) }
        return false
    }

    private static func groupHasExited(_ group: pid_t) -> Bool {
        // A group containing only zombies still exists. Check for live members before reaping the leader.
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, group]
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: 32)
        var size = processes.count * MemoryLayout<kinfo_proc>.stride
        let result = sysctl(&name, u_int(name.count), &processes, &size, nil, 0)
        guard result == 0 else { return false }
        return processes.prefix(size / MemoryLayout<kinfo_proc>.stride).allSatisfy { Int32($0.kp_proc.p_stat) == SZOMB }
    }

    private static func reap(_ child: pid_t) -> Bool {
        var result: pid_t
        repeat {
            result = waitpid(child, nil, WNOHANG)
        } while result == -1 && errno == EINTR
        return result == child
    }

    private final class Cancellation {
        private let queue: Int32
        private var previous: [(Int32, sigaction)] = []

        init?() {
            queue = kqueue()
            guard queue >= 0, fcntl(queue, F_SETFD, FD_CLOEXEC) != -1 else { return nil }
            for number in cancellationSignals {
                var registration = kevent(ident: UInt(number), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD),
                                          fflags: 0, data: 0, udata: nil)
                guard kevent(queue, &registration, 1, nil, 0, nil) == 0 else { return nil }
                var action = sigaction()
                action.__sigaction_u.__sa_handler = SIG_IGN
                var saved = sigaction()
                guard sigaction(number, &action, &saved) == 0 else { return nil }
                previous.append((number, saved))
            }
        }

        deinit {
            for (number, saved) in previous.reversed() {
                var action = saved
                sigaction(number, &action, nil)
            }
            if queue >= 0 { close(queue) }
        }

        func stopReason(deadline: ContinuousClock.Instant) -> Result? {
            event(timeout: .zero) ?? (.now >= deadline ? Result("timedOut") : nil)
        }

        func event(timeout: Duration) -> Result? {
            let duration = timeout.components
            var limit = timespec(tv_sec: Int(duration.seconds), tv_nsec: Int(duration.attoseconds / 1_000_000_000))
            var received = kevent()
            let result = kevent(queue, nil, 0, &received, 1, &limit)
            if result == -1 && errno == EINTR { return nil }
            if result < 0 || received.flags & UInt16(EV_ERROR) != 0 { return Result("launchFailed") }
            return result > 0 ? Result("cancelled") : nil
        }
    }
}
