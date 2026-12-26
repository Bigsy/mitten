import Foundation

struct ReplaySource: Sendable {
    let generation: UUID
    let flowID: String
    let input: ReplayInput
    let spoolID: String?
}

struct ReplayBodyDestination: Sendable {
    let spool: BodySpool
    let row: String
    let side: StoredRecord.Side
    let diskBudget: Int

    var name: String { BodySpool.bodyName(flowID: row, side: side) }

    func discard() { spool.delete([name]) }
}

/// Writes only a contiguous prefix, off the main thread, within the reservation made for this row.
final class ReplayBodyRetention {
    private let destination: ReplayBodyDestination
    private var writer: BodySpool.IncrementalWriter?
    private var kept = 0
    private var reason: StoredBody.Reason?

    init(_ destination: ReplayBodyDestination) { self.destination = destination }

    func append(_ data: Data) {
        guard reason == nil, !data.isEmpty else { return }
        let room = BodyFormat.plaintextLimit(destination.diskBudget) - kept
        let count = min(room, data.count)
        if count > 0 {
            let extraDisk = BodyFormat.diskSize(kept + count) - BodyFormat.diskSize(kept)
            guard destination.spool.hasSpaceForReplay(extraDisk + BodyFormat.sealedChunk) else {
                reason = .diskLow
                return
            }
            do {
                if writer == nil { writer = try destination.spool.startWrite(destination.name) }
                try writer?.append(data.prefix(count))
                kept += count
            } catch {
                writer?.abort()
                writer = nil
                kept = 0
                reason = .writeFailed
                return
            }
        }
        if count < data.count {
            reason = destination.diskBudget == BodySpoolPolicy.current.bodyLimit ? .bodyLimit : .sessionLimit
        }
    }

    func finish(encoding: String?, interrupted: Bool) -> StoredRecord? {
        if let writer {
            do { _ = try writer.finish() }
            catch {
                kept = 0
                reason = .writeFailed
            }
            self.writer = nil
        }
        guard kept > 0 || reason != nil else { return nil }
        let reason = self.reason ?? (interrupted ? .interrupted : nil)
        return StoredRecord(flowID: destination.row, side: destination.side, bytes: kept,
                            complete: reason == nil, reason: reason, encoding: encoding)
    }
}

/// Uses the longest valid UTF-8 prefix when the preview cap splits the last scalar.
func replayPreviewText(_ bytes: Data, prefix: Bool) -> String? {
    // Foundation's UTF-8 decoder strips a leading BOM. A complete preview can itself be replayed.
    if let text = String(validating: bytes, as: UTF8.self) { return text }
    guard prefix, let start = bytes.suffix(3).lastIndex(where: { $0 & 0xc0 != 0x80 }) else { return nil }
    let lead = bytes[start]
    guard let width = UTF8Bytes.width(lead: lead), width > 1 else { return nil }
    let suffix = bytes[start...]
    guard suffix.count < width else { return nil }
    if let second = suffix.dropFirst().first {
        switch lead {
        case 0xe0 where second < 0xa0, 0xed where second > 0x9f,
             0xf0 where second < 0x90, 0xf4 where second > 0x8f: return nil
        default: break
        }
    }
    return String(validating: bytes[..<start], as: UTF8.self)
}

/// A native bound stream lets Foundation apply backpressure. Only the output queue touches the
/// decrypted chunk and the writer. The input handed to URLSession buffers at most one chunk.
private final class ReplayUpload: NSObject, StreamDelegate, @unchecked Sendable {
    private var reader: BodyReader?
    private let output: OutputStream
    private let task: URLSessionTask
    private let queue = DispatchQueue(label: "Mitten replay upload", qos: .userInitiated)
    private let failureLock = NSLock()
    private var readFailed = false
    private var stopped = false
    private var index = 0
    private var chunk = Data()
    private var offset = 0

    init(reader: BodyReader, output: OutputStream, task: URLSessionTask) {
        self.reader = reader
        self.output = output
        self.task = task
    }

    var failure: String? {
        failureLock.withLock {
            readFailed ? "The complete request could not be read during Send. The server may have received part of the request." : nil
        }
    }

    func start() {
        queue.async {
            guard !self.stopped else { return }
            self.output.delegate = self
            CFWriteStreamSetDispatchQueue(unsafeBitCast(self.output, to: CFWriteStream.self), self.queue)
            self.output.open()
        }
    }

    func stop() { queue.async { self.close() } }

    private func close() {
        guard !stopped else { return }
        stopped = true
        output.close()
        CFWriteStreamSetDispatchQueue(unsafeBitCast(output, to: CFWriteStream.self), nil)
        output.delegate = nil
        chunk = Data()
        reader = nil
    }

    func stream(_ stream: Stream, handle event: Stream.Event) {
        guard let reader, !stopped else { return }
        if event == .errorOccurred || event == .endEncountered { close(); return }
        guard event == .hasSpaceAvailable else { return }
        while output.hasSpaceAvailable, task.state == .running {
            if offset == chunk.count {
                guard index < reader.chunkCount else { close(); return }
                do { chunk = try reader.chunk(index) }
                catch {
                    failureLock.withLock { readFailed = true }
                    task.cancel()
                    close()
                    return
                }
                index += 1
                offset = 0
            }
            let written = chunk.withUnsafeBytes { bytes in
                output.write(bytes.bindMemory(to: UInt8.self).baseAddress! + offset, maxLength: chunk.count - offset)
            }
            guard written > 0 else { close(); return }
            offset += written
            if index == reader.chunkCount, offset == chunk.count { close(); return }
        }
    }
}

// A fresh ephemeral session per explicit send: no shared cookies, cache or credentials.
// Do not follow redirects or answer authentication challenges by sending another request.
final class ReplayTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var bytes = Data()
    private var byteCount = 0
    private var response: HTTPURLResponse?
    private var authenticationStopped = false
    private let completion: @Sendable (MessageSnapshot, Int?, String?, StoredRecord?) -> Void
    private var reader: BodyReader?
    private var retainedResponse: ReplayBodyRetention?
    private var upload: ReplayUpload?

    init(reader: BodyReader? = nil, responseDestination: ReplayBodyDestination? = nil,
         completion: @escaping @Sendable (MessageSnapshot, Int?, String?, StoredRecord?) -> Void) {
        self.reader = reader
        retainedResponse = responseDestination.map(ReplayBodyRetention.init)
        self.completion = completion
    }

    @discardableResult
    func send(_ request: URLRequest) -> URLSessionTask {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task: URLSessionTask
        if let reader {
            var uploadRequest = request
            uploadRequest.setValue(String(reader.length), forHTTPHeaderField: "Content-Length")
            task = session.uploadTask(withStreamedRequest: uploadRequest)
        } else {
            task = session.dataTask(with: request)
        }
        task.resume()
        session.finishTasksAndInvalidate()
        return task
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        guard let reader, upload == nil else { task.cancel(); completionHandler(nil); return }
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: BodyFormat.chunkSize, inputStream: &input, outputStream: &output)
        guard let input, let output else { task.cancel(); completionHandler(nil); return }
        let upload = ReplayUpload(reader: reader, output: output, task: task)
        self.reader = nil
        self.upload = upload
        completionHandler(input)
        upload.start()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStreamFrom offset: Int64,
                    completionHandler: @escaping (InputStream?) -> Void) {
        task.cancel()
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            response = challenge.failureResponse as? HTTPURLResponse
            authenticationStopped = true
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response as? HTTPURLResponse
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        byteCount += data.count
        bytes.append(data.prefix(max(0, BodyPreview.limit - bytes.count)))
        retainedResponse?.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let uploadFailure = upload?.failure
        upload?.stop()
        upload = nil
        reader = nil
        let interrupted = uploadFailure != nil || error != nil
        let partial = byteCount > bytes.count || (interrupted && byteCount > 0)
        let text = replayPreviewText(bytes, prefix: partial)
        let preview = BodyPreview(kind: authenticationStopped ? .unavailable : (byteCount == 0 ? .empty : (text == nil ? .binary : .text)),
                                  text: authenticationStopped || byteCount == 0 ? nil : text, truncated: partial,
                                  mime: response?.mimeType, byteCount: byteCount)
        var headers: [Header] = []
        var headerBytes = 0
        var truncated = false
        for (key, value) in response?.allHeaderFields ?? [:] {
            let pair = Header(String(describing: key), String(describing: value))
            let size = pair.name.utf8.count + pair.value.utf8.count
            guard headers.count < MessageLimits.headerCount, headerBytes + size <= MessageLimits.headerBytes else { truncated = true; continue }
            headers.append(pair)
            headerBytes += size
        }
        // Foundation may decode content while keeping the origin header. A non-identity origin
        // coding does not establish the coding of the callback bytes, even within the same OS.
        let coding = response?.value(forHTTPHeaderField: "Content-Encoding")?.trimmingCharacters(in: .whitespaces).lowercased()
        let storedCoding = coding == nil || coding == "identity" ? nil : "unrecognized"
        let kept = authenticationStopped ? nil : retainedResponse?.finish(encoding: storedCoding, interrupted: interrupted)
        retainedResponse = nil
        completion(MessageSnapshot(headers: response == nil ? nil : headers, body: preview,
                                   headersTruncated: truncated), response?.statusCode,
                   uploadFailure ?? (authenticationStopped ? "Authentication required. Automatic retry is disabled; response body unavailable." : error?.localizedDescription), kept)
    }
}
