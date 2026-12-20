import AppKit
import Darwin
import Foundation

/// Hands a short-lived proxy URL to one Terminal shell. The URL never goes on disk or in an argument.
/// The private socket and the shell environment are scoped to the signed-in macOS account.
@MainActor
final class ConfiguredTerminalLaunch {
    enum Failure: Error {
        case invalidConfiguration, unavailable, didNotStart
    }

    typealias Launch = @MainActor (URL, @escaping @Sendable (Bool) -> Void) -> Void

    private let directory: URL
    private let command: URL
    private let socket: URL
    private let launch: Launch
    private let timeout: Duration
    private var lease: FileHandle?
    private var listener: FileHandle?
    private var watcher: FileHandle?
    private var proxyURL: String?
    private var requestedOpen = false
    private var launchFailed = false
    private var shellStarted = false

    convenience init(origin: ClientSetup.Origin, proxyURL: String, certificatePEM: Data) throws {
        try self.init(origin: origin, proxyURL: proxyURL, certificatePEM: certificatePEM, launch: Self.openTerminal)
    }

    init(origin: ClientSetup.Origin, proxyURL: String, certificatePEM: Data,
         timeout: Duration = .seconds(8), launch: @escaping Launch) throws {
        guard Self.validProxyURL(proxyURL), !certificatePEM.isEmpty else { throw Failure.invalidConfiguration }
        let root = Self.scratchRoot
        try PrivateFS.ensurePrivateDirectory(root, create: true, repairMode: false)
        Self.reapStaleRuns()
        let path = try PrivateFS.makeTempDirectory(prefix: "\(root.lastPathComponent)/run")
        directory = URL(fileURLWithPath: path, isDirectory: true)
        command = directory.appending(path: "Mitten Terminal.command")
        socket = directory.appending(path: "handoff.sock")
        self.launch = launch
        self.timeout = timeout
        self.proxyURL = proxyURL
        do {
            lease = try PrivateFS.createExclusive(directory.appending(path: "owner.lock").path, flags: O_WRONLY | O_EXLOCK)
            let certificate = directory.appending(path: "mitten-ca.pem")
            try PrivateFS.writeExclusive(certificatePEM, to: certificate.path)
            let script = Self.script(origin: origin.url, socket: socket.path, certificate: certificate.path)
            let executable = try PrivateFS.createExclusive(command.path)
            try executable.write(contentsOf: Data(script.utf8))
            guard fchmod(executable.fileDescriptor, 0o700) == 0 else { throw POSIXError.current }
            try executable.close()
            listener = try Self.makeListener(at: socket.path)
        } catch {
            Self.removeScratch(directory)
            throw error
        }
    }

    deinit {
        if lease != nil { Self.removeScratch(directory) }
    }

    func open() async throws {
        guard !requestedOpen, listener != nil else { throw Failure.unavailable }
        requestedOpen = true
        let deadline = ContinuousClock.now + timeout
        launch(command) { [weak self] opened in
            guard !opened else { return }
            Task { @MainActor in self?.launchFailed = true }
        }
        do {
            repeat {
                try Task.checkCancellation()
                guard lease != nil, !launchFailed else { throw Failure.unavailable }
                try handOffIfReady()
                if let event = try nextProcessEvent() {
                    guard event & NOTE_EXIT == 0 else { throw Failure.didNotStart }
                    if event & UInt32(NOTE_EXEC) != 0 {
                        shellStarted = true
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            throw Failure.didNotStart
        } catch {
            close()
            throw error
        }
    }

    var isRunning: Bool {
        guard shellStarted, watcher != nil else { return false }
        do {
            if let event = try nextProcessEvent(), event & NOTE_EXIT != 0 { close() }
        } catch {
            close()
        }
        return watcher != nil
    }

    /// Revocation is owned by the caller's relay. Leave Terminal and the user's shell alone.
    func close() {
        proxyURL = nil
        listener = nil
        watcher = nil
        guard lease != nil else { return }
        Self.removeScratch(directory)
        lease = nil
    }

    private func handOffIfReady() throws {
        guard let listener, let proxyURL else { return }
        let fd = accept(listener.fileDescriptor, nil, nil)
        guard fd >= 0 else {
            if errno == EAGAIN || errno == EINTR { return }
            throw POSIXError.current
        }
        defer { Darwin.close(fd) }
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), let pid = UnixSocket.peerPID(fd),
              Self.isSystemZsh(pid) else { return }
        var enabled: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw POSIXError.current
        }
        // Register before releasing the URL. The same PID execs the interactive shell.
        let process = try Self.watchProcess(pid)
        try writeAll(fd, Data((proxyURL + "\n").utf8))
        watcher = process
        self.proxyURL = nil
        self.listener = nil
        _ = unlink(socket.path)
        _ = unlink(command.path)
    }

    private static func isSystemZsh(_ pid: pid_t) -> Bool {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path) == "/bin/zsh"
    }

    private static func watchProcess(_ pid: pid_t) throws -> FileHandle {
        let fd = kqueue()
        guard fd >= 0 else { throw POSIXError.current }
        let queue = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var registration = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_CLEAR),
                                  fflags: NOTE_EXIT | UInt32(NOTE_EXEC), data: 0, udata: nil)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, kevent(fd, &registration, 1, nil, 0, nil) == 0 else {
            throw POSIXError.current
        }
        return queue
    }

    private func nextProcessEvent() throws -> UInt32? {
        guard let watcher else { return nil }
        var event = kevent()
        var immediately = timespec()
        let count = kevent(watcher.fileDescriptor, nil, 0, &event, 1, &immediately)
        if count == 0 || (count < 0 && errno == EINTR) { return nil }
        guard count > 0, event.flags & UInt16(EV_ERROR) == 0 else { throw Failure.unavailable }
        return event.fflags
    }

    private static func makeListener(at path: String) throws -> FileHandle {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError.current }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              UnixSocket.withAddress(path, { bind(fd, $0, $1) }) == 0, listen(fd, 1) == 0 else {
            throw POSIXError.current
        }
        return handle
    }

    private static var scratchRoot: URL {
        URL(fileURLWithPath: "/tmp/mitten-client-terminal.\(getuid())", isDirectory: true)
    }

    /// A crashed app can leave a public certificate and, before handoff, a launcher and socket path.
    /// The lock protects other live Mitten instances sharing this per-user scratch directory.
    static func reapStaleRuns() {
        let root = scratchRoot
        guard (try? PrivateFS.ensurePrivateDirectory(root, create: false, repairMode: false)) != nil,
              let runs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for run in runs where run.lastPathComponent.wholeMatch(of: #/run\.[a-zA-Z0-9]{8}/#) != nil {
            guard (try? PrivateFS.ensurePrivateDirectory(run, create: false, repairMode: false)) != nil else { continue }
            let fd = Darwin.open(run.appending(path: "owner.lock").path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK)
            guard fd >= 0 else {
                if errno == ENOENT, let created = try? run.resourceValues(forKeys: [.creationDateKey]).creationDate,
                   created.timeIntervalSinceNow < -60 {
                    // Only an empty directory can be left before the lock is created.
                    _ = rmdir(run.path)
                }
                continue
            }
            removeScratch(run)
            Darwin.close(fd)
        }
    }

    private nonisolated static func removeScratch(_ directory: URL) {
        let files = ["Mitten Terminal.command": S_IFREG, "mitten-ca.pem": S_IFREG,
                     "handoff.sock": S_IFSOCK, "owner.lock": S_IFREG]
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        var paths: [String: String] = [:]
        for name in names {
            guard let type = files[name] else { return }
            let path = directory.appending(path: name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == type else { return }
            paths[name] = path
        }
        // Preserve recovery through the lease if the app crashes halfway through cleanup.
        let leasePath = paths.removeValue(forKey: "owner.lock")
        for path in paths.values {
            guard unlink(path) == 0 || errno == ENOENT else { return }
        }
        if let leasePath { _ = unlink(leasePath) }
        _ = rmdir(directory.path)
    }

    private static func validProxyURL(_ value: String) -> Bool {
        guard let match = value.wholeMatch(of: #/http:\/\/mitten:[a-zA-Z0-9_-]{32}@127\.0\.0\.1:([1-9][0-9]{0,4})/#) else { return false }
        return UInt16(match.1) != nil
    }

    private static func openTerminal(_ command: URL, completion: @escaping @Sendable (Bool) -> Void) {
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
        NSWorkspace.shared.open([command], withApplicationAt: terminal, configuration: .init()) { app, error in
            completion(app != nil && error == nil)
        }
    }

    private static func script(origin: String, socket: String, certificate: String) -> String {
        let setup = #"""
        unsetopt XTRACE VERBOSE
        unavailable() {
            print -u2 -r -- 'Mitten could not configure this terminal. Open a new configured terminal from Client Setup.'
            exit 1
        }
        typeset -U path
        path=("${(@M)path:#/*}" "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin /usr/bin /bin /usr/sbin /sbin)
        cd -- "$HOME" || unavailable
        zmodload zsh/net/socket || unavailable
        zsocket \#(quote(socket)) 2>/dev/null || unavailable
        read -r -u "$REPLY" -t 8 HTTPS_PROXY || unavailable
        exec {REPLY}>&-
        export HTTPS_PROXY NO_PROXY='' NODE_USE_ENV_PROXY=1
        export CURL_CA_BUNDLE=\#(quote(certificate)) NODE_EXTRA_CA_CERTS=\#(quote(certificate))
        printf 'Mitten configured Terminal for %s\n' \#(quote(origin))
        print -r -- 'Use curl -q or a Node.js version with built-in fetch proxy support.'
        print -r -- 'Type exit or close this window when you are done.'
        exec /bin/zsh -f -i
        """#
        return #"""
        #!/bin/zsh -f
        unsetopt XTRACE VERBOSE
        exec /usr/bin/env -i HOME="$HOME" PATH="$PATH" TERM="${TERM:-xterm-256color}" \
            TMPDIR="${TMPDIR:-/tmp}" LANG="${LANG:-en_US.UTF-8}" /bin/zsh -f -c \#(quote(setup))

        """#
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
