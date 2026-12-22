import Foundation
import Network

/// A small HTTP/1.1 server on the loopback interface for the HTTP engine's
/// tests. It serves one file with configurable server behaviour: ranges or
/// not, a slow or stalling reply, a connection cut halfway, throttling, a
/// file that changes, redirects. Every request is recorded.
final class TestHTTPServer: @unchecked Sendable {
    struct Behavior: Sendable {
        var supportsRanges = true
        /// Sent as `ETag`; changing it mid-download simulates a new file.
        var etag: String? = "\"v1\""
        var lastModified: String? = "Wed, 09 Dec 2026 10:00:00 GMT"
        var contentDisposition: String?
        var contentType = "application/octet-stream"
        /// Omit `Content-Length` (and so the size) on a full reply.
        var hideLength = false
        /// Bytes per second for each reply; nil is as fast as possible.
        var bytesPerSecond: Int?
        /// The first `cutAfter.count` replies stop after that many bytes.
        var cutAfter: [Int] = []
        /// The first `stallAfter.count` replies send that many bytes, then nothing.
        var stallAfter: [Int] = []
        /// More simultaneous requests than this get 429 with `Retry-After`.
        var maxConcurrent: Int?
        var retryAfterSeconds = 1
        /// The first N requests get this status with no body.
        var failFirst: (count: Int, status: Int)?
        /// The first N range requests other than the one-byte probe get this
        /// status with no body.
        var failRanged: (count: Int, status: Int)?
        /// The first N range requests other than the probe get the whole
        /// file as 200, with the same validators, as some CDNs do now and then.
        var ignoreRangeFirst = 0
        /// Every request other than the probe gets this page as 200, like a
        /// host that lets the first look through and then refuses the data.
        var pageForData: String?
        /// `/redirect` answers 302 to `/file`.
        var redirect = true
        /// Requests without this Basic `Authorization` get 401.
        var basicAuth: (user: String, password: String)?
        /// Requests are read and never answered.
        var silent = false
        /// These paths answer 403, like a signed link that expired.
        var forbiddenPaths: Set<String> = []
        /// Sent with every reply of the file, such as `Repr-Digest`.
        var extraHeaders: [String: String] = [:]
        /// Other paths answering 200 with this text, such as "/file.sha256".
        /// A path without a query also answers requests that have one.
        var texts: [String: String] = [:]
    }

    struct Recorded: Sendable {
        var path: String
        var headers: [String: String]
    }

    let body: Data
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-http-server")
    private let lock = NSLock()
    private var behavior: Behavior
    private var recorded: [Recorded] = []
    private var active = 0
    private var replies = 0
    private var rangedReplies = 0
    private var connections: [NWConnection] = []
    private(set) var port: UInt16 = 0

    init(body: Data, behavior: Behavior = Behavior()) throws {
        self.body = body
        self.behavior = behavior
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }

    deinit {
        stop()
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections.forEach { $0.cancel() } }
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/file")! }
    var redirectURL: URL { URL(string: "http://127.0.0.1:\(port)/redirect")! }

    func update(_ change: (inout Behavior) -> Void) {
        lock.withLock { change(&behavior) }
    }

    var requests: [Recorded] {
        lock.withLock { recorded }
    }

    var maxConcurrentSeen: Int {
        lock.withLock { peak }
    }

    private var peak = 0

    /// Deterministic content of any size: byte i is a mix of i's bytes.
    static func content(size: Int) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { buffer in
            let bytes = buffer.bindMemory(to: UInt8.self)
            for index in 0..<size {
                bytes[index] = UInt8(truncatingIfNeeded: index &* 2_654_435_761 >> 13)
            }
        }
        return data
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        connection.start(queue: queue)
        readRequest(on: connection, buffer: Data())
    }

    private func readRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                self.respond(to: head, on: connection)
            } else if error == nil, !isComplete {
                self.readRequest(on: connection, buffer: buffer)
            } else {
                connection.cancel()
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let isProbe = headers["range"] == "bytes=0-0"
        let (behavior, index, rangedIndex, tooMany, text): (Behavior, Int, Int, Bool, String?) = lock.withLock {
            recorded.append(Recorded(path: path, headers: headers))
            // Text files aside, so the file's replies keep their numbers.
            let text = self.behavior.texts[path] ?? self.behavior.texts[String(path.prefix { $0 != "?" })]
            let isText = text != nil
            let index = isText ? -1 : replies
            if !isText { replies += 1 }
            let rangedIndex = isProbe || isText ? -1 : rangedReplies
            if !isProbe, !isText { rangedReplies += 1 }
            active += 1
            peak = max(peak, active)
            let tooMany = self.behavior.maxConcurrent.map { active > $0 } ?? false
            return (self.behavior, index, rangedIndex, tooMany, text)
        }

        if let auth = behavior.basicAuth {
            let expected = "Basic " + Data("\(auth.user):\(auth.password)".utf8).base64EncodedString()
            if headers["authorization"] != expected {
                send(status: "401 Unauthorized", headers: ["WWW-Authenticate": "Basic realm=\"files\"", "Content-Length": "0"], body: Data(), on: connection)
                return
            }
        }
        if behavior.silent { return }
        if behavior.forbiddenPaths.contains(path) {
            send(status: "403 Forbidden", headers: ["Content-Length": "0"], body: Data(), on: connection)
            return
        }
        if let text {
            let data = Data(text.utf8)
            send(status: "200 OK", headers: ["Content-Type": "text/plain", "Content-Length": "\(data.count)"], body: data, on: connection)
            return
        }
        if path == "/redirect", behavior.redirect {
            send(status: "302 Found", headers: ["Location": "/file", "Content-Length": "0"], body: Data(), on: connection)
            return
        }
        if let failFirst = behavior.failFirst, index < failFirst.count {
            send(status: "\(failFirst.status) Error", headers: ["Content-Length": "0", "Retry-After": "\(behavior.retryAfterSeconds)"], body: Data(), on: connection)
            return
        }
        if let failRanged = behavior.failRanged, rangedIndex >= 0, rangedIndex < failRanged.count {
            send(status: "\(failRanged.status) Error", headers: ["Content-Length": "0", "Retry-After": "\(behavior.retryAfterSeconds)"], body: Data(), on: connection)
            return
        }
        if let page = behavior.pageForData, rangedIndex >= 0 {
            let data = Data(page.utf8)
            send(status: "200 OK", headers: ["Content-Type": "text/html; charset=utf-8", "Content-Length": "\(data.count)"], body: data, on: connection)
            return
        }
        if tooMany {
            let text = Data("too many connections".utf8)
            send(status: "429 Too Many Requests", headers: ["Content-Length": "\(text.count)", "Retry-After": "\(behavior.retryAfterSeconds)"], body: text, on: connection)
            return
        }

        var common: [String: String] = [:]
        if let etag = behavior.etag { common["ETag"] = etag }
        if let lastModified = behavior.lastModified { common["Last-Modified"] = lastModified }
        if let disposition = behavior.contentDisposition { common["Content-Disposition"] = disposition }
        common["Content-Type"] = behavior.contentType
        common.merge(behavior.extraHeaders) { _, new in new }

        var range: ClosedRange<Int>?
        if behavior.supportsRanges, let spec = headers["range"], spec.hasPrefix("bytes=") {
            let bounds = spec.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2, let start = Int(bounds[0]) {
                let end = min(Int(bounds[1]) ?? body.count - 1, body.count - 1)
                if start <= end { range = start...end }
            }
            // If-Range that no longer matches: the whole new file, as 200.
            if let ifRange = headers["if-range"], ifRange != behavior.etag, ifRange != behavior.lastModified {
                range = nil
            }
            if rangedIndex >= 0, rangedIndex < behavior.ignoreRangeFirst { range = nil }
        }

        let slice: Data
        let status: String
        if let range {
            slice = body.subdata(in: range.lowerBound..<(range.upperBound + 1))
            status = "206 Partial Content"
            common["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(body.count)"
            common["Content-Length"] = "\(slice.count)"
        } else {
            slice = body
            status = "200 OK"
            if !behavior.hideLength { common["Content-Length"] = "\(slice.count)" }
        }
        if behavior.supportsRanges { common["Accept-Ranges"] = "bytes" }

        var limit: Int?
        var stall = false
        if index < behavior.cutAfter.count { limit = behavior.cutAfter[index] }
        if index < behavior.stallAfter.count {
            limit = behavior.stallAfter[index]
            stall = true
        }
        send(status: status, headers: common, body: slice, on: connection,
             bytesPerSecond: behavior.bytesPerSecond, stopAfter: limit, stall: stall)
    }

    private func send(
        status: String, headers: [String: String], body: Data, on connection: NWConnection,
        bytesPerSecond: Int? = nil, stopAfter: Int? = nil, stall: Bool = false
    ) {
        var head = "HTTP/1.1 \(status)\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        let toSend = stopAfter.map { body.prefix($0) } ?? body
        sendChunks(Data(toSend), offset: 0, on: connection, bytesPerSecond: bytesPerSecond) { [weak self] in
            guard let self else { return }
            if stall {
                // Keep the connection open and silent; the client must give up.
                return
            }
            self.lock.withLock { self.active -= 1 }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private func sendChunks(_ data: Data, offset: Int, on connection: NWConnection, bytesPerSecond: Int?, done: @escaping @Sendable () -> Void) {
        guard offset < data.count, connection.state != .cancelled else {
            done()
            return
        }
        let chunkSize = bytesPerSecond.map { max(1024, $0 / 20) } ?? 256 * 1024
        let end = min(data.count, offset + chunkSize)
        connection.send(content: data.subdata(in: offset..<end), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.lock.withLock { self.active -= 1 }
                return
            }
            if bytesPerSecond != nil {
                self.queue.asyncAfter(deadline: .now() + 0.05) {
                    self.sendChunks(data, offset: end, on: connection, bytesPerSecond: bytesPerSecond, done: done)
                }
            } else {
                self.sendChunks(data, offset: end, on: connection, bytesPerSecond: bytesPerSecond, done: done)
            }
        })
    }
}
