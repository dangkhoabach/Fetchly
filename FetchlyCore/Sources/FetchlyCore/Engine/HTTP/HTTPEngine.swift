import Foundation

/// Downloads files straight from their URL with several connections, and
/// continues them after a pause, a quit or a crash from what is on disk.
public actor HTTPEngine: DownloadEngine {
    public nonisolated let kind = DownloadKind.http
    public nonisolated let events: AsyncStream<EngineEvent>
    private let eventsContinuation: AsyncStream<EngineEvent>.Continuation

    private let store: any HTTPStateStore
    private let hosts: HostPolicy
    private let limiter = RateLimiter()
    private var settings: HTTPTransfer.Settings
    private var transfers: [Int64: HTTPTransfer] = [:]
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
    }

    /// For tests: shorter timers and smaller segments.
    init(store: any HTTPStateStore, settings: HTTPTransfer.Settings, perHostConnections: Int = 8) {
        self.store = store
        self.hosts = HostPolicy(defaultCap: perHostConnections, knownCaps: (try? store.hostCaps()) ?? [:])
        self.settings = settings
        var continuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
    }

    /// Bytes per second over every file; nil for no limit.
    public func setSpeedLimit(_ bytesPerSecond: Int64?) {
        limiter.setGlobalRate(bytesPerSecond)
    }

    public func start(_ job: DownloadJob) throws {
        var settings = self.settings
        if let connections = job.request.connections, connections > 0 {
            settings.connections = min(16, connections)
            settings.automatic = false
        }
        let id = job.id
        let continuation = eventsContinuation
        let transfer = try HTTPTransfer(
            id: id, request: job.request, settings: settings, store: store, hosts: hosts, limiter: limiter,
            onProgress: { continuation.yield(.progress(id: id, progress: $0)) },
            onFinish: { [weak self] outcome in
                switch outcome {
                case .completed(let path): continuation.yield(.completed(id: id, outputPath: path))
                case .failed(let message): continuation.yield(.failed(id: id, message: message))
                case .paused: continuation.yield(.paused(id: id))
                case .canceled: continuation.yield(.canceled(id: id))
                }
                Task { await self?.forget(id) }
            }
        )
        transfers[id] = transfer
        transfer.start()
    }

    public func pause(id: Int64) {
        transfers[id]?.pause()
    }

    public func cancel(id: Int64, deleteData: Bool) {
        transfers[id]?.cancel()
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
        transfers[id]?.snapshot()
    }

    /// Removes what a stopped download left: its part file and checkpoints.
    public func discard(id: Int64) {
        if let path = try? store.partPath(id: id), path.hasSuffix("." + PartFile.fileExtension) {
            try? FileManager.default.removeItem(atPath: path)
        }
        try? store.clearHTTPState(id: id)
    }

    private func forget(_ id: Int64) {
        transfers[id] = nil
    }
}
