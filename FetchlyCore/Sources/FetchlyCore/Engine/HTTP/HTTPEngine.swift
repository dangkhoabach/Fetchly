import Foundation

/// Downloads files straight from their URL with several connections, and
/// continues them after a pause, a quit or a crash from what is on disk.
/// FTP and FTPS links take one connection each.
public actor HTTPEngine: DownloadEngine {
    public nonisolated let kind = DownloadKind.http
    public nonisolated let events: AsyncStream<EngineEvent>
    private let eventsContinuation: AsyncStream<EngineEvent>.Continuation

    private let store: any HTTPStateStore
    private let hosts: HostPolicy
    private let limiter = RateLimiter()
    private var speedLimit: Int64?
    private var settings: HTTPTransfer.Settings
    /// A file download is part 0 of its row; a media download has a part
    /// per format.
    private struct Key: Hashable {
        let id: Int64
        let part: Int
    }

    private var transfers: [Key: any FileTransfer] = [:]
    private var hostRules: [HostRule] = []
    private var pathWatcher: NetworkPathWatcher?

    /// - Parameters:
    ///   - connections: most connections per file; nil starts with two and
    ///     adds more while the speed keeps growing, up to eight.
    ///   - perHostConnections: most connections to one host, over all files.
    ///   - credentials: answers servers that ask for a user name and password.
    public init(
        store: any HTTPStateStore, userAgent: String = "Fetchly (Macintosh; macOS)",
        connections: Int? = nil, perHostConnections: Int = 8, credentials: (any HTTPCredentialProvider)? = nil
    ) {
        self.store = store
        self.hosts = HostPolicy(defaultCap: perHostConnections, knownCaps: (try? store.hostCaps()) ?? [:])
        var settings = HTTPTransfer.Settings()
        settings.userAgent = userAgent
        settings.connections = connections ?? 8
        settings.automatic = connections == nil
        settings.credentials = credentials
        self.settings = settings
        var continuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
        let rules = (try? store.hostRules()) ?? []
        hostRules = rules
        hosts.setRules(rules)
        limiter.setHostRates(rules)
    }

    /// For tests: shorter timers and smaller segments.
    init(store: any HTTPStateStore, settings: HTTPTransfer.Settings, perHostConnections: Int = 8) {
        self.store = store
        self.hosts = HostPolicy(defaultCap: perHostConnections, knownCaps: (try? store.hostCaps()) ?? [:])
        self.settings = settings
        var continuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
        let rules = (try? store.hostRules()) ?? []
        hostRules = rules
        hosts.setRules(rules)
        limiter.setHostRates(rules)
    }

    /// Reads the server rules again after they were edited. Connection
    /// numbers and speed limits apply at once; headers from the next start.
    public func reloadHostRules() {
        let rules = (try? store.hostRules()) ?? []
        hostRules = rules
        hosts.setRules(rules)
        hosts.setLearnedCaps((try? store.hostCaps()) ?? [:])
        limiter.setHostRates(rules)
        if rules.contains(where: { $0.rateLimit != nil }) {
            for transfer in transfers.values { transfer.limitChanged() }
        }
    }

    /// Bytes per second over every file; nil for no limit. Setting the
    /// same limit again changes nothing, so open connections stay open.
    public func setSpeedLimit(_ bytesPerSecond: Int64?) {
        guard bytesPerSecond != speedLimit else { return }
        speedLimit = bytesPerSecond
        limiter.setGlobalRate(bytesPerSecond)
        if bytesPerSecond != nil {
            for transfer in transfers.values { transfer.limitChanged() }
        }
    }

    /// Connections per file for transfers that start from now on; nil
    /// starts with two and adds more while the speed keeps growing.
    public func setConnections(_ connections: Int?) {
        settings.connections = connections.map { min(16, max(1, $0)) } ?? 8
        settings.automatic = connections == nil
    }

    public func setPerHostConnections(_ connections: Int) {
        hosts.setDefaultCap(connections)
    }

    public func start(_ job: DownloadJob) throws {
        try run(job, tried: [job.request.url])
    }

    /// `tried`: the addresses that already failed in this run, so the
    /// mirrors are each tried once.
    private func run(_ job: DownloadJob, tried: Set<String>) throws {
        var settings = self.settings
        if let connections = job.request.connections, connections > 0 {
            settings.connections = min(16, connections)
            settings.automatic = false
        }
        let id = job.id
        let continuation = eventsContinuation
        try startTransfer(
            id: id, target: HTTPTransfer.Target(request: job.request), settings: settings,
            onProgress: { progress in
                continuation.yield(.progress(id: id, progress: .transfer(
                    written: progress.written, total: progress.total, bytesPerSecond: progress.bytesPerSecond
                )))
            },
            onFinish: { [weak self] outcome in
                if case .failed(let message, _) = outcome, let self,
                   let next = ([job.request.url] + (job.request.mirrors ?? [])).first(where: { !tried.contains($0) }) {
                    Task { await self.switchMirror(job, to: next, tried: tried, after: message) }
                    return
                }
                switch outcome {
                case .completed(let path): continuation.yield(.completed(id: id, outputPath: path))
                case .failed(let message, _): continuation.yield(.failed(id: id, message: message))
                case .paused: continuation.yield(.paused(id: id))
                case .canceled: continuation.yield(.canceled(id: id))
                }
            }
        )
    }

    /// Goes on from the next mirror with the bytes so far: a server's
    /// validators mean nothing to another server, so they are dropped, and
    /// the size still has to match. The request keeps the new order, so a
    /// later resume starts from the mirror that worked.
    private func switchMirror(_ job: DownloadJob, to next: String, tried: Set<String>, after message: String) {
        var request = job.request
        let all = [request.url] + (request.mirrors ?? [])
        request.url = next
        request.mirrors = all.filter { $0 != next }
        try? store.updateRequest(id: job.id) {
            $0.url = request.url
            $0.mirrors = request.mirrors
        }
        if var state = try? store.loadHTTPState(id: job.id, part: 0) {
            state.etag = nil
            state.lastModified = nil
            try? store.saveHTTPState(id: job.id, part: 0, state, rowProgress: nil)
        }
        let host = URL(string: next)?.host ?? next
        try? store.appendLog(id: job.id, .mirrorSwitched, detail: "\(host) (\(message))")
        do {
            try run(DownloadJob(id: job.id, request: request, workDir: job.workDir), tried: tried.union([next]))
        } catch {
            eventsContinuation.yield(.failed(id: job.id, message: message))
        }
    }

    /// One format of a media download. Its progress and outcome go to the
    /// caller, which adds the parts up; nothing goes to `events`. A 403 or
    /// 410 ends it at once, so the caller can ask for a fresh link.
    func startPart(
        id: Int64, target: HTTPTransfer.Target, maxRequestBytes: Int64?,
        onProgress: @escaping @Sendable (HTTPTransfer.Progress) -> Void,
        onFinish: @escaping @Sendable (HTTPTransfer.Outcome) -> Void
    ) throws {
        var settings = self.settings
        settings.maxRequestBytes = maxRequestBytes
        settings.forbiddenIsFinal = true
        try startTransfer(id: id, target: target, settings: settings, onProgress: onProgress, onFinish: onFinish)
    }

    private func startTransfer(
        id: Int64, target: HTTPTransfer.Target, settings: HTTPTransfer.Settings,
        onProgress: @escaping @Sendable (HTTPTransfer.Progress) -> Void,
        onFinish: @escaping @Sendable (HTTPTransfer.Outcome) -> Void
    ) throws {
        let key = Key(id: id, part: target.part)
        var target = target
        if let host = URL(string: target.url)?.host, let rule = HostRule.matching(host, in: hostRules) {
            let own = Set(target.headers.keys.map { $0.lowercased() })
            for (name, value) in rule.headers where !own.contains(name.lowercased()) {
                target.headers[name] = value
            }
        }
        let box = TransferBox()
        let finish: @Sendable (HTTPTransfer.Outcome) -> Void = { [weak self] outcome in
            onFinish(outcome)
            Task { await self?.forget(key, box.transfer) }
        }
        let transfer: any FileTransfer = if FTPClient.handles(target.url) {
            try FTPTransfer(
                id: id, target: target, settings: settings, store: store, limiter: limiter,
                onProgress: onProgress, onFinish: finish
            )
        } else {
            try HTTPTransfer(
                id: id, target: target, settings: settings, store: store, hosts: hosts, limiter: limiter,
                onProgress: onProgress, onFinish: finish
            )
        }
        box.transfer = transfer
        transfers[key] = transfer
        transfer.start()
    }

    /// Pauses every part of the row.
    public func pause(id: Int64) {
        for (key, transfer) in transfers where key.id == id { transfer.pause() }
    }

    /// Cancels every part of the row; their part files go.
    public func cancel(id: Int64, deleteData: Bool) {
        for (key, transfer) in transfers where key.id == id { transfer.cancel() }
    }

    /// Bytes per second for one row, all its parts together; nil for none.
    func setRate(_ bytesPerSecond: Int64?, for id: Int64) {
        limiter.setRate(bytesPerSecond, for: id)
        if bytesPerSecond != nil {
            for (key, transfer) in transfers where key.id == id { transfer.limitChanged() }
        }
    }

    func isRunning(id: Int64) -> Bool {
        transfers.keys.contains { $0.id == id }
    }

    /// Every running file opens its connections again from where they are.
    public func networkChanged() {
        for transfer in transfers.values { transfer.reconnect() }
    }

    /// Every running file stores its progress now.
    public func checkpointAll() {
        for transfer in transfers.values { transfer.checkpointNow() }
    }

    /// Watches for the Mac moving to another network (Wi-Fi to Ethernet,
    /// another Wi-Fi, a VPN), after which open connections can hang: they
    /// are opened again at once instead of waiting for the stall timeout.
    public func startWatchingNetwork() {
        guard pathWatcher == nil else { return }
        pathWatcher = NetworkPathWatcher { [weak self] in
            Task { await self?.networkChanged() }
        }
    }

    public func snapshot(id: Int64) -> TransferSnapshot? {
        transfers[Key(id: id, part: 0)]?.snapshot()
    }

    func snapshot(id: Int64, part: Int) -> TransferSnapshot? {
        transfers[Key(id: id, part: part)]?.snapshot()
    }

    /// Removes what a stopped download left: its part files and checkpoints.
    public func discard(id: Int64) {
        for path in ((try? store.partPaths(id: id)) ?? [:]).values where path.hasSuffix("." + PartFile.fileExtension) {
            try? FileManager.default.removeItem(atPath: path)
        }
        try? store.clearHTTPState(id: id)
        limiter.forget(id)
    }

    /// Only if it is still the transfer that finished: the same part may
    /// already have been started again.
    private func forget(_ key: Key, _ transfer: (any FileTransfer)?) {
        if let transfer, transfers[key] === transfer { transfers[key] = nil }
    }
}

/// Lets a transfer's finish callback name the transfer it belongs to.
private final class TransferBox: @unchecked Sendable {
    weak var transfer: (any FileTransfer)?
}

/// One file the engine downloads: over HTTP, or from an FTP server.
protocol FileTransfer: AnyObject, Sendable {
    func start()
    func pause()
    func cancel()
    func snapshot() -> TransferSnapshot
    /// Opens the connections again, for a network that changed.
    func reconnect()
    func limitChanged()
    func checkpointNow()
}

extension HTTPTransfer: FileTransfer {}
