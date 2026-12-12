import FetchlyTorrentProtocol
import Foundation

/// Answers the app's requests with libtorrent. One per connection: when the
/// app goes, its sessions close.
package final class TorrentServiceHandler: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [Int: TorrentSession] = [:]
    private var nextToken = 1
    private var creations: [Int: Creation] = [:]

    /// A torrent being made: how far it got, and whether to stop.
    private final class Creation: @unchecked Sendable {
        var fraction = 0.0
        var cancelled = false
    }

    package init() {}

    package func handle(_ request: Data) -> Data? {
        guard let request = TorrentServiceCodec.decode(TorrentServiceRequest.self, from: request) else { return nil }
        return TorrentServiceCodec.encode(handle(request))
    }

    package func handle(_ request: TorrentServiceRequest) -> TorrentServiceReply {
        switch request {
        case .open(let settings):
            guard let session = TorrentSession(settings: settings) else {
                return .failed(TorrentError.sessionUnavailable.description)
            }
            return lock.withLock {
                let token = nextToken
                nextToken += 1
                sessions[token] = session
                return .session(token)
            }
        case .close(let token):
            let session = lock.withLock { sessions.removeValue(forKey: token) }
            Self.release(session)
            return .done
        case .parse(let data):
            do { return .info(try TorrentInfo.parse(data)) } catch { return .failed("\(error)") }
        case .magnetLink(let data):
            return .text(TorrentInfo.magnetLink(for: data))
        case .infoHash(let magnet):
            return .text(TorrentInfo.infoHash(ofMagnet: magnet))
        case .create(let params, let job):
            let creation = Creation()
            lock.withLock { creations[job] = creation }
            defer { lock.withLock { creations[job] = nil } }
            do {
                return .data(try TorrentInfo.create(params) { fraction in
                    self.lock.withLock {
                        creation.fraction = fraction
                        return !creation.cancelled
                    }
                })
            } catch {
                return .failed("\(error)")
            }
        case .createProgress(let job):
            return .fraction(lock.withLock { creations[job]?.fraction ?? 0 })
        case .cancelCreate(let job):
            lock.withLock { creations[job]?.cancelled = true }
            return .done
        case .setIPFilter(let token, let filter):
            return with(token) { $0.setIPFilter(filter); return .done }
        case .apply(let token, let settings):
            return with(token) { $0.apply(settings); return .done }
        case .listenPort(let token):
            return with(token) { .number($0.listenPort) }
        case .add(let token, let params):
            return with(token) { session in
                do { try session.add(params); return .done } catch { return .failed("\(error)") }
            }
        case .status(let token, let id):
            return with(token) { .status($0.status(id: id)) }
        case .pause(let token, let id):
            return with(token) { $0.pause(id: id); return .done }
        case .resume(let token, let id):
            return with(token) { $0.resume(id: id); return .done }
        case .remove(let token, let id, let deleteFiles):
            return with(token) { $0.remove(id: id, deleteFiles: deleteFiles); return .done }
        case .saveResume(let token, let id):
            return with(token) { $0.saveResume(id: id); return .done }
        case .connectPeer(let token, let id, let host, let port):
            return with(token) { $0.connectPeer(id: id, host: host, port: port); return .done }
        case .setLimits(let token, let id, let download, let upload):
            return with(token) { $0.setLimits(id: id, download: download, upload: upload); return .done }
        case .setSequential(let token, let id, let sequential):
            return with(token) { $0.setSequential(id: id, sequential); return .done }
        case .setFilePriorities(let token, let id, let priorities):
            return with(token) { $0.setFilePriorities(id: id, priorities); return .done }
        case .forceRecheck(let token, let id):
            return with(token) { $0.forceRecheck(id: id); return .done }
        case .moveStorage(let token, let id, let path):
            return with(token) { $0.moveStorage(id: id, to: path); return .done }
        case .peers(let token, let id):
            return with(token) { .peers($0.peers(id: id)) }
        case .trackers(let token, let id):
            return with(token) { .trackers($0.trackers(id: id)) }
        case .setTrackers(let token, let id, let trackers):
            return with(token) { $0.setTrackers(id: id, trackers); return .done }
        case .pieces(let token, let id):
            return with(token) { .pieces(Data($0.pieces(id: id).map { $0 ? 1 : 0 })) }
        case .files(let token, let id):
            return with(token) { .files($0.files(id: id)) }
        case .torrentFile(let token, let id):
            return with(token) { .data($0.torrentFile(id: id)) }
        case .popAlerts(let token):
            return with(token) { .alerts($0.popAlerts()) }
        }
    }

    /// Closes every session, as when the app goes away.
    package func closeAll() {
        let all = lock.withLock {
            defer { sessions = [:] }
            return Array(sessions.values)
        }
        all.forEach(Self.release)
    }

    private func with(_ token: Int, _ body: (TorrentSession) -> TorrentServiceReply) -> TorrentServiceReply {
        guard let session = lock.withLock({ sessions[token] }) else { return .noSession }
        return body(session)
    }

    /// libtorrent's close waits on trackers, so it happens off the caller.
    private static func release(_ session: TorrentSession?) {
        guard let session else { return }
        DispatchQueue.global(qos: .utility).async { withExtendedLifetime(session) {} }
    }
}

/// The torrent service's entry point: an XPC service inside the app, so
/// libtorrent and what peers send it stay out of the app's own process.
public enum TorrentService {
    public static func run() -> Never {
        let delegate = ListenerDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        // Never returns for a service.
        listener.resume()
        withExtendedLifetime(delegate) {}
        exit(0)
    }

    private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            // launchd lets only the app that holds the service connect.
            let exported = Exported()
            connection.exportedInterface = NSXPCInterface(with: TorrentServiceXPC.self)
            connection.exportedObject = exported
            connection.invalidationHandler = { exported.handler.closeAll() }
            connection.resume()
            return true
        }
    }

    private final class Exported: NSObject, TorrentServiceXPC, @unchecked Sendable {
        let handler = TorrentServiceHandler()

        func call(_ request: Data, reply: @escaping (Data?) -> Void) {
            // A connection's messages arrive one after another: making a
            // torrent, which can take minutes, answers from elsewhere so
            // the rest, and its own progress, go on.
            guard let decoded = TorrentServiceCodec.decode(TorrentServiceRequest.self, from: request) else {
                return reply(nil)
            }
            guard case .create = decoded else { return reply(TorrentServiceCodec.encode(handler.handle(decoded))) }
            final class Reply: @unchecked Sendable {
                let send: (Data?) -> Void
                init(_ send: @escaping (Data?) -> Void) { self.send = send }
            }
            let answer = Reply(reply)
            let handler = handler
            DispatchQueue.global(qos: .userInitiated).async {
                answer.send(TorrentServiceCodec.encode(handler.handle(decoded)))
            }
        }
    }
}
