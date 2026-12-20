import Darwin
import Foundation

struct OrbStackCleanupIssue: LocalizedError {
    let owner: String
    var errorDescription: String? { "Could not confirm removal of OrbStack relay \(owner). Mitten will retry on the next Compose session." }
}

/// Keep ownership on the record inode from before create through confirmed removal.
final class OrbStackReceiptLock: @unchecked Sendable {
    let url: URL
    let handle: FileHandle

    init?(url: URL, creating: Bool = false) {
        let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (creating ? O_CREAT | O_EXCL : 0)
        let fd = Darwin.open(url.path, flags, 0o600)
        guard fd >= 0 else { return nil }
        var opened = stat()
        var current = stat()
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, fstat(fd, &opened) == 0,
              opened.st_mode & S_IFMT == S_IFREG, opened.st_mode & 0o777 == 0o600, opened.st_uid == getuid(),
              lstat(url.path, &current) == 0, (opened.st_dev, opened.st_ino) == (current.st_dev, current.st_ino) else {
            Darwin.close(fd)
            return nil
        }
        self.url = url
        self.handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// The explicit session owns this one container and its stdin lease. Docker settings belong to the user.
final class OrbStackRelay: @unchecked Sendable {
    struct Route: Encodable, Sendable {
        let host: String
        let socket: String
        let container: String
        let owner: String
        let network: String
        let gateway: String
        let address: String
    }

    struct Receipt: Codable {
        let owner: String
        var id: String?

        func storeOwner(in lock: OrbStackReceiptLock) throws {
            try lock.handle.write(contentsOf: JSONEncoder().encode(self))
            try lock.handle.synchronize()
        }

        static func appendConfirmedID(_ id: String, to lock: OrbStackReceiptLock) throws {
            // Keep the locked inode and the intact owner record if this write is interrupted.
            try lock.handle.write(contentsOf: Data("\n\(id)".utf8))
            try lock.handle.synchronize()
        }

        static func load(from lock: OrbStackReceiptLock) throws -> Self? {
            guard let data = try lock.handle.read(upToCount: 257), data.count <= 256 else { return nil }
            let separator = data.firstIndex(of: 10) ?? data.endIndex
            var receipt = try JSONDecoder().decode(Self.self, from: data.prefix(upTo: separator))
            guard receipt.owner == lock.url.lastPathComponent, receipt.id.map(OrbStackRelay.isID) != false else { return nil }
            if separator < data.endIndex {
                let confirmed = String(decoding: data.suffix(from: separator + 1), as: UTF8.self)
                if OrbStackRelay.isID(confirmed) { receipt.id = confirmed }
            }
            return receipt
        }
    }

    /// The daemon answered without creating the relay, or curl never reached it: no container can exist.
    struct CreateRejected: Error {
        let issue: CertificateIssue
    }

    private struct Docker {
        let socket: String
        let config: URL
        let directory: URL

        static let executable = URL(fileURLWithPath: "/Applications/OrbStack.app/Contents/MacOS/xbin/docker")

        func process(_ arguments: [String], context: Bool = false) -> Process {
            let child = Process()
            child.executableURL = Self.executable
            child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin"]
            let prefix = context ? ["--context", "orbstack"] : ["--config", config.path, "--host", "unix://\(socket)"]
            child.arguments = prefix + arguments
            child.standardInput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            return child
        }

        /// A timeout is different from a completed Docker error, especially for create.
        func call(_ arguments: [String], context: Bool = false) throws -> (Int32, Data) {
            try execute(process(arguments, context: context))
        }

        private func execute(_ child: Process) throws -> (Int32, Data) {
            let url = directory.appending(path: UUID().uuidString)
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CertificateIssue("Could not stage the OrbStack command output.")
            }
            defer { try? FileManager.default.removeItem(at: url) }
            let output = try FileHandle(forUpdating: url)
            defer { try? output.close() }
            child.standardOutput = output
            try child.run()
            waitUntil(.now + .seconds(5), interval: .milliseconds(20)) { !child.isRunning }
            if child.isRunning {
                Darwin.kill(child.processIdentifier, SIGKILL)
                throw CertificateIssue("The private OrbStack Docker endpoint timed out.")
            }
            try output.seek(toOffset: 0)
            let data = try output.read(upToCount: 256 * 1024 + 1) ?? Data()
            guard data.count <= 256 * 1024 else { throw CertificateIssue("The OrbStack response was too large.") }
            return (child.terminationStatus, data)
        }

        /// No pull API is invoked. An explicit daemon rejection differs from losing the create response.
        func create(owner: String, network: String) throws -> String {
            let payload: [String: Any] = [
                "Image": OrbStackRelay.image, "Labels": [OrbStackRelay.ownerKey: owner],
                "AttachStdin": true, "AttachStdout": true, "OpenStdin": true, "StdinOnce": true,
                "User": "65534:65534", "Entrypoint": ["python"], "Cmd": ["-I", "-u", "-c", OrbStackRelay.lease],
                "HostConfig": ["AutoRemove": true, "ReadonlyRootfs": true, "CapDrop": ["ALL"],
                               "SecurityOpt": ["no-new-privileges"], "Dns": ["127.0.0.1"], "NetworkMode": network]
            ]
            let source = directory.appending(path: "relay-create.json")
            try PrivateFS.writeExclusive(JSONSerialization.data(withJSONObject: payload), to: source.path)
            defer { try? FileManager.default.removeItem(at: source) }
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            child.environment = ["PATH": "/usr/bin:/bin"]
            child.arguments = ["-q", "--silent", "--noproxy", "*", "--unix-socket", socket, "--max-time", "4",
                               "--header", "Content-Type: application/json", "--data-binary", "@\(source.path)",
                               "--write-out", "\n%{http_code}", "http://docker/v1.47/containers/create?name=\(owner)"]
            child.standardInput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            let (status, data) = try execute(child)
            return try OrbStackRelay.createdID(status: status, output: data)
        }

        func inspect(_ kind: String, _ id: String) throws -> [String: Any] {
            let (status, data) = try call([kind, "inspect", id])
            guard status == 0, let objects = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  objects.count == 1, let entry = objects.first else {
                throw CertificateIssue("Could not inspect the selected OrbStack \(kind).")
            }
            return entry
        }

        func owned(_ receipt: Receipt) throws -> String? {
            let filter = receipt.id.map { ["--filter", "id=\($0)"] } ??
                ["--filter", "name=^/\(receipt.owner)$", "--filter", "label=\(OrbStackRelay.ownerKey)=\(receipt.owner)"]
            let (status, bytes) = try call(["container", "ls", "--all", "--no-trunc", "--format", "{{.ID}}"] + filter)
            guard status == 0 else { throw CertificateIssue("Could not confirm OrbStack relay cleanup.") }
            let id = OrbStackRelay.text(bytes)
            if id.isEmpty { return nil }
            guard OrbStackRelay.isID(id), receipt.id == nil || receipt.id == id,
                  OrbStackRelay.isOwned(try inspect("container", id), id: id, owner: receipt.owner) else {
                throw CertificateIssue("The OrbStack relay identity could not be confirmed.")
            }
            return id
        }
    }

    static let image = "python:3.13-slim@sha256:168d3a5d10f2152f8e8d77b6843ac82c22a846cfefeef7afdf9aa630404e82a7"
    private static let ownerKey = "dev.mitten.orbstack.session"
    private static let lease = """
    import os, select, sys
    print('ready', flush=True)
    while select.select([0], [], [], 15)[0] and os.read(0, 4096):
        pass
    """

    let route: Route
    private let docker: Docker
    private let receiptLock: OrbStackReceiptLock
    private let child: Process
    private let input: FileHandle
    private let queue = DispatchQueue(label: "Mitten.OrbStackLease")
    private let timer: DispatchSourceTimer
    private var closed = false

    var isAlive: Bool { queue.sync { !closed && child.isRunning } }

    private init(route: Route, docker: Docker, receiptLock: OrbStackReceiptLock, child: Process, input: FileHandle) {
        self.route = route
        self.docker = docker
        self.receiptLock = receiptLock
        self.child = child
        self.input = input
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(4))
        timer.setEventHandler { [weak self] in
            guard let self, !closed else { return }
            var heartbeat: UInt8 = 10
            if Darwin.write(input.fileDescriptor, &heartbeat, 1) != 1 { closeOnQueue() }
        }
        timer.resume()
    }

    func close() { queue.sync { closeOnQueue() } }

    private func closeOnQueue() {
        guard !closed else { return }
        closed = true
        timer.cancel()
        try? input.close()
    }

    /// Called away from the main actor after the engine's event delivery has settled.
    func remove() -> Bool {
        close()
        defer { try? receiptLock.handle.close() }
        waitUntil(.now + .seconds(2), interval: .milliseconds(30)) { !child.isRunning }
        if child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
        return Self.reconcile(docker, .init(owner: route.owner, id: route.container), receiptLock.url)
    }

    static func prepare(networkID: String, host: String, in directory: URL) throws -> OrbStackRelay {
        let files = FileManager.default
        let socket = files.homeDirectoryForCurrentUser.appending(path: ".orbstack/run/docker.sock").path
        var socketInfo = stat()
        guard files.isExecutableFile(atPath: Docker.executable.path), lstat(socket, &socketInfo) == 0,
              socketInfo.st_mode & S_IFMT == S_IFSOCK, socketInfo.st_uid == getuid() else {
            throw CertificateIssue("Start OrbStack before opening a Compose session.")
        }
        let config = directory.appending(path: "docker", directoryHint: .isDirectory)
        try files.createDirectory(at: config, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let docker = Docker(socket: socket, config: config, directory: directory)
        let (contextStatus, context) = try docker.call(["context", "inspect", "orbstack", "--format", "{{(index .Endpoints \"docker\").Host}}"], context: true)
        let (infoStatus, osName) = try docker.call(["info", "--format", "{{.OperatingSystem}}"])
        guard contextStatus == 0, text(context) == "unix://\(socket)", infoStatus == 0, text(osName) == "OrbStack" else {
            throw CertificateIssue("The orbstack context must identify OrbStack’s private socket.")
        }
        let bridge = try docker.inspect("network", networkID)
        guard bridge["Id"] as? String == networkID, bridge["Driver"] as? String == "bridge",
              bridge["Scope"] as? String == "local", bridge["EnableIPv6"] as? Bool == false,
              let labels = bridge["Labels"] as? [String: String], labels["com.docker.compose.project"]?.isEmpty == false,
              let ipam = bridge["IPAM"] as? [String: Any], let networks = ipam["Config"] as? [[String: String]],
              networks.count == 1, let subnet = networks[0]["Subnet"], let gateway = networks[0]["Gateway"],
              let prefix = IPv4Prefix(subnet), prefix.contains(gateway) else {
            throw CertificateIssue("Choose a private IPv4 Compose bridge by its full network ID.")
        }
        let (imageStatus, _) = try docker.call(["image", "inspect", "--format", "{{.Id}}", image])
        guard imageStatus == 0 else {
            throw CertificateIssue("Preload Mitten’s pinned relay image in OrbStack before starting.")
        }

        let receipts = URL(fileURLWithPath: "/private/tmp/mitten-orbstack-receipts-\(getuid())", isDirectory: true)
        try PrivateFS.ensurePrivateDirectory(receipts, create: true, repairMode: false)
        retryReceipts(docker, in: receipts)
        try Task.checkCancellation()
        let owner = "mitten-orb-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let receiptFile = receipts.appending(path: owner)
        var receipt = Receipt(owner: owner, id: nil)
        guard let receiptLock = OrbStackReceiptLock(url: receiptFile, creating: true) else {
            throw CertificateIssue("Could not acquire ownership for the OrbStack relay.")
        }
        do {
            try receipt.storeOwner(in: receiptLock)
        } catch {
            try? files.removeItem(at: receiptFile)
            throw error
        }
        var attach: Process?
        var attachInput: FileHandle?
        do {
            let id = try docker.create(owner: owner, network: networkID)
            receipt.id = id
            try Receipt.appendConfirmedID(id, to: receiptLock)
            guard isOwned(try docker.inspect("container", id), id: id, owner: owner) else {
                throw CertificateIssue("OrbStack did not create the expected relay.")
            }
            try Task.checkCancellation()
            let child = docker.process(["container", "start", "--attach", "--interactive", id])
            let input = Pipe()
            let outputPath = directory.appending(path: "relay.ready")
            try PrivateFS.writeExclusive(Data(), to: outputPath.path)
            let output = try FileHandle(forWritingTo: outputPath)
            defer { try? output.close() }
            let writer = input.fileHandleForWriting
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0,
                  fcntl(writer.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
            attachInput = writer
            child.standardInput = input
            child.standardOutput = output
            try child.run()
            attach = child
            try waitUntil(.now + .seconds(6), interval: .milliseconds(30)) {
                guard child.isRunning, try Data(contentsOf: outputPath) != Data("ready\n".utf8) else { return true }
                try Task.checkCancellation()
                return false
            }
            let live = try docker.inspect("container", id)
            guard child.isRunning, try Data(contentsOf: outputPath) == Data("ready\n".utf8),
                  isOwned(live, id: id, owner: owner), (live["State"] as? [String: Any])?["Running"] as? Bool == true,
                  let settings = live["NetworkSettings"] as? [String: Any], let attachments = settings["Networks"] as? [String: [String: Any]],
                  attachments.count == 1, let link = attachments.values.first, link["NetworkID"] as? String == networkID,
                  let address = link["IPAddress"] as? String, prefix.contains(address, excluding: gateway),
                  let config = live["Config"] as? [String: Any], let environment = config["Env"] as? [String],
                  config["Image"] as? String == image,
                  environment.allSatisfy({ !$0.split(separator: "=", maxSplits: 1)[0].uppercased().hasSuffix("_PROXY") }),
                  let hostConfig = live["HostConfig"] as? [String: Any],
                  hostConfig["Dns"] as? [String] == ["127.0.0.1"], hostConfig["PublishAllPorts"] as? Bool == false,
                  (hostConfig["PortBindings"] as? [String: Any] ?? [:]).isEmpty else {
                throw CertificateIssue("The OrbStack relay did not become ready on the selected network.")
            }
            try Task.checkCancellation()
            return OrbStackRelay(route: .init(host: host, socket: socket, container: id, owner: owner,
                                              network: subnet, gateway: gateway, address: address),
                                 docker: docker, receiptLock: receiptLock, child: child, input: writer)
        } catch let rejected as CreateRejected {
            try? files.removeItem(at: receiptFile)
            throw rejected.issue
        } catch {
            try? attachInput?.close()
            if let attach, attach.isRunning { Darwin.kill(attach.processIdentifier, SIGKILL) }
            if !reconcile(docker, receipt, receiptFile) {
                throw OrbStackCleanupIssue(owner: owner)
            }
            throw error
        }
    }

    private static func reconcile(_ docker: Docker, _ receipt: Receipt, _ file: URL) -> Bool {
        let removed = reconcileOwned(known: receipt.id != nil, lookup: { try docker.owned(receipt) }, remove: { id in
            _ = try docker.call(["container", "rm", "--force", id])
        }, pause: { Thread.sleep(forTimeInterval: 0.2) })
        if removed { try? FileManager.default.removeItem(at: file) }
        return removed
    }

    static func reconcileOwned(known: Bool, lookup: () throws -> String?, remove: (String) throws -> Void, pause: () -> Void) -> Bool {
        for attempt in 0..<4 {
            do {
                if let id = try lookup() {
                    try remove(id)
                    if try lookup() == nil { return true }
                } else if known {
                    return true
                }
            } catch { return false }
            if attempt < 3 { pause() }
        }
        return false
    }

    static func retryAbandonedReceipts(in directory: URL, _ retry: (OrbStackReceiptLock) -> Bool) {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let candidates = files.map { url in
            (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { ($0.1, $0.0.lastPathComponent) < ($1.1, $1.0.lastPathComponent) }
        var attempted = 0
        for (file, _) in candidates {
            if attempted == 4 { break }
            guard file.lastPathComponent.range(of: #"^mitten-orb-[a-f0-9]{32}$"#, options: .regularExpression) != nil,
                  let lock = OrbStackReceiptLock(url: file), retry(lock) else { continue }
            attempted += 1
            // Keep an unresolved receipt but give older records first chance next time.
            withExtendedLifetime(lock) {
                try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            }
        }
    }

    private static func retryReceipts(_ docker: Docker, in directory: URL) {
        retryAbandonedReceipts(in: directory) { lock in
            guard let record = try? Receipt.load(from: lock) else { return false }
            _ = reconcile(docker, record, lock.url)
            return true
        }
    }

    private static func isOwned(_ info: [String: Any], id: String, owner: String) -> Bool {
        let config = info["Config"] as? [String: Any]
        let labels = config?["Labels"] as? [String: String]
        return info["Id"] as? String == id && info["Name"] as? String == "/\(owner)" && labels?[ownerKey] == owner
    }

    /// The relay ID from curl's exit status and its output: the body, a newline, then the HTTP status.
    /// A lost or unreadable answer may still leave a container, so only a definite one is CreateRejected.
    static func createdID(status: Int32, output data: Data) throws -> String {
        // curl exit 7: it could not connect, so the daemon never saw the request.
        if status == 7 { throw CreateRejected(issue: CertificateIssue("Could not connect to OrbStack’s Docker endpoint to create the session relay.")) }
        guard status == 0, let separator = data.lastIndex(of: 10),
              let code = Int(text(data.suffix(from: separator + 1))), (100...599).contains(code) else {
            throw CertificateIssue("OrbStack did not confirm relay creation.")
        }
        if (400...499).contains(code) { throw CreateRejected(issue: CertificateIssue("OrbStack refused to create the session relay on that network.")) }
        guard (200...299).contains(code) else {
            throw CreateRejected(issue: CertificateIssue("OrbStack could not create the session relay (HTTP \(code))."))
        }
        guard code == 201, let response = try JSONSerialization.jsonObject(with: data.prefix(upTo: separator)) as? [String: Any],
              let id = response["Id"] as? String, isID(id) else {
            throw CertificateIssue("OrbStack did not report the relay ID.")
        }
        return id
    }

    static func isID(_ value: String) -> Bool {
        value.isLowercaseSHA256
    }

    private static func text(_ bytes: Data) -> String {
        String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct IPv4Prefix {
        let base: UInt32
        let mask: UInt32

        init?(_ value: String) {
            let fields = value.split(separator: "/", omittingEmptySubsequences: false)
            guard fields.count == 2, let address = Self.ip(String(fields[0])), let width = Int(fields[1]),
                  (8...30).contains(width) else { return nil }
            let mask = UInt32.max << (32 - width)
            guard address & mask == address, address >> 24 == 10 ||
                    (width >= 12 && address >> 20 == 0xAC1) || (width >= 16 && address >> 16 == 0xC0A8) else { return nil }
            self.base = address
            self.mask = mask
        }

        func contains(_ value: String, excluding gateway: String? = nil) -> Bool {
            guard let address = Self.ip(value), address & mask == base else { return false }
            return address != base && address != (base | ~mask) && value != gateway
        }

        static func ip(_ value: String) -> UInt32? {
            var address = in_addr()
            return inet_pton(AF_INET, value, &address) == 1 ? UInt32(bigEndian: address.s_addr) : nil
        }
    }
}
