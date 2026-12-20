import Darwin
import Foundation
import os

/// Sends one marked HTTPS GET through the live listener.
enum ClientProbeTransport {
    struct Result: Sendable, Equatable {
        let connection: String
        let exitCode: Int?
    }

    private static let executable = "/usr/bin/curl"
    private static let cancelled = Result(connection: "cancelled", exitCode: nil)
    private static let launchFailed = Result(connection: "launchFailed", exitCode: nil)

    static func run(origin: ClientSetup.Origin, listener: ProxyListenerConfiguration, certificatePEM: Data?,
                    probeID: UUID, marker: UUID, authorized: @escaping @Sendable () -> Bool) async -> Result {
        let cancellation = OSAllocatedUnfairLock(initialState: false)
        let permitted: @Sendable () -> Bool = {
            !cancellation.withLock { $0 } && authorized() && !cancellation.withLock { $0 }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: runBlocking(origin: origin, listener: listener,
                        certificatePEM: certificatePEM, probeID: probeID, marker: marker, authorized: permitted))
                }
            }
        } onCancel: {
            cancellation.withLock { $0 = true }
        }
    }

    private static func runBlocking(origin: ClientSetup.Origin, listener: ProxyListenerConfiguration, certificatePEM: Data?,
                                    probeID: UUID, marker: UUID, authorized: @escaping @Sendable () -> Bool) -> Result {
        guard authorized() else { return cancelled }
        // The public CA is pinned to an unnamed file for this invocation.
        var certificateFile: UnsafeMutablePointer<FILE>?
        defer { if let certificateFile { fclose(certificateFile) } }
        if let certificatePEM {
            guard let file = tmpfile() else { return launchFailed }
            certificateFile = file
            guard fcntl(fileno(file), F_SETFD, FD_CLOEXEC) == 0,
                  certificatePEM.withUnsafeBytes({ fwrite($0.baseAddress, 1, $0.count, file) }) == certificatePEM.count,
                  fseek(file, 0, SEEK_SET) == 0 else { return launchFailed }
        }

        let password: String? = if case .password(let value) = listener.access { value } else { nil }
        guard let relay = try? CLIClientRelay(origin: origin, listenerPort: listener.port, password: password,
                                             marker: marker, authorized: authorized) else { return launchFailed }
        defer { relay.stop() }

        var arguments = [
            "-q", "--silent", "--globoff", "--proto", "=https", "--http1.1", "--proxy-basic",
            "--request", "GET", "--max-time", "10", "--max-filesize", "1048576",
            "--header", "X-Mitten-Probe: \(probeID.uuidString)"
        ]
        if certificateFile != nil { arguments += ["--cacert", "/dev/fd/3"] }
        arguments += ["--", origin.url + "/"]

        let certificateFD = certificateFile.map { fileno($0) }
        guard authorized() else { return cancelled }
        guard let child = spawn(arguments: arguments, proxyURL: relay.proxyURL, certificateFD: certificateFD) else {
            return launchFailed
        }
        return waitForChild(child, relay: relay, authorized: authorized)
    }

    private static func spawn(arguments: [String], proxyURL: String, certificateFD: Int32?) -> pid_t? {
        // A waitable child reserves its PID until this worker reaps it.
        var action = sigaction()
        guard sigaction(SIGCHLD, nil, &action) == 0, action.sa_flags & SA_NOCLDWAIT == 0,
              unsafeBitCast(action.__sigaction_u.__sa_handler, to: UInt.self) != unsafeBitCast(SIG_IGN, to: UInt.self)
        else { return nil }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let certificateFD {
            let result = certificateFD == 3
                ? posix_spawn_file_actions_addinherit_np(&actions, certificateFD)
                : posix_spawn_file_actions_adddup2(&actions, certificateFD, 3)
            guard result == 0 else { return nil }
        }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 else { return nil }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
        guard posix_spawnattr_setflags(&attributes, Int16(flags)) == 0 else { return nil }

        var argv = ([executable] + arguments).map { strdup($0) }
        let proxy = strdup("HTTPS_PROXY=\(proxyURL)")
        defer {
            argv.forEach { free($0) }
            free(proxy)
        }
        guard !argv.contains(nil), let proxy else { return nil }
        argv.append(nil)
        var environment: [UnsafeMutablePointer<CChar>?] = [proxy, nil]
        var child: pid_t = 0
        guard posix_spawn(&child, executable, &actions, &attributes, &argv, &environment) == 0, child > 0 else {
            return nil
        }
        return child
    }

    private static func waitForChild(_ child: pid_t, relay: CLIClientRelay, authorized: () -> Bool) -> Result {
        let deadline = ContinuousClock.now + .seconds(11)
        while true {
            var status: Int32 = 0
            let result = waitpid(child, &status, WNOHANG)
            if result == child {
                guard authorized() else { return cancelled }
                let exitCode = status & 0x7f == 0 ? Int((status >> 8) & 0xff) : nil
                return Result(connection: relay.evidence, exitCode: exitCode)
            }
            if result < 0 {
                if errno == EINTR { continue }
                return launchFailed
            }
            let permitted = authorized()
            if !permitted || .now >= deadline {
                relay.stop()
                kill(child, SIGKILL)
                while waitpid(child, nil, 0) < 0 && errno == EINTR {}
                return permitted ? Result(connection: relay.evidence, exitCode: nil) : cancelled
            }
            usleep(25_000)
        }
    }
}
