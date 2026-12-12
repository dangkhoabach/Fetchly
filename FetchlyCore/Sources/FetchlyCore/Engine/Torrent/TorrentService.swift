import Foundation
import os

/// How requests reach the service.
package protocol TorrentServiceTransport: Sendable {
    /// Goes up each time the service stops: sessions opened before belong
    /// to a service that is gone.
    var generation: Int { get }
    /// The encoded reply, or nil when the service went away.
    func send(_ request: Data) -> Data?
}

/// libtorrent in the app's torrent service, reached over XPC. A crash
/// there ends the session, which the engine reads as `.sessionLost`; the
/// next session starts the service again.
public final class ServiceTorrentBackend: TorrentBackend {
    let transport: any TorrentServiceTransport

    package init(transport: any TorrentServiceTransport) {
        self.transport = transport
    }

    /// The torrent service inside Fetchly.app.
    public static let appServiceName = "com.dangkhoabach.dkb-downloader.torrent"

    /// The XPC service of this name, inside the app's bundle.
    public convenience init(xpcServiceName: String) {
        self.init(transport: XPCTorrentTransport(serviceName: xpcServiceName))
    }

    func call(_ request: TorrentServiceRequest) -> TorrentServiceReply? {
        guard let data = TorrentServiceCodec.encode(request), let reply = transport.send(data) else { return nil }
        return TorrentServiceCodec.decode(TorrentServiceReply.self, from: reply)
    }

    public func openSession(_ settings: TorrentSettings) throws -> any TorrentSessionHandle {
        guard case .session(let token)? = call(.open(settings)) else { throw TorrentError.sessionUnavailable }
        // Read after the open: a service that stopped before it answers
        // with `.noSession` on the first call.
        return RemoteTorrentSession(backend: self, token: token, generation: transport.generation)
    }

    public func parse(_ data: Data) throws -> TorrentInfo {
        switch call(.parse(data)) {
        case .info(let info)?: return info
        case .failed(let message)?: throw TorrentError.rejected(message)
        default: throw TorrentError.sessionUnavailable
        }
    }

    public func magnetLink(for data: Data) -> String? {
        guard case .text(let link)? = call(.magnetLink(data)) else { return nil }
        return link
    }

    public func infoHash(ofMagnet magnet: String) -> String? {
        guard case .text(let hash)? = call(.infoHash(magnet: magnet)) else { return nil }
        return hash
    }

    /// The service makes it while this thread asks how far it got, a few
    /// times a second.
    public func createTorrent(_ params: TorrentCreateParams, progress: (Double) -> Bool) throws -> Data {
        let job = Int.random(in: 1...Int.max)
        let reply = OSAllocatedUnfairLock<TorrentServiceReply??>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            let answer = self.call(.create(params, job: job))
            reply.withLock { $0 = .some(answer) }
            done.signal()
        }
        var stopped = false
        while done.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            guard !stopped, case .fraction(let fraction)? = call(.createProgress(job: job)) else { continue }
            if !progress(fraction) {
                stopped = true
                _ = call(.cancelCreate(job: job))
            }
        }
        switch reply.withLock({ $0 }) ?? nil {
        case .data(let data?)?: return data
        case .failed(let message)?: throw message == "\(TorrentError.cancelled)" ? TorrentError.cancelled : TorrentError.rejected(message)
        default: throw TorrentError.sessionUnavailable
        }
    }
}

/// A session in the torrent service. Once the service is gone it answers
/// nothing and its alerts are `.sessionLost`.
final class RemoteTorrentSession: TorrentSessionHandle, @unchecked Sendable {
    private let backend: ServiceTorrentBackend
    private let token: Int
    private let generation: Int
    private let lost = OSAllocatedUnfairLock(initialState: false)

    init(backend: ServiceTorrentBackend, token: Int, generation: Int) {
        self.backend = backend
        self.token = token
        self.generation = generation
    }

    deinit {
        if !lost.withLock({ $0 }) { _ = backend.call(.close(session: token)) }
    }

    private func call(_ request: TorrentServiceRequest) -> TorrentServiceReply? {
        guard !lost.withLock({ $0 }) else { return nil }
        if backend.transport.generation == generation, let reply = backend.call(request) {
            if case .noSession = reply {} else { return reply }
        }
        lost.withLock { $0 = true }
        return nil
    }

    func apply(_ settings: TorrentSettings) {
        _ = call(.apply(session: token, settings))
    }

    var listenPort: Int {
        guard case .number(let port)? = call(.listenPort(session: token)) else { return 0 }
        return port
    }

    func add(_ params: TorrentAddParams) throws {
        switch call(.add(session: token, params)) {
        case .done?: return
        case .failed(let message)?: throw TorrentError.rejected(message)
        default: throw TorrentError.sessionUnavailable
        }
    }

    func status(id: Int64) -> TorrentStatus? {
        guard case .status(let status)? = call(.status(session: token, id: id)) else { return nil }
        return status
    }

    func pause(id: Int64) { _ = call(.pause(session: token, id: id)) }
    func resume(id: Int64) { _ = call(.resume(session: token, id: id)) }
    func remove(id: Int64, deleteFiles: Bool) { _ = call(.remove(session: token, id: id, deleteFiles: deleteFiles)) }
    func saveResume(id: Int64) { _ = call(.saveResume(session: token, id: id)) }

    func connectPeer(id: Int64, host: String, port: Int) {
        _ = call(.connectPeer(session: token, id: id, host: host, port: port))
    }

    func setLimits(id: Int64, download: Int64?, upload: Int64?) {
        _ = call(.setLimits(session: token, id: id, download: download, upload: upload))
    }

    func setSequential(id: Int64, _ sequential: Bool) {
        _ = call(.setSequential(session: token, id: id, sequential: sequential))
    }

    func setFilePriorities(id: Int64, _ priorities: [UInt8]) {
        _ = call(.setFilePriorities(session: token, id: id, priorities: priorities))
    }

    func forceRecheck(id: Int64) { _ = call(.forceRecheck(session: token, id: id)) }
    func moveStorage(id: Int64, to path: String) { _ = call(.moveStorage(session: token, id: id, path: path)) }

    func peers(id: Int64) -> [TorrentPeer] {
        guard case .peers(let peers)? = call(.peers(session: token, id: id)) else { return [] }
        return peers
    }

    func trackers(id: Int64) -> [TorrentTracker] {
        guard case .trackers(let trackers)? = call(.trackers(session: token, id: id)) else { return [] }
        return trackers
    }

    func setTrackers(id: Int64, _ trackers: [TorrentTrackerEntry]) {
        _ = call(.setTrackers(session: token, id: id, trackers: trackers))
    }

    func pieces(id: Int64) -> [Bool] {
        guard case .pieces(let pieces)? = call(.pieces(session: token, id: id)) else { return [] }
        return pieces.map { $0 != 0 }
    }

    func files(id: Int64) -> [TorrentFile] {
        guard case .files(let files)? = call(.files(session: token, id: id)) else { return [] }
        return files
    }

    func torrentFile(id: Int64) -> Data? {
        guard case .data(let data)? = call(.torrentFile(session: token, id: id)) else { return nil }
        return data
    }

    func setIPFilter(_ filter: TorrentIPFilter) {
        _ = call(.setIPFilter(session: token, filter))
    }

    func popAlerts() -> [TorrentAlert] {
        if case .alerts(let alerts)? = call(.popAlerts(session: token)) { return alerts }
        return lost.withLock { $0 } ? [.sessionLost] : []
    }
}

/// The XPC connection to the torrent service, made on first use. launchd
/// starts the service again on the next message after it stopped.
final class XPCTorrentTransport: TorrentServiceTransport, @unchecked Sendable {
    private let serviceName: String
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var currentGeneration = 0

    init(serviceName: String) {
        self.serviceName = serviceName
    }

    var generation: Int {
        lock.withLock { currentGeneration }
    }

    func send(_ request: Data) -> Data? {
        final class Box: @unchecked Sendable { var reply: Data? }
        let box = Box()
        let proxy = makeConnection().synchronousRemoteObjectProxyWithErrorHandler { _ in } as? TorrentServiceXPC
        proxy?.call(request) { box.reply = $0 }
        return box.reply
    }

    private func makeConnection() -> NSXPCConnection {
        lock.withLock {
            if let connection { return connection }
            let connection = NSXPCConnection(serviceName: serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: TorrentServiceXPC.self)
            connection.interruptionHandler = { [weak self] in
                guard let self else { return }
                lock.withLock { currentGeneration += 1 }
            }
            connection.invalidationHandler = { [weak self] in
                guard let self else { return }
                lock.withLock {
                    self.connection = nil
                    currentGeneration += 1
                }
            }
            connection.resume()
            self.connection = connection
            return connection
        }
    }
}
