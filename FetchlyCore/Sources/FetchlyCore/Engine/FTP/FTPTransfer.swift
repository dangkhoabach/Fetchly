import Foundation

/// A file from an FTP or FTPS server over one connection. A pause, a quit
/// or a lost connection continues from what is on disk, as long as the
/// server's size and date for the file stay the same.
final class FTPTransfer: FileTransfer, @unchecked Sendable {
    private enum StopReason: Equatable {
        case pause
        case cancel
    }

    let id: Int64
    private let target: HTTPTransfer.Target
    /// The link without its user name and password.
    private let url: URL
    private let host: String
    private let port: Int
    private let settings: HTTPTransfer.Settings
    private let store: any HTTPStateStore
    private let limiter: RateLimiter
    private let onProgress: @Sendable (HTTPTransfer.Progress) -> Void
    private let onFinish: @Sendable (HTTPTransfer.Outcome) -> Void
    private let queue: DispatchQueue

    private let lock = NSLock()
    private var signIn: FTPClient.SignIn?
    private var file: PartFile?
    private var total: Int64?
    private var written: Int64 = 0
    /// The server's date for the file, as stored with the progress.
    private var stamp: String?
    private var stopReason: StopReason?
    /// Ends the current request to open a new one, without counting it as
    /// a failure.
    private var reconnecting = false
    private var fetching = false
    private var writeError: (any Error)?
    private var isFinished = false
    /// One of the endings has begun.
    private var ended = false
    private var timer: DispatchSourceTimer?
    private var samples: [(time: TimeInterval, written: Int64)] = []
    private var lastProgress: DownloadProgress?
    private var lastCheckpointAt: TimeInterval = 0

    init(
        id: Int64, target: HTTPTransfer.Target, settings: HTTPTransfer.Settings, store: any HTTPStateStore,
        limiter: RateLimiter,
        onProgress: @escaping @Sendable (HTTPTransfer.Progress) -> Void,
        onFinish: @escaping @Sendable (HTTPTransfer.Outcome) -> Void
    ) throws {
        guard FTPClient.handles(target.url), let link = URL(string: target.url), let host = link.host?.lowercased() else {
            throw FTPError.failed(code: 3, message: "Not an FTP link")
        }
        self.id = id
        self.target = target
        (self.url, self.signIn) = HTTPAuthentication.split(link)
        self.host = host
        self.port = link.port ?? (link.scheme?.lowercased() == "ftps" ? 990 : 21)
        self.settings = settings
        self.store = store
        self.limiter = limiter
        self.onProgress = onProgress
        self.onFinish = onFinish
        self.queue = DispatchQueue(label: "fetchly.ftp.\(id)")
    }

    // MARK: - Control

    func start() {
        Task {
            do {
                try await run()
            } catch {
                fail((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    func pause() { stop(.pause) }
    func cancel() { stop(.cancel) }

    /// The running request notices within a second and ends the run.
    private func stop(_ reason: StopReason) {
        lock.withLock {
            guard !isFinished, stopReason != .cancel else { return }
            stopReason = reason
        }
    }

    func reconnect() {
        lock.withLock { if fetching { reconnecting = true } }
    }

    /// The speed limits are asked on every arrival, so nothing to reopen.
    func limitChanged() {}

    func checkpointNow() {
        queue.async { self.checkpoint() }
    }

    func snapshot() -> TransferSnapshot {
        lock.withLock {
            TransferSnapshot(
                progress: lastProgress, downloadedBytes: written, totalBytes: total, connections: fetching ? 1 : 0,
                canResume: file == nil ? nil : total != nil,
                segments: total.map { [Segment(index: 0, start: 0, end: $0 - 1, next: written)] } ?? []
            )
        }
    }

    // MARK: - Running

    private var stopped: Bool {
        lock.withLock { stopReason != nil }
    }

    private func run() async throws {
        let connection = try FTPClient.Connection()
        let info = try await signedIn { try FTPClient.info(self.url, signIn: $0, on: connection) }
        if stopped { return finalizeStop() }
        let stamp = info.modified.map { String(Int64($0.timeIntervalSince1970)) }
        if let saved = try? store.loadHTTPState(id: id, part: target.part),
           FileManager.default.fileExists(atPath: saved.partPath),
           saved.total == info.size, saved.lastModified == stamp {
            let done = SegmentPlanner.written(saved.segments)
            let file = try PartFile.open(at: URL(fileURLWithPath: saved.partPath), size: saved.total, alreadyWritten: done)
            lock.withLock {
                self.file = file
                total = saved.total
                written = done
                self.stamp = stamp
            }
        } else {
            // What was there belongs to another version of the file.
            if let old = try? store.partPaths(id: id)[target.part], old.hasSuffix("." + PartFile.fileExtension) {
                try? FileManager.default.removeItem(atPath: old)
            }
            let partURL: URL
            switch target.destination {
            case .folder(let folder, let fileName):
                let name = FilenameResolver.sanitize(fileName ?? url.lastPathComponent)
                partURL = HTTPTransfer.reservePartURL(finalName: name.isEmpty ? "download" : name, outputDir: folder)
            case .exact(let file):
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                partURL = file.appendingPathExtension(PartFile.fileExtension)
            }
            try? store.setPartPath(id: id, part: target.part, path: partURL.path)
            let file = try PartFile.open(at: partURL, size: info.size)
            lock.withLock {
                self.file = file
                total = info.size
                written = 0
                self.stamp = stamp
            }
            checkpoint()
        }
        if stopped { return finalizeStop() }
        startTimer()

        var attempts = 0
        while true {
            let offset = lock.withLock { written }
            if let total = lock.withLock({ total }), offset >= total { break }
            do {
                lock.withLock { fetching = true }
                defer { lock.withLock { fetching = false } }
                let signIn = lock.withLock { self.signIn }
                try await FTPClient.onOwnThread { [self] in
                    try FTPClient.fetch(
                        url, signIn: signIn, on: connection, offset: offset, stall: Int(settings.stallTimeout),
                        write: { self.receive($0) }, shouldStop: { self.lock.withLock { self.stopReason != nil || self.reconnecting } }
                    )
                }
                let (got, total) = lock.withLock { (written, self.total) }
                guard let total, got < total else { break }
                throw FTPError.failed(code: 18, message: "The connection closed before the end of the file.")
            } catch {
                if stopped { return finalizeStop() }
                if let writeError = lock.withLock({ self.writeError }) { throw writeError }
                if lock.withLock({ defer { reconnecting = false }; return reconnecting }) { continue }
                // Without a size there is nothing to continue from.
                guard lock.withLock({ total }) != nil, (error as? FTPError)?.isRetryable == true else { throw error }
                attempts = lock.withLock { written } > offset ? 1 : attempts + 1
                guard let delay = settings.retry.delay(attempt: attempts, retryAfter: nil) else { throw error }
                let until = ProcessInfo.processInfo.systemUptime + delay
                while ProcessInfo.processInfo.systemUptime < until, !stopped {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                if stopped { return finalizeStop() }
            }
        }
        complete()
    }

    /// On the request's thread: writes what arrived, then waits out the
    /// speed limits. False ends the request.
    private func receive(_ buffer: UnsafeRawBufferPointer) -> Bool {
        let ok: Bool = lock.withLock {
            guard stopReason == nil, !reconnecting, let file else { return false }
            do {
                try file.write(Data(buffer), at: written)
                written += Int64(buffer.count)
                return true
            } catch {
                writeError = error
                return false
            }
        }
        guard ok else { return false }
        var wait = limiter.consume(buffer.count, for: id, host: host)
        while wait > 0, !stopped {
            Thread.sleep(forTimeInterval: min(wait, 0.1))
            wait -= 0.1
        }
        return true
    }

    /// Runs `body` with the link's user name and password, else the
    /// server's anonymous sign-in; when the server refuses, asks the
    /// credential provider, up to three answers.
    private func signedIn<T: Sendable>(_ body: @escaping @Sendable (FTPClient.SignIn?) throws -> T) async throws -> T {
        var refused = 0
        while true {
            let current = lock.withLock { signIn }
            do {
                return try await FTPClient.onOwnThread { try body(current) }
            } catch FTPError.needsSignIn {
                guard refused < 3, !stopped, let provider = settings.credentials,
                      let answer = await provider.credential(
                          for: HTTPAuthChallenge(host: host, port: port, realm: nil, failures: refused)
                      )
                else { throw FTPError.needsSignIn }
                lock.withLock { signIn = (answer.user, answer.password) }
                refused += 1
            }
        }
    }

    // MARK: - Progress

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: settings.tickInterval)
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.withLock { self.timer = timer }
        timer.resume()
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let (written, total) = lock.withLock { (self.written, self.total) }
        samples.append((now, written))
        samples.removeAll { now - $0.time > 3 }
        var speed: Double = 0
        if let first = samples.first, now - first.time > 0.2 {
            speed = Double(written - first.written) / (now - first.time)
        }
        lock.withLock { lastProgress = .transfer(written: written, total: total, bytesPerSecond: speed) }
        onProgress(HTTPTransfer.Progress(written: written, total: total, bytesPerSecond: speed))
        if now - lock.withLock({ lastCheckpointAt }) >= settings.checkpointInterval { checkpoint() }
    }

    /// Flushes the file, then stores how far it got.
    private func checkpoint() {
        let state: (file: PartFile, written: Int64, total: Int64?, stamp: String?)? = lock.withLock {
            lastCheckpointAt = ProcessInfo.processInfo.systemUptime
            guard !isFinished, let file else { return nil }
            return (file, written, total, stamp)
        }
        guard let state else { return }
        state.file.sync()
        if let total = state.total {
            let saved = HTTPTransferState(
                partPath: state.file.url.path, total: total, etag: nil, lastModified: state.stamp,
                segments: [Segment(index: 0, start: 0, end: total - 1, next: state.written)]
            )
            try? store.saveHTTPState(
                id: id, part: target.part, saved, rowProgress: target.ownsRow ? (state.written, total) : nil
            )
        } else if target.ownsRow {
            try? store.setProgress(id: id, written: state.written, total: nil)
        }
    }

    // MARK: - Ending

    /// Takes the end for this call; false when another already took it.
    private func end() -> Bool {
        lock.withLock {
            guard !ended else { return false }
            ended = true
            timer?.cancel()
            timer = nil
            return true
        }
    }

    private func finalizeStop() {
        guard end() else { return }
        let reason = lock.withLock { stopReason }
        if reason == .pause, lock.withLock({ total }) != nil {
            checkpoint()
            lock.withLock { isFinished = true }
            lock.withLock { file }?.close()
            if target.ownsRow { limiter.forget(id) }
            onFinish(.paused)
            return
        }
        lock.withLock { isFinished = true }
        discardData()
        if target.ownsRow { limiter.forget(id) }
        onFinish(reason == .pause ? .paused : .canceled)
    }

    private func fail(_ message: String) {
        guard end() else { return }
        // A file of known size keeps its bytes for Retry.
        if lock.withLock({ total }) != nil {
            checkpoint()
            lock.withLock { isFinished = true }
            lock.withLock { file }?.close()
        } else {
            lock.withLock { isFinished = true }
            discardData()
        }
        if target.ownsRow { limiter.forget(id) }
        onFinish(.failed(message: message, status: nil))
    }

    private func complete() {
        guard end() else { return }
        lock.withLock { isFinished = true }
        guard let file = lock.withLock({ self.file }) else { return }
        file.close()
        switch HTTPTransfer.place(file.url, expected: lock.withLock { total }, target: target, source: url) {
        case .placed(let destination, let size):
            try? store.clearHTTPState(id: id, part: target.part)
            if target.ownsRow {
                try? store.setProgress(id: id, written: size, total: size)
                limiter.forget(id)
            }
            onProgress(HTTPTransfer.Progress(written: size, total: size, bytesPerSecond: 0))
            onFinish(.completed(path: destination.path))
        case .failed(let message, let discard):
            if discard {
                discardData()
                if target.ownsRow { limiter.forget(id) }
            }
            onFinish(.failed(message: message, status: nil))
        }
    }

    private func discardData() {
        let path = lock.withLock { file?.url.path } ?? (try? store.partPaths(id: id)[target.part])
        lock.withLock { file }?.close()
        if let path, path.hasSuffix("." + PartFile.fileExtension) {
            try? FileManager.default.removeItem(atPath: path)
        }
        try? store.clearHTTPState(id: id, part: target.part)
    }
}
