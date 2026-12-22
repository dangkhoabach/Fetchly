import Foundation

/// One file downloaded over HTTP with several connections.
///
/// The file is cut into segments; each connection fetches one segment and,
/// when it is done, takes an idle segment or splits the largest one still
/// running, so fast connections never sit idle behind a slow one. Bytes are
/// written at their offset in a part file next to the destination. About
/// once a second the file is flushed to disk and only then is each
/// segment's progress stored, so the stored progress is never ahead of the
/// disk and a crash at any moment continues correctly.
///
/// Only a 206 reply whose `Content-Range` starts at the byte asked for is
/// ever written; every other reply is classified (changed file, throttled
/// host, temporary error, fatal error) and nothing of it touches the file.
///
/// State is guarded by `lock`, which delegate callbacks take from their own
/// queues. Checkpoints, finishing and reporting run in order on `queue`.
final class HTTPTransfer: @unchecked Sendable {
    enum Outcome: Sendable, Equatable {
        case completed(path: String)
        /// `status` is the HTTP status that ended it, when one did.
        case failed(message: String, status: Int?)
        case paused
        case canceled
    }

    struct Progress: Sendable, Equatable {
        var written: Int64
        var total: Int64?
        var bytesPerSecond: Double
    }

    /// What one transfer fetches and where the bytes go.
    struct Target: Sendable {
        enum Destination: Sendable, Equatable {
            /// A file the user asked for: a free name in this folder (the
            /// given one, or the server's), marked as downloaded when done.
            case folder(String, fileName: String?)
            /// A file another program expects under exactly this name, such
            /// as a format yt-dlp will merge; replaced if it exists.
            case exact(URL)
        }

        var url: String
        var headers: [String: String] = [:]
        var destination: Destination
        /// Which of the row's parts this is: a file download has one, a
        /// media download one per format.
        var part = 0
        /// A file download stores the row's progress itself; a part of a
        /// media download leaves that to the pipeline adding the parts up.
        var ownsRow = true
        var referrer: String?
        var checksum: String?

        /// A file download as the user asked for it.
        init(request: StartDownloadRequest) {
            url = request.url
            headers = request.headers ?? [:]
            destination = .folder(request.outputDir, fileName: request.fileName)
            referrer = request.referrer
            checksum = request.checksum
        }

        init(url: String, headers: [String: String], destination: Destination, part: Int, ownsRow: Bool) {
            self.url = url
            self.headers = headers
            self.destination = destination
            self.part = part
            self.ownsRow = ownsRow
        }
    }

    struct Settings: Sendable {
        /// Most connections for this file; with `automatic`, the ceiling.
        var connections = 8
        /// Start with two connections and double them while the speed still
        /// grows by more than a tenth.
        var automatic = false
        /// How long each step of `automatic` is measured.
        var growthInterval: TimeInterval = 1.5
        var userAgent = HTTPRequestHeaders.defaultUserAgent
        /// The largest range asked for in one request, for servers that
        /// throttle long requests (YouTube serves 10 MB at a time).
        var maxRequestBytes: Int64?
        /// A connection that receives nothing for this long is dropped and
        /// its segment handed to another.
        var stallTimeout: TimeInterval = 15
        var checkpointInterval: TimeInterval = 1
        var tickInterval: TimeInterval = 0.25
        var retry = RetryPolicy()
        var minimumSplit: Int64 = SegmentPlanner.minimumSplit
        /// Answers servers that ask for a user name and password.
        var credentials: (any HTTPCredentialProvider)?
        /// 403 and 410 end the transfer at once instead of being retried as
        /// throttling: a signed media link that expired needs a new link,
        /// not patience.
        var forbiddenIsFinal = false
        /// Mega's API; another address in tests.
        var megaAPI = MegaLink.api
    }

    enum ReceiveResult: Equatable {
        /// Keep reading.
        case more
        /// The request's range is complete, or the transfer is stopping.
        case enough
    }

    private enum StopReason: Equatable {
        case pause
        case cancel
        /// The file changed on the server: start over.
        case restart
        case fail(String, status: Int?)
    }

    let id: Int64
    private let target: Target
    /// The link as the user gave it.
    private let url: URL
    /// A user name and password that were written in the link.
    private let signIn: HTTPAuthentication.SignIn?
    /// What is requested: the link itself, or the file behind a file
    /// host's share page. Set before the first connection opens.
    private var requestURL: URL
    private var host: String
    private var shared: ShareLink.Source?
    private let settings: Settings
    private let store: any HTTPStateStore
    private let hosts: HostPolicy
    private let limiter: RateLimiter
    private let onProgress: @Sendable (Progress) -> Void
    private let onFinish: @Sendable (Outcome) -> Void
    private let queue: DispatchQueue

    private let lock = NSLock()
    // Guarded by `lock`:
    private var segments: [Segment] = []
    private var total: Int64?
    private var etag: String?
    private var lastModified: String?
    private var ifRange: String?
    /// False when the server doesn't serve ranges or doesn't say how big the
    /// file is: one connection, and nothing to continue after a pause.
    private var ranged = false
    private var file: PartFile?
    private var connections: [ObjectIdentifier: SegmentConnection] = [:]
    private var pendingRetries: [ObjectIdentifier: SegmentConnection] = [:]
    private var stopReason: StopReason?
    private var isFinished = false
    private var hasRestarted = false
    private var wantedConnections = 1
    private var lastFailureAt: TimeInterval = -.infinity
    private var timer: DispatchSourceTimer?
    private var samples: [(time: TimeInterval, written: Int64)] = []
    private var lastCheckpointAt: TimeInterval = 0
    private var lastProgress: DownloadProgress?
    private var growth: (at: TimeInterval, written: Int64, speed: Double?)?
    private var growthStopped = false
    /// What the file is checked against when the request has no checksum.
    private var foundChecksum: String?

    init(
        id: Int64, target: Target, settings: Settings, store: any HTTPStateStore,
        hosts: HostPolicy, limiter: RateLimiter,
        onProgress: @escaping @Sendable (Progress) -> Void,
        onFinish: @escaping @Sendable (Outcome) -> Void
    ) throws {
        guard let link = URL(string: target.url), let scheme = link.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = link.host?.lowercased()
        else { throw HTTPTransferError.notHTTP }
        self.id = id
        self.target = target
        (self.url, self.signIn) = HTTPAuthentication.split(link)
        self.requestURL = url
        self.host = host
        self.settings = settings
        self.store = store
        self.hosts = hosts
        self.limiter = limiter
        self.onProgress = onProgress
        self.onFinish = onFinish
        self.queue = DispatchQueue(label: "fetchly.http.\(id)")
    }

    // MARK: - Control

    func start() {
        Task {
            do {
                // A share page's file is found again at every start: the
                // address a host gave for it earlier may have stopped working.
                if let source = try await ShareLink.source(of: target.url, userAgent: settings.userAgent, megaAPI: settings.megaAPI) {
                    lock.withLock {
                        shared = source
                        requestURL = source.url
                        host = source.url.host?.lowercased() ?? host
                    }
                }
                if let saved = try? store.loadHTTPState(id: id, part: target.part),
                   FileManager.default.fileExists(atPath: saved.partPath) {
                    try resume(from: saved)
                } else {
                    try await startFresh()
                }
            } catch {
                stop(.fail(Self.message(for: error), status: Self.status(of: error)))
            }
        }
    }

    func pause() { stop(.pause) }
    func cancel() { stop(.cancel) }

    func snapshot() -> TransferSnapshot {
        lock.withLock {
            TransferSnapshot(
                progress: lastProgress, downloadedBytes: SegmentPlanner.written(segments), totalBytes: total,
                connections: connections.count, canResume: file == nil ? nil : ranged,
                segments: total == nil ? [] : segments,
                connectionDetails: (connections.values.map { ($0, false) } + pendingRetries.values.map { ($0, true) })
                    .map { ConnectionDetail(segment: $0.segmentIndex, attempts: $0.attempts, retrying: $1) }
                    .sorted { $0.segment < $1.segment }
            )
        }
    }

    /// Opens every connection again from where it is, for a network that
    /// changed under it or a Mac that woke up: not a failure, so it uses no
    /// attempt. A file without ranges starts over; it can't do otherwise.
    func reconnect() {
        lock.withLock { reopenConnections() }
    }

    /// A new speed limit: requests made before it can be as long as the
    /// file, and what their sockets buffer while held arrives in bursts of
    /// megabytes. Opened again, they ask for pieces cut to the limit. A file
    /// without ranges keeps its one request; opening it again would start
    /// the file over.
    func limitChanged() {
        lock.withLock {
            guard ranged else { return }
            reopenConnections()
        }
    }

    /// Call with `lock` held.
    private func reopenConnections() {
        guard stopReason == nil else { return }
        for connection in connections.values where connection.hasTask {
            connection.failure = .reconnect
            connection.cancelRequest()
        }
    }

    /// Stores progress now, before the Mac sleeps.
    func checkpointNow() {
        queue.async { self.checkpoint(force: true) }
    }

    private func stop(_ reason: StopReason) {
        let shouldFinalize: Bool = lock.withLock {
            guard !isFinished else { return false }
            // A pause or cancel overrides a restart on its way, and a cancel
            // overrides a pause; nothing overrides a cancel.
            if let current = stopReason, current != .restart, current == .cancel || reason != .cancel { return false }
            stopReason = reason
            pendingRetries.removeAll()
            for connection in connections.values { connection.cancelRequest() }
            return connections.isEmpty
        }
        if shouldFinalize { queue.async { self.finalizeStop() } }
    }

    // MARK: - Starting

    private func startFresh() async throws {
        let probe = try await HTTPProbe.probe(
            requestURL, headers: target.headers, userAgent: settings.userAgent, signIn: signIn, credentials: settings.credentials
        )
        // A host that stopped sharing the file, or limits how often it is
        // downloaded, answers with a page about it where the file was.
        if shared != nil, case .media = LinkResolver.decide(probe, url: target.url) { throw ShareLinkError.pageInsteadOfFile }
        if let old = try? store.partPaths(id: id)[target.part], old.hasSuffix("." + PartFile.fileExtension) {
            try? FileManager.default.removeItem(atPath: old)
        }
        if lock.withLock({ stopReason != nil || isFinished }) {
            queue.async { self.finalizeStop() }
            return
        }
        let partURL: URL
        switch target.destination {
        case .folder(let folder, let fileName):
            let name = (fileName ?? shared?.fileName).map(FilenameResolver.sanitize).flatMap { $0.isEmpty ? nil : $0 }
                ?? FilenameResolver.resolve(
                    contentDisposition: probe.contentDisposition, finalURL: probe.finalURL, contentType: probe.contentType
                )
            partURL = Self.reservePartURL(finalName: name, outputDir: folder)
        case .exact(let file):
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            partURL = file.appendingPathExtension(PartFile.fileExtension)
        }
        try? store.setPartPath(id: id, part: target.part, path: partURL.path)
        // A share page has no hash file beside it, and a hash of encrypted
        // bytes says nothing about the file.
        if target.checksum == nil, target.ownsRow, shared == nil {
            await findChecksum(probe: probe, fileName: PartFile.finalName(of: partURL))
        }
        let ranged = probe.acceptsRanges && (probe.total ?? 0) > 0
        let file = try PartFile.open(at: partURL, size: probe.total)

        let proceed: Bool = lock.withLock {
            self.file = file
            self.total = probe.total
            self.etag = probe.etag
            self.lastModified = probe.lastModified
            self.ifRange = ResumeValidator.ifRange(etag: probe.etag, lastModified: probe.lastModified)
            self.ranged = ranged
            if ranged, let total = probe.total {
                segments = SegmentPlanner.initial(total: total, connections: settings.connections, minimumSize: settings.minimumSplit)
            } else {
                segments = [Segment(index: 0, start: 0, end: probe.total.map { $0 - 1 } ?? .max)]
            }
            return stopReason == nil
        }
        guard proceed else {
            // Stopped while the file was being created.
            file.close()
            try? FileManager.default.removeItem(at: partURL)
            queue.async { self.finalizeStop() }
            return
        }
        if probe.total == 0 {
            queue.async { self.complete() }
            return
        }
        if ranged { checkpoint(force: true) }
        launch()
    }

    private func resume(from saved: HTTPTransferState) throws {
        let file = try PartFile.open(
            at: URL(fileURLWithPath: saved.partPath), size: saved.total, alreadyWritten: SegmentPlanner.written(saved.segments)
        )
        let proceed: Bool = lock.withLock {
            self.file = file
            total = saved.total
            etag = saved.etag
            lastModified = saved.lastModified
            ifRange = ResumeValidator.ifRange(etag: saved.etag, lastModified: saved.lastModified)
            ranged = true
            segments = saved.segments
            return stopReason == nil
        }
        guard proceed else {
            queue.async { self.finalizeStop() }
            return
        }
        if saved.segments.allSatisfy(\.isDone) {
            queue.async { self.complete() }
            return
        }
        launch()
    }

    /// The server's own hash of the file, from its reply or from a
    /// `.sha256` file beside it. Kept in the request, so a download that
    /// continues after a quit is checked too.
    private func findChecksum(probe: ProbeResult, fileName: String) async {
        let found: (checksum: Checksum, source: String)?
        if let digest = probe.digest {
            found = (digest, "server reply")
        } else if let sidecar = await ChecksumSidecar.find(
            next: url, fileName: fileName, headers: target.headers, userAgent: settings.userAgent
        ) {
            found = (sidecar, url.lastPathComponent + ".sha256")
        } else {
            found = nil
        }
        guard let found else { return }
        lock.withLock { foundChecksum = found.checksum.text }
        try? store.updateRequest(id: id) { $0.checksum = found.checksum.text }
        try? store.appendLog(id: id, .checksumFound, detail: "\(found.checksum.algorithm.rawValue.uppercased()) from \(found.source)")
    }

    /// `<name>.fetchlydownload` under a name neither a finished file nor
    /// another download's part file already has. The part file is created
    /// here with `O_EXCL`, so two downloads starting at the same moment with
    /// the same name can never both take it.
    static func reservePartURL(finalName: String, outputDir: String) -> URL {
        try? FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
        let base = (finalName as NSString).deletingPathExtension
        let ext = (finalName as NSString).pathExtension
        var counter = 0
        while true {
            let name = counter == 0 ? finalName : (ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)")
            let finalPath = URL(fileURLWithPath: outputDir).appendingPathComponent(name).path
            let part = PartFile.url(forFinalName: name, in: outputDir)
            if !FileManager.default.fileExists(atPath: finalPath) {
                let descriptor = Darwin.open(part.path, O_RDWR | O_CREAT | O_EXCL, 0o644)
                if descriptor >= 0 {
                    Darwin.close(descriptor)
                    return part
                }
                // An unwritable folder fails the same way for every name;
                // opening the part file then reports why.
                if errno != EEXIST { return part }
            }
            counter += 1
        }
    }

    private func launch() {
        lock.withLock {
            wantedConnections = ranged ? (settings.automatic ? min(2, settings.connections) : settings.connections) : 1
            for _ in 0..<wantedConnections where !addConnection() { break }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + settings.tickInterval, repeating: settings.tickInterval)
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    // MARK: - Connections (call with `lock` held)

    /// Starts one more connection on the next piece of work, if the host has
    /// a free slot and there is work worth a connection.
    @discardableResult
    private func addConnection() -> Bool {
        guard stopReason == nil, takeSlot(keeping: false) else { return false }
        let busy = Set(connections.values.map(\.segmentIndex)).union(pendingRetries.values.map(\.segmentIndex))
        guard let index = SegmentPlanner.nextWork(segments: &segments, busy: busy, minimumSplit: settings.minimumSplit) else {
            hosts.release(host)
            return false
        }
        let connection = SegmentConnection(transfer: self, segmentIndex: index)
        connections[ObjectIdentifier(connection)] = connection
        beginRequest(on: connection)
        return true
    }

    private func beginRequest(on connection: SegmentConnection) {
        let segment = segments[connection.segmentIndex]
        var request = URLRequest(url: requestURL)
        HTTPRequestHeaders.apply(target.headers, userAgent: settings.userAgent, to: &request)
        if ranged {
            var end = segment.end
            if let max = settings.maxRequestBytes, max > 0 { end = min(end, segment.next + max - 1) }
            // Under a speed limit, a quarter second of data per request at
            // most: what a connection's buffers hold, and so each step of the
            // progress, stays small.
            if let rate = limiter.rate(for: id, host: host) { end = min(end, segment.next + Swift.max(rate / 4, 64 << 10) - 1) }
            connection.requestStart = segment.next
            connection.requestEnd = end
            request.setValue("bytes=\(segment.next)-\(end)", forHTTPHeaderField: "Range")
            if let ifRange { request.setValue(ifRange, forHTTPHeaderField: "If-Range") }
        } else {
            // Without ranges a retry can only start over.
            segments[connection.segmentIndex].next = 0
            connection.requestStart = 0
            connection.requestEnd = segment.end
        }
        connection.begin(request)
    }

    /// Takes the connection out for good; its segment, if unfinished, waits
    /// for another connection.
    private func retire(_ connection: SegmentConnection) {
        connections[ObjectIdentifier(connection)] = nil
        connection.close()
    }

    /// A slot of the host for one more request. A transfer that would have
    /// no other connection waits in line for it; `keeping` is a connection
    /// that ended and goes on, still counted in `connections`.
    private func takeSlot(keeping: Bool) -> Bool {
        let others = connections.count - (keeping ? 1 : 0)
        return hosts.acquire(host, for: ObjectIdentifier(self), alone: others <= 0 && pendingRetries.isEmpty)
    }

    // MARK: - Delegate callbacks

    func accept(_ response: URLResponse, on connection: SegmentConnection) -> Bool {
        lock.withLock {
            guard stopReason == nil else { return false }
            guard let http = response as? HTTPURLResponse else {
                connection.failure = .fatal(HTTPTransferError.notHTTP.localizedDescription, status: nil)
                return false
            }
            let status = http.statusCode
            let retryAfter = HTTPHeaderParsing.retryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            // A host that limits how often a shared file is downloaded can
            // let the first look through and answer the data with its page.
            if shared != nil, (200..<300).contains(status), Self.isPage(http) {
                connection.failure = .fatal(ShareLinkError.pageInsteadOfFile.localizedDescription, status: nil)
                return false
            }
            if ranged {
                if status == 206 {
                    let range = ContentRange(http.value(forHTTPHeaderField: "Content-Range"))
                    guard let range, range.start == connection.requestStart, let end = range.end,
                          end <= connection.requestEnd, range.total == nil || range.total == total
                    else {
                        connection.failure = .changed
                        return false
                    }
                    return true
                }
                // A full reply to a ranged request with If-Range means the
                // file is not the one being continued any more, unless it
                // carries the same validator: some servers ignore Range now
                // and then, and the request is simply tried again.
                if status == 200 {
                    let sent = ResumeValidator.ifRange(
                        etag: http.value(forHTTPHeaderField: "ETag"),
                        lastModified: http.value(forHTTPHeaderField: "Last-Modified")
                    )
                    if let ifRange, sent == ifRange {
                        connection.failure = .retryable(
                            retryAfter: retryAfter, message: HTTPTransferError.ignoredRange.localizedDescription, status: status
                        )
                    } else {
                        connection.failure = .changed
                    }
                    return false
                }
            } else if (200..<300).contains(status) {
                return true
            }
            let message = HTTPTransferError.status(status).localizedDescription
            if status == 401 {
                connection.failure = .fatal(HTTPTransferError.needsSignIn.localizedDescription, status: status)
            } else if settings.forbiddenIsFinal, status == 403 || status == 410 {
                connection.failure = .fatal(message, status: status)
            } else if RetryPolicy.isThrottling(status) {
                connection.failure = .throttled(status: status, retryAfter: retryAfter)
            } else if status >= 500 || status == 408 {
                connection.failure = .retryable(retryAfter: retryAfter, message: message, status: status)
            } else {
                connection.failure = .fatal(message, status: status)
            }
            return false
        }
    }

    /// A web page, and not a file that happens to be one: a host sends its
    /// files as attachments.
    private static func isPage(_ response: HTTPURLResponse) -> Bool {
        guard let type = response.mimeType?.lowercased(), type == "text/html" || type == "application/xhtml+xml" else { return false }
        return response.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().contains("attachment") != true
    }

    /// Writes what fits in the connection's current range, never past it:
    /// a segment may have been split since the request went out. Also says
    /// how long the speed limit asks the connection to wait before it goes
    /// on, even when its request is complete.
    func receive(_ data: Data, on connection: SegmentConnection) -> (result: ReceiveResult, wait: TimeInterval) {
        let written: (count: Int, reachedEnd: Bool)? = lock.withLock {
            guard stopReason == nil, let file else { return nil }
            let index = connection.segmentIndex
            let segment = segments[index]
            let limit = min(segment.end, connection.requestEnd)
            let room = limit == .max ? Int64.max : limit - segment.next + 1
            guard room > 0 else { return nil }
            let chunk = Int64(data.count) <= room ? data : data.prefix(Int(room))
            do {
                try file.write(shared?.cipher?.apply(chunk, at: segment.next) ?? chunk, at: segment.next)
            } catch {
                connection.failure = .fatal(Self.message(for: error), status: nil)
                return nil
            }
            segments[index].next += Int64(chunk.count)
            connection.lastActivity = ProcessInfo.processInfo.systemUptime
            return (chunk.count, segments[index].next > limit)
        }
        guard let written else { return (.enough, 0) }
        let wait = limiter.consume(written.count, for: id, host: host)
        if wait > 0 { lock.withLock { connection.isRateSuspended = true } }
        return (written.reachedEnd ? .enough : .more, wait)
    }

    func answer(_ challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await HTTPAuthentication.answer(challenge, signIn: signIn, provider: settings.credentials)
    }

    /// What the speed limit still asks a waiting connection to wait; nothing
    /// once the transfer is stopping.
    func rateOwed() -> TimeInterval {
        if lock.withLock({ stopReason != nil }) { return 0 }
        return limiter.owed(for: id, host: host)
    }

    func rateWaitEnded(on connection: SegmentConnection) {
        lock.withLock {
            connection.isRateSuspended = false
            connection.lastActivity = ProcessInfo.processInfo.systemUptime
        }
    }

    func ended(_ connection: SegmentConnection, error: (any Error)?) {
        var finishNow = false
        var completeNow = false
        lock.withLock {
            guard connections[ObjectIdentifier(connection)] != nil else { return }
            hosts.release(host)
            if stopReason != nil {
                retire(connection)
                finishNow = connections.isEmpty
                return
            }
            var failure = connection.failure
            // Without ranges, a reply that ends cleanly is the whole file,
            // unless the server said how big it is and sent less.
            if !ranged, failure == nil, error == nil {
                let got = segments[connection.segmentIndex].next
                if let total, got != total {
                    failure = .retryable(
                        retryAfter: nil, message: HTTPTransferError.incomplete(expected: total, got: got).localizedDescription, status: nil
                    )
                } else {
                    segments[connection.segmentIndex].end = got - 1
                    total = got
                }
            }
            let segment = segments[connection.segmentIndex]
            let windowDone = segment.isDone || segment.next > connection.requestEnd
            // Its last bytes came in before the request was closed for being
            // slow or to open again: there is nothing left to ask for.
            if ranged, windowDone, failure == .stalled || failure == .reconnect { failure = nil }
            if failure == nil { failure = Self.failure(for: error, windowDone: windowDone, ranged: ranged) }

            switch failure {
            case nil:
                connection.attempts = 0
                if !segment.isDone, takeSlot(keeping: true) {
                    beginRequest(on: connection)
                } else if segment.isDone, takeSlot(keeping: true) {
                    let busy = Set(connections.values.filter { $0 !== connection }.map(\.segmentIndex))
                        .union(pendingRetries.values.map(\.segmentIndex))
                    if let next = SegmentPlanner.nextWork(segments: &segments, busy: busy, minimumSplit: settings.minimumSplit) {
                        connection.segmentIndex = next
                        beginRequest(on: connection)
                    } else {
                        hosts.release(host)
                        retire(connection)
                    }
                } else {
                    retire(connection)
                }
            case .changed:
                if hasRestarted {
                    stopReason = .fail(HTTPTransferError.changedOnServer.localizedDescription, status: nil)
                } else {
                    stopReason = .restart
                }
                retire(connection)
                pendingRetries.removeAll()
                for other in connections.values { other.cancelRequest() }
            case .fatal(let message, let status):
                stopReason = .fail(message, status: status)
                retire(connection)
                pendingRetries.removeAll()
                for other in connections.values { other.cancelRequest() }
            case .throttled(let status, let retryAfter):
                lastFailureAt = ProcessInfo.processInfo.systemUptime
                if let cap = hosts.throttled(host) { try? store.setHostCap(host: host, cap: cap) }
                wantedConnections = max(1, wantedConnections - 1)
                growthStopped = true
                if connections.count > 1 {
                    retire(connection)
                } else {
                    scheduleRetry(
                        connection, retryAfter: retryAfter, message: HTTPTransferError.status(status).localizedDescription, status: status
                    )
                }
            case .retryable(let retryAfter, let message, let status):
                lastFailureAt = ProcessInfo.processInfo.systemUptime
                scheduleRetry(connection, retryAfter: retryAfter, message: message, status: status)
            case .reconnect:
                if takeSlot(keeping: true) {
                    beginRequest(on: connection)
                } else {
                    retire(connection)
                }
            case .stalled:
                lastFailureAt = ProcessInfo.processInfo.systemUptime
                // Another connection may have the speed this one lost.
                if connections.count > 1 {
                    retire(connection)
                } else {
                    scheduleRetry(connection, retryAfter: nil, message: "The connection stopped receiving data.", status: nil)
                }
            }

            if stopReason != nil {
                finishNow = connections.isEmpty
            } else if connections.isEmpty, pendingRetries.isEmpty, segments.allSatisfy(\.isDone) {
                completeNow = true
            }
        }
        if finishNow { queue.async { self.finalizeStop() } }
        if completeNow { queue.async { self.complete() } }
    }

    /// Waits and tries the same connection again. When its attempts are used
    /// up it gives its segment to the other connections, or fails the
    /// transfer when it was the last one.
    private func scheduleRetry(_ connection: SegmentConnection, retryAfter: TimeInterval?, message: String, status: Int?) {
        connection.attempts += 1
        connections[ObjectIdentifier(connection)] = nil
        try? store.appendLog(id: id, .retrying, detail: "#\(connection.segmentIndex + 1) (\(connection.attempts)): \(message)")
        guard let delay = settings.retry.delay(attempt: connection.attempts, retryAfter: retryAfter) else {
            connection.close()
            if connections.isEmpty, pendingRetries.isEmpty {
                stopReason = .fail(message, status: status)
            }
            return
        }
        let key = ObjectIdentifier(connection)
        pendingRetries[key] = connection
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            var finish = false
            self.lock.withLock {
                guard self.pendingRetries.removeValue(forKey: key) != nil else {
                    connection.close()
                    finish = self.stopReason != nil && self.connections.isEmpty && self.pendingRetries.isEmpty
                    return
                }
                guard self.stopReason == nil, self.takeSlot(keeping: false) else {
                    connection.close()
                    return
                }
                self.connections[key] = connection
                self.beginRequest(on: connection)
            }
            if finish { self.finalizeStop() }
        }
    }

    private static func failure(for error: (any Error)?, windowDone: Bool, ranged: Bool) -> SegmentConnection.Failure? {
        guard let error else {
            // The server closed the reply before the range was complete.
            return windowDone || !ranged
                ? nil
                : .retryable(retryAfter: nil, message: "The server closed the connection early.", status: nil)
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return windowDone ? nil : .stalled }
            if RetryPolicy.isRetryable(urlError) {
                return .retryable(retryAfter: nil, message: urlError.localizedDescription, status: nil)
            }
        }
        return .fatal(message(for: error), status: nil)
    }

    // MARK: - Timer (on `queue`)

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let (written, total, connectionCount): (Int64, Int64?, Int) = lock.withLock {
            guard stopReason == nil, !isFinished else { return (0, nil, -1) }
            // A connection receiving nothing for too long is dropped; the
            // segment goes back for another connection to take.
            for connection in connections.values
            where connection.hasTask && !connection.isRateSuspended && now - connection.lastActivity > settings.stallTimeout {
                connection.failure = .stalled
                connection.cancelRequest()
            }
            // Another download to the host waits for its first connection:
            // one of these gives its slot back, a tick at a time.
            if connections.count > 1, hosts.othersWait(host, besides: ObjectIdentifier(self)),
               let yielding = connections.values.first(where: { $0.hasTask && $0.failure == nil }) {
                yielding.failure = .reconnect
                yielding.cancelRequest()
            }
            // Top up to the wanted number after a failure has had time to settle,
            // and when another download to the same host freed a slot; also
            // the first connection, when the host had none free at the start.
            if connections.count < wantedConnections, now - lastFailureAt > 5 {
                while connections.count < wantedConnections, addConnection() {}
            }
            return (SegmentPlanner.written(segments), self.total, connections.count)
        }
        guard connectionCount >= 0 else { return }

        samples.append((now, written))
        samples.removeAll { now - $0.time > 3 }
        let speed: Double
        if let first = samples.first, now - first.time > 0.2 {
            speed = Double(written - first.written) / (now - first.time)
        } else {
            speed = 0
        }
        lock.withLock { lastProgress = .transfer(written: written, total: total, bytesPerSecond: speed) }
        onProgress(Progress(written: written, total: total, bytesPerSecond: speed))

        if settings.automatic { grow(now: now, written: written, connectionCount: connectionCount) }
        if now - lastCheckpointAt >= settings.checkpointInterval { checkpoint(force: false) }
    }

    /// Doubles the connections while the last doubling made the file faster
    /// by more than a tenth. Each step is measured on its own, so a server
    /// that limits each connection reaches the ceiling in a few seconds.
    private func grow(now: TimeInterval, written: Int64, connectionCount: Int) {
        // Under a speed limit the speed is the limit's, not the server's:
        // more connections can't help. Measuring starts over once it's lifted.
        let limited = limiter.rate(for: id, host: host) != nil
        lock.withLock {
            if limited {
                growth = nil
                return
            }
            // Without ranges a second connection has nothing it could fetch.
            guard ranged, !growthStopped, wantedConnections < settings.connections, connectionCount == wantedConnections else { return }
            guard let last = growth else {
                growth = (now, written, nil)
                return
            }
            guard now - last.at >= settings.growthInterval else { return }
            let speed = Double(written - last.written) / (now - last.at)
            if let previous = last.speed, speed <= previous * 1.1 {
                growthStopped = true
                return
            }
            wantedConnections = min(settings.connections, wantedConnections * 2)
            growth = (now, written, speed)
        }
    }

    /// Flushes the file first, then stores the progress it now holds.
    private func checkpoint(force: Bool) {
        lastCheckpointAt = ProcessInfo.processInfo.systemUptime
        let snapshot: (HTTPTransferState?, Int64, Int64?)? = lock.withLock {
            guard !isFinished, let file else { return nil }
            let written = SegmentPlanner.written(segments)
            guard ranged, let total else { return (nil, written, total) }
            return (HTTPTransferState(
                partPath: file.url.path, total: total, etag: etag, lastModified: lastModified, segments: segments
            ), written, total)
        }
        guard let snapshot else { return }
        lock.withLock { file }?.sync()
        if let state = snapshot.0 {
            try? store.saveHTTPState(
                id: id, part: target.part, state, rowProgress: target.ownsRow ? (snapshot.1, snapshot.2) : nil
            )
        } else if target.ownsRow {
            try? store.setProgress(id: id, written: snapshot.1, total: snapshot.2)
        }
    }

    // MARK: - Ending (on `queue`)

    private func finalizeStop() {
        let reason: StopReason? = lock.withLock {
            guard !isFinished, connections.isEmpty, let reason = stopReason else { return nil }
            if reason == .restart {
                stopReason = nil
                hasRestarted = true
            } else {
                isFinished = true
            }
            timer?.cancel()
            timer = nil
            hosts.stopWaiting(host, for: ObjectIdentifier(self))
            return reason
        }
        guard let reason else { return }
        switch reason {
        case .pause, .fail:
            // A file that can't be continued keeps nothing: Resume or Retry
            // starts it over.
            let keep = lock.withLock { ranged }
            if keep { forceCheckpointAfterStop() }
            let file = lock.withLock { self.file }
            file?.close()
            if !keep { discardData() }
            if target.ownsRow { limiter.forget(id) }
            if case .fail(let message, let status) = reason {
                onFinish(.failed(message: message, status: status))
            } else {
                onFinish(.paused)
            }
        case .cancel:
            lock.withLock { self.file }?.close()
            discardData()
            if target.ownsRow { limiter.forget(id) }
            onFinish(.canceled)
        case .restart:
            lock.withLock { self.file }?.close()
            discardData()
            lock.withLock {
                segments = []
                samples = []
                file = nil
            }
            start()
        }
    }

    /// The last checkpoint, taken after every connection has ended.
    private func forceCheckpointAfterStop() {
        let state: HTTPTransferState? = lock.withLock {
            guard let file, let total else { return nil }
            return HTTPTransferState(partPath: file.url.path, total: total, etag: etag, lastModified: lastModified, segments: segments)
        }
        guard let state else { return }
        lock.withLock { file }?.sync()
        let written = SegmentPlanner.written(state.segments)
        try? store.saveHTTPState(id: id, part: target.part, state, rowProgress: target.ownsRow ? (written, state.total) : nil)
    }

    private func discardData() {
        if let path = lock.withLock({ file?.url.path }) ?? (try? store.partPaths(id: id)[target.part]),
           path.hasSuffix("." + PartFile.fileExtension) {
            try? FileManager.default.removeItem(atPath: path)
        }
        try? store.clearHTTPState(id: id, part: target.part)
    }

    private func complete() {
        let done: (file: PartFile, total: Int64?)? = lock.withLock {
            guard !isFinished, stopReason == nil, let file else { return nil }
            isFinished = true
            timer?.cancel()
            timer = nil
            return (file, total)
        }
        guard let done else { return }
        done.file.close()
        let destination: URL
        let size: Int64
        var target = self.target
        if target.checksum == nil { target.checksum = lock.withLock { foundChecksum } }
        switch Self.place(done.file.url, expected: done.total, target: target, source: url) {
        case .placed(let placed, let placedSize):
            (destination, size) = (placed, placedSize)
        case .failed(let message, let discard):
            if discard {
                discardData()
                if target.ownsRow { limiter.forget(id) }
            }
            onFinish(.failed(message: message, status: nil))
            return
        }
        try? store.clearHTTPState(id: id, part: target.part)
        if target.ownsRow {
            try? store.setProgress(id: id, written: size, total: size)
            limiter.forget(id)
        }
        onProgress(Progress(written: size, total: size, bytesPerSecond: 0))
        onFinish(.completed(path: destination.path))
    }

    enum Placement: Equatable {
        case placed(URL, size: Int64)
        /// `discard`: the bytes are wrong, so Retry starts over.
        case failed(String, discard: Bool)
    }

    /// Checks a finished part file's size and checksum, then moves it to
    /// its place, marked as downloaded from `source` when the user asked
    /// for it.
    static func place(_ partURL: URL, expected total: Int64?, target: Target, source: URL) -> Placement {
        let size = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? -1
        if let total, size != total {
            return .failed(HTTPTransferError.incomplete(expected: total, got: size).localizedDescription, discard: false)
        }
        if let checksum = target.checksum.flatMap(Checksum.init) {
            let got = (try? Checksum.hash(of: partURL, algorithm: checksum.algorithm)) ?? ""
            if got != checksum.expected {
                // Continuing these bytes would give the same file: Retry
                // downloads it again from the start.
                return .failed(HTTPTransferError.checksumMismatch(
                    algorithm: checksum.algorithm.rawValue.uppercased(), expected: checksum.expected, got: got
                ).localizedDescription, discard: true)
            }
        }
        do {
            switch target.destination {
            case .folder(let folder, _):
                let destination = OutputPlacement.uniqueDestination(filename: PartFile.finalName(of: partURL), outputDir: folder)
                try FileManager.default.moveItem(at: partURL, to: destination)
                FinishedFile.markDownloaded(destination, from: source, referrer: target.referrer.flatMap(URL.init(string:)))
                return .placed(destination, size: size)
            case .exact(let file):
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: partURL, to: file)
                return .placed(file, size: size)
            }
        } catch {
            return .failed("Couldn't rename the finished file: \(error.localizedDescription)", discard: false)
        }
    }

    /// The HTTP status behind an error, when there is one.
    static func status(of error: any Error) -> Int? {
        switch error as? HTTPTransferError {
        case .status(let code): code
        case .needsSignIn: 401
        default: nil
        }
    }

    static func message(for error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
