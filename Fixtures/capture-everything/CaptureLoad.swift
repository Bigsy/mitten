// CaptureLoad: capture everything's controlled HTTPS workload,
// moved from the spike's MittenLoad.
//
// One long-lived process. It trusts only the anchors it is given (the origin's CA, and for interception
// runs Mitten's public CA), so a decrypting engine fails the tunnelled runs, and it records the SHA-256 of
// every server leaf it accepts. With --requests it also writes one line per request: its marker, the local
// port and remote address from URLSessionTaskTransactionMetrics, the status, bytes, the body's SHA-256 and
// the leaf, for the attribution join against the origin's source ports and the engine's upstream addresses.
//
//   CaptureLoad --fifo PATH --results PATH --base https://origin.mitten.test:8443 --ca A.pem [--ca B.pem] [--requests PATH]
//   echo "bulk RUN PARALLEL MIB" > PATH        PARALLEL downloads of MIB MiB, each on its own connection
//   echo "small RUN COUNT CONCURRENCY CLOSE" > PATH   small GETs; CLOSE 1 opens a connection per request
//   echo "quit" > PATH
import CryptoKit
import Foundation
import Security

final class Collector: NSObject, URLSessionDataDelegate {
    struct TaskState {
        var started: Date
        var bytes = 0
        var status = 0
        var done: (() -> Void)?
        var marker = ""
        var digest = SHA256()
        var localPort: Int?
        var remote: String?
        var leaf: String?
        var networkProtocol: String?
        var reused: Bool?
    }
    var requestLog: ((([String: Any])) -> Void)?
    let anchors: [SecCertificate]
    private let lock = NSLock()
    private var tasks: [Int: TaskState] = [:]
    private(set) var leaves: [String: Int] = [:]
    private(set) var trustFailures = 0
    private(set) var errors: [String: Int] = [:]
    private(set) var latencies: [Double] = []
    private(set) var connects: [Double] = []
    private(set) var handshakes: [Double] = []
    private(set) var reused = 0
    private(set) var bytes = 0
    private(set) var statuses: [Int: Int] = [:]

    init(anchors: [SecCertificate]) { self.anchors = anchors }

    func begin(_ task: URLSessionTask, marker: String = "", done: @escaping () -> Void) {
        lock.withLock { tasks[task.taskIdentifier] = TaskState(started: Date(), done: done, marker: marker) }
        task.resume()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
        accept(trust, taskID: nil) ? completionHandler(.useCredential, URLCredential(trust: trust)) : completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
        accept(trust, taskID: task.taskIdentifier) ? completionHandler(.useCredential, URLCredential(trust: trust)) : completionHandler(.cancelAuthenticationChallenge, nil)
    }

    private func accept(_ trust: SecTrust, taskID: Int?) -> Bool {
        SecTrustSetAnchorCertificates(trust, anchors as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        var error: CFError?
        let ok = SecTrustEvaluateWithError(trust, &error)
        let chain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        let leaf = chain.first.map { SHA256.hash(data: SecCertificateCopyData($0) as Data).map { String(format: "%02x", $0) }.joined() } ?? "none"
        lock.withLock {
            if ok { leaves[leaf, default: 0] += 1 } else { trustFailures += 1; leaves["rejected:" + leaf, default: 0] += 1 }
            if let taskID { tasks[taskID]?.leaf = ok ? leaf : "rejected:" + leaf }
        }
        return ok
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        lock.withLock { tasks[dataTask.taskIdentifier]?.status = status }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            tasks[dataTask.taskIdentifier]?.bytes += data.count
            tasks[dataTask.taskIdentifier]?.digest.update(data: data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let transaction = metrics.transactionMetrics.last else { return }
        lock.withLock {
            tasks[task.taskIdentifier]?.localPort = transaction.localPort
            if let address = transaction.remoteAddress {
                tasks[task.taskIdentifier]?.remote = address + (transaction.remotePort.map { ":\($0)" } ?? "")
            }
            tasks[task.taskIdentifier]?.networkProtocol = transaction.networkProtocolName
            tasks[task.taskIdentifier]?.reused = transaction.isReusedConnection
            if transaction.isReusedConnection { reused += 1 }
            if let start = transaction.connectStartDate, let end = transaction.secureConnectionStartDate ?? transaction.connectEndDate {
                connects.append(end.timeIntervalSince(start) * 1000)
            }
            if let start = transaction.secureConnectionStartDate, let end = transaction.secureConnectionEndDate {
                handshakes.append(end.timeIntervalSince(start) * 1000)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let done: (() -> Void)? = lock.withLock {
            guard let state = tasks.removeValue(forKey: task.taskIdentifier) else { return nil }
            latencies.append(Date().timeIntervalSince(state.started) * 1000)
            bytes += state.bytes
            if let error { errors[(error as NSError).domain + " " + String((error as NSError).code), default: 0] += 1 }
            else { statuses[state.status, default: 0] += 1 }
            var line: [String: Any] = ["marker": state.marker, "status": state.status, "bytes": state.bytes,
                                       "ms": (Date().timeIntervalSince(state.started) * 10000).rounded() / 10,
                                       "sha256": state.digest.finalize().map { String(format: "%02x", $0) }.joined()]
            if let port = state.localPort { line["localPort"] = port }
            if let remote = state.remote { line["remote"] = remote }
            if let leaf = state.leaf { line["leaf"] = leaf }
            if let networkProtocol = state.networkProtocol { line["protocol"] = networkProtocol }
            if let reused = state.reused { line["reusedConnection"] = reused }
            if let error { line["error"] = (error as NSError).domain + " " + String((error as NSError).code) }
            requestLog?(line)
            return state.done
        }
        done?()
    }

    func summary() -> [String: Any] {
        lock.withLock {
            func pct(_ values: [Double], _ p: Double) -> Double? {
                guard !values.isEmpty else { return nil }
                let sorted = values.sorted()
                return (sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] * 10).rounded() / 10
            }
            return ["leaves": leaves, "trustFailures": trustFailures, "errors": errors, "statuses": statuses.map { "\($0.key):\($0.value)" },
                    "latencyMs": ["p50": pct(latencies, 0.5) as Any, "p95": pct(latencies, 0.95) as Any, "p99": pct(latencies, 0.99) as Any],
                    "connectMs": ["p50": pct(connects, 0.5) as Any, "p95": pct(connects, 0.95) as Any, "n": connects.count],
                    "tlsMs": ["p50": pct(handshakes, 0.5) as Any, "p95": pct(handshakes, 0.95) as Any, "n": handshakes.count],
                    "reusedConnections": reused, "bytes": bytes]
        }
    }
}

func anchor(_ path: String) -> SecCertificate {
    let pem = try! String(contentsOfFile: path, encoding: .utf8)
    let body = pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
    return SecCertificateCreateWithData(nil, Data(base64Encoded: body)! as CFData)!
}

var arguments: [String: [String]] = [:]
var index = 1
while index + 1 < CommandLine.arguments.count {
    arguments[CommandLine.arguments[index], default: []].append(CommandLine.arguments[index + 1])
    index += 2
}
guard let fifo = arguments["--fifo"]?.first, let resultsPath = arguments["--results"]?.first,
      let base = arguments["--base"]?.first, let caPaths = arguments["--ca"] else {
    FileHandle.standardError.write(Data("usage: CaptureLoad --fifo PATH --results PATH --base URL --ca PEM [--ca PEM] [--requests PATH]\n".utf8))
    exit(2)
}
let anchors = caPaths.map(anchor)
if !FileManager.default.fileExists(atPath: resultsPath) { FileManager.default.createFile(atPath: resultsPath, contents: nil) }
let results = FileHandle(forWritingAtPath: resultsPath)!
results.seekToEndOfFile()
let requests: FileHandle? = arguments["--requests"]?.first.map { path in
    if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
    let handle = FileHandle(forWritingAtPath: path)!
    handle.seekToEndOfFile()
    return handle
}
let requestLock = NSLock()
print("CaptureLoad pid \(getpid())")
fflush(stdout)

func record(_ value: [String: Any]) {
    var line = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    line.append(10)
    results.write(line)
}

func run(kind: String, runID: String, count: Int, concurrency: Int, path: (Int) -> String) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpMaximumConnectionsPerHost = concurrency
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 120
    configuration.timeoutIntervalForResource = 600
    let collector = Collector(anchors: anchors)
    if let requests {
        collector.requestLog = { line in
            var data = try! JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
            data.append(10)
            requestLock.withLock { requests.write(data) }
        }
    }
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 4
    let session = URLSession(configuration: configuration, delegate: collector, delegateQueue: queue)
    let slots = DispatchSemaphore(value: concurrency)
    let group = DispatchGroup()
    let started = Date()
    let wallStart = Date().timeIntervalSince1970
    for item in 0..<count {
        slots.wait()
        group.enter()
        var request = URLRequest(url: URL(string: base + path(item))!)
        let marker = runID + "-" + kind + "-" + String(item)
        request.setValue(marker, forHTTPHeaderField: "X-Mitten-Test")
        collector.begin(session.dataTask(with: request), marker: marker) { slots.signal(); group.leave() }
    }
    group.wait()
    let seconds = Date().timeIntervalSince(started)
    session.invalidateAndCancel()
    var summary = collector.summary()
    summary["run"] = runID
    summary["kind"] = kind
    summary["count"] = count
    summary["concurrency"] = concurrency
    summary["seconds"] = (seconds * 1000).rounded() / 1000
    summary["started"] = wallStart
    summary["ended"] = Date().timeIntervalSince1970
    summary["requestsPerSecond"] = (Double(count) / seconds * 10).rounded() / 10
    summary["megabytesPerSecond"] = ((Double(summary["bytes"] as! Int) / 1_048_576) / seconds * 10).rounded() / 10
    summary["markers"] = runID + "-" + kind + "-0 to " + runID + "-" + kind + "-" + String(count - 1)
    record(summary)
}

outer: while true {
    guard let stream = fopen(fifo, "r") else { perror("fopen"); exit(1) }
    var line: UnsafeMutablePointer<CChar>? = nil
    var capacity = 0
    while getline(&line, &capacity, stream) > 0 {
        let words = String(cString: line!).split(whereSeparator: \.isWhitespace).map(String.init)
        guard let command = words.first else { continue }
        switch command {
        case "quit":
            break outer
        case "bulk" where words.count == 4:
            let runID = words[1], parallel = Int(words[2])!, mebibytes = Int(words[3])!
            run(kind: "bulk", runID: runID, count: parallel, concurrency: parallel) {
                "/bytes?n=\(mebibytes * 1_048_576)&close=1&marker=\(runID)-bulk-\($0)"
            }
        case "reset" where words.count == 4:
            // Downloads the origin resets in mid-body: each must end in an error, never a short success.
            let runID = words[1], count = Int(words[2])!, mebibytes = Int(words[3])!
            run(kind: "reset", runID: runID, count: count, concurrency: 1) {
                "/reset?n=\(mebibytes * 1_048_576)&marker=\(runID)-reset-\($0)"
            }
        case "stream" where words.count == 4:
            // Close-delimited downloads: only the connection's end says where the body ends.
            let runID = words[1], count = Int(words[2])!, mebibytes = Int(words[3])!
            run(kind: "stream", runID: runID, count: count, concurrency: min(count, 4)) {
                "/stream?n=\(mebibytes * 1_048_576)&marker=\(runID)-stream-\($0)"
            }
        case "reset-delimited" where words.count == 4:
            let runID = words[1], count = Int(words[2])!, mebibytes = Int(words[3])!
            run(kind: "reset-delimited", runID: runID, count: count, concurrency: 1) {
                "/reset?n=\(mebibytes * 1_048_576)&delimit=close&marker=\(runID)-reset-delimited-\($0)"
            }
        case "small" where words.count == 5:
            let runID = words[1], count = Int(words[2])!, concurrency = Int(words[3])!, close = words[4] == "1"
            run(kind: close ? "small-new" : "small-reuse", runID: runID, count: count, concurrency: concurrency) {
                "/small?marker=\(runID)-\(close ? "small-new" : "small-reuse")-\($0)" + (close ? "&close=1" : "")
            }
        default:
            record(["error": "unknown command", "line": words.joined(separator: " ")])
        }
    }
    fclose(stream)
}
