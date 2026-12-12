import CLibtorrentShim
import FetchlyTorrentProtocol
import Foundation

/// The libtorrent session behind the C shim. libtorrent's calls are safe
/// from any thread; the engine still makes them from its actor only.
public final class TorrentSession: TorrentSessionHandle, @unchecked Sendable {
    private let session: OpaquePointer

    public init?(settings: TorrentSettings) {
        guard let session = Self.withCSettings(settings, { ft_session_new($0) }) else { return nil }
        self.session = session
    }

    deinit {
        ft_session_free(session)
    }

    public func apply(_ settings: TorrentSettings) {
        Self.withCSettings(settings) { ft_apply_settings(session, $0) }
    }

    public var listenPort: Int {
        Int(ft_listen_port(session))
    }

    public func add(_ params: TorrentAddParams) throws {
        var error = [CChar](repeating: 0, count: 256)
        let added = params.savePath.withCString { savePath in
            (params.magnet ?? "").withCString { magnetText in
                Self.withBytes(params.torrent) { torrentBytes in
                    Self.withBytes(params.resume) { resumeBytes in
                        (params.priorities ?? []).withUnsafeBufferPointer { prioritiesBuffer in
                            var raw = ft_add_params()
                            raw.id = params.id
                            raw.save_path = savePath
                            raw.torrent = torrentBytes.baseAddress
                            raw.torrent_size = torrentBytes.count
                            raw.magnet = params.magnet == nil ? nil : magnetText
                            raw.resume = resumeBytes.baseAddress
                            raw.resume_size = resumeBytes.count
                            raw.file_priorities = params.priorities == nil ? nil : prioritiesBuffer.baseAddress
                            raw.file_priority_count = prioritiesBuffer.count
                            raw.metadata_only = params.metadataOnly
                            raw.paused = params.paused
                            raw.sequential = params.sequential
                            return ft_add(session, &raw, &error, error.count)
                        }
                    }
                }
            }
        }
        if !added { throw TorrentError.rejected(Self.text(error)) }
    }

    public func status(id: Int64) -> TorrentStatus? {
        var raw = ft_status()
        guard ft_get_status(session, id, &raw) else { return nil }
        let state: TorrentStatus.State = switch raw.state {
        case FT_STATE_METADATA: .metadata
        case FT_STATE_DOWNLOADING: .downloading
        case FT_STATE_FINISHED: .finished
        case FT_STATE_SEEDING: .seeding
        default: .checking
        }
        let error = Self.text(raw.error)
        return TorrentStatus(
            state: state, paused: raw.paused, hasMetadata: raw.has_metadata, progress: raw.progress,
            wanted: raw.total_wanted, done: raw.total_done, allTimeUpload: raw.all_time_upload,
            allTimeDownload: raw.all_time_download, downloadRate: Int(raw.download_rate),
            uploadRate: Int(raw.upload_rate), peers: Int(raw.peers), seeds: Int(raw.seeds),
            piecesTotal: Int(raw.pieces_total), piecesDone: Int(raw.pieces_done),
            seedingSeconds: raw.seeding_seconds, name: Self.text(raw.name), error: error.isEmpty ? nil : error
        )
    }

    public func pause(id: Int64) { ft_pause(session, id) }
    public func resume(id: Int64) { ft_resume(session, id) }
    public func remove(id: Int64, deleteFiles: Bool) { ft_remove(session, id, deleteFiles) }
    public func saveResume(id: Int64) { ft_save_resume(session, id) }
    public func connectPeer(id: Int64, host: String, port: Int) { ft_connect_peer(session, id, host, Int32(port)) }

    /// Bytes per second; nil for no limit.
    public func setLimits(id: Int64, download: Int64?, upload: Int64?) {
        ft_set_limits(session, id, Self.rate(download), Self.rate(upload))
    }

    public func setSequential(id: Int64, _ sequential: Bool) {
        ft_set_sequential(session, id, sequential)
    }

    public func setFilePriorities(id: Int64, _ priorities: [UInt8]) {
        priorities.withUnsafeBufferPointer { ft_set_file_priorities(session, id, $0.baseAddress, $0.count) }
    }

    public func forceRecheck(id: Int64) { ft_force_recheck(session, id) }

    /// Answered by `.storageMoved` or `.storageMoveFailed`.
    public func moveStorage(id: Int64, to path: String) { ft_move_storage(session, id, path) }

    public func peers(id: Int64) -> [TorrentPeer] {
        var buffer = [ft_peer](repeating: ft_peer(), count: 200)
        let count = Int(ft_get_peers(session, id, &buffer, Int32(buffer.count)))
        return buffer.prefix(count).map {
            TorrentPeer(
                address: Self.text($0.address), client: Self.text($0.client), downloadRate: Int($0.download_rate),
                uploadRate: Int($0.upload_rate), progress: Double($0.progress), isSeed: $0.seed,
                isIncoming: $0.incoming, isEncrypted: $0.encrypted, usesUTP: $0.utp
            )
        }
    }

    public func trackers(id: Int64) -> [TorrentTracker] {
        var buffer = [ft_tracker](repeating: ft_tracker(), count: 100)
        let count = Int(ft_get_trackers(session, id, &buffer, Int32(buffer.count)))
        return buffer.prefix(count).map {
            let state: TorrentTracker.State = switch $0.state {
            case FT_TRACKER_WORKING: .working
            case FT_TRACKER_UPDATING: .updating
            case FT_TRACKER_ERROR: .failed
            default: .idle
            }
            let message = Self.text($0.message)
            return TorrentTracker(
                url: Self.text($0.url), tier: Int($0.tier), state: state, message: message.isEmpty ? nil : message,
                seeds: $0.seeds < 0 ? nil : Int($0.seeds), peers: $0.peers < 0 ? nil : Int($0.peers),
                nextAnnounce: $0.next_announce < 0 ? nil : Int($0.next_announce)
            )
        }
    }

    /// Trackers in the order given, each with its tier.
    public func setTrackers(id: Int64, _ trackers: [TorrentTrackerEntry]) {
        let urls = trackers.map { strdup($0.url) }
        defer { urls.forEach { free($0) } }
        let tiers = trackers.map { Int32(clamping: $0.tier) }
        urls.map { UnsafePointer($0) }.withUnsafeBufferPointer { list in
            tiers.withUnsafeBufferPointer { ft_set_trackers(session, id, list.baseAddress, $0.baseAddress, list.count) }
        }
    }

    /// One value per piece, true for those the torrent has; empty before
    /// its metadata is known.
    public func pieces(id: Int64) -> [Bool] {
        let total = Int(ft_get_pieces(session, id, nil, 0))
        guard total > 0 else { return [] }
        var have = [UInt8](repeating: 0, count: total)
        let count = Int(ft_get_pieces(session, id, &have, Int32(total)))
        return have.prefix(min(count, total)).map { $0 != 0 }
    }

    /// Empty before the metadata is known.
    public func files(id: Int64) -> [TorrentFile] {
        Self.pages { first, buffer, count in ft_get_files(session, id, first, buffer, count) }
    }

    /// The metadata as .torrent bytes; nil before it is known.
    public func torrentFile(id: Int64) -> Data? {
        var data: UnsafeMutablePointer<UInt8>?
        var size = 0
        guard ft_torrent_file(session, id, &data, &size), let data else { return nil }
        defer { ft_free(data) }
        return Data(bytes: data, count: size)
    }

    public func setIPFilter(_ filter: TorrentIPFilter) {
        filter.v4.withUnsafeBytes { v4 in
            filter.v6.withUnsafeBytes { v6 in
                ft_set_ip_filter(
                    session, v4.bindMemory(to: UInt8.self).baseAddress, v4.count / 8,
                    v6.bindMemory(to: UInt8.self).baseAddress, v6.count / 32
                )
            }
        }
    }

    public func popAlerts() -> [TorrentAlert] {
        var buffer = [ft_alert](repeating: ft_alert(), count: 64)
        var alerts: [TorrentAlert] = []
        while true {
            let count = Int(ft_pop_alerts(session, &buffer, Int32(buffer.count)))
            for raw in buffer.prefix(count) {
                let message = Self.text(raw.message)
                switch raw.type {
                case FT_ALERT_METADATA: alerts.append(.metadata(id: raw.id))
                case FT_ALERT_FINISHED: alerts.append(.finished(id: raw.id))
                case FT_ALERT_ERROR: alerts.append(.error(id: raw.id, message: message))
                case FT_ALERT_RESUME_DATA:
                    alerts.append(.resumeData(id: raw.id, raw.data.map { Data(bytes: $0, count: raw.size) } ?? Data()))
                case FT_ALERT_RESUME_FAILED: alerts.append(.resumeFailed(id: raw.id, message: message))
                case FT_ALERT_LISTEN_FAILED: alerts.append(.listenFailed(message: message))
                case FT_ALERT_STORAGE_MOVED: alerts.append(.storageMoved(id: raw.id))
                case FT_ALERT_STORAGE_MOVE_FAILED: alerts.append(.storageMoveFailed(id: raw.id, message: message))
                default: break
                }
            }
            if count < buffer.count { return alerts }
        }
    }

    // MARK: - Helpers

    private static func withBytes<R>(_ data: Data?, _ body: (UnsafeRawBufferPointer) -> R) -> R {
        guard let data else { return body(UnsafeRawBufferPointer(start: nil, count: 0)) }
        return data.withUnsafeBytes(body)
    }

    private static func rate(_ value: Int64?) -> Int32 {
        guard let value, value > 0 else { return 0 }
        return Int32(clamping: value)
    }

    /// A fixed C string field, which Swift sees as a tuple.
    static func text<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    /// A buffer the shim wrote a C string into.
    static func text(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Reads a list the shim hands out a page at a time.
    static func pages(_ read: (Int32, UnsafeMutablePointer<ft_file>, Int32) -> Int32) -> [TorrentFile] {
        let pageSize: Int32 = 256
        var buffer = [ft_file](repeating: ft_file(), count: Int(pageSize))
        var files: [TorrentFile] = []
        var first: Int32 = 0
        while true {
            let total = buffer.withUnsafeMutableBufferPointer { read(first, $0.baseAddress!, pageSize) }
            let count = Int(min(pageSize, max(0, total - first)))
            files += buffer.prefix(count).map {
                TorrentFile(
                    path: text($0.path), size: $0.size, done: $0.done, priority: $0.priority, isPad: $0.pad,
                    firstPiece: Int($0.first_piece), lastPiece: Int($0.last_piece)
                )
            }
            first += pageSize
            if first >= total { return files }
        }
    }

    private static func withCSettings<R>(_ settings: TorrentSettings, _ body: (UnsafePointer<ft_settings>) -> R) -> R {
        settings.userAgent.withCString { userAgent in
            settings.peerFingerprint.withCString { fingerprint in
                (settings.interfaceName ?? "").withCString { interface in
                    var raw = ft_settings()
                    raw.user_agent = userAgent
                    raw.peer_fingerprint = fingerprint
                    raw.listen_port = Int32(settings.listenPort)
                    raw.interface_name = interface
                    raw.download_limit = rate(settings.downloadLimit)
                    raw.upload_limit = rate(settings.uploadLimit)
                    raw.connections_limit = Int32(settings.connectionsLimit ?? 0)
                    raw.dht = settings.dht
                    raw.local_discovery = settings.localDiscovery
                    raw.port_mapping = settings.portMapping
                    raw.require_encryption = settings.requireEncryption
                    raw.partial_extension = settings.partialExtension
                    return body(&raw)
                }
            }
        }
    }
}

/// Reading and making .torrent files with libtorrent, without a session.
extension TorrentInfo {
    static func parse(_ data: Data) throws -> TorrentInfo {
        var info = ft_info()
        var error = [CChar](repeating: 0, count: 256)
        var failure: String?
        let files = data.withUnsafeBytes { bytes in
            TorrentSession.pages { first, buffer, count in
                guard ft_parse_torrent(bytes.baseAddress, bytes.count, &info, first, buffer, count, &error, error.count) else {
                    failure = TorrentSession.text(error)
                    return 0
                }
                return info.file_count
            }
        }
        if let failure { throw TorrentError.rejected(failure) }
        return TorrentInfo(
            name: TorrentSession.text(info.name), totalSize: info.total_size,
            infoHash: TorrentSession.text(info.info_hash), isPrivate: info.is_private, files: files
        )
    }

    /// A magnet link that names the same torrent.
    static func magnetLink(for data: Data) -> String? {
        let link = data.withUnsafeBytes { ft_magnet_link($0.baseAddress, $0.count) }
        guard let link else { return nil }
        defer { ft_free(link) }
        return String(cString: link)
    }

    /// The info-hash a magnet link names, as `infoHash` gives it.
    static func infoHash(ofMagnet magnet: String) -> String? {
        var hash = [CChar](repeating: 0, count: 41)
        guard ft_magnet_info_hash(magnet, &hash) else { return nil }
        return TorrentSession.text(hash)
    }

    /// .torrent bytes for a file or a folder. `progress` hears the share
    /// of pieces hashed; returning false stops the work.
    static func create(_ params: TorrentCreateParams, progress: (Double) -> Bool) throws -> Data {
        final class Context {
            let progress: (Double) -> Bool
            init(_ progress: @escaping (Double) -> Bool) { self.progress = progress }
        }
        let trackers = params.trackers.map { strdup($0.url) }
        let seeds = params.webSeeds.map { strdup($0) }
        defer { (trackers + seeds).forEach { free($0) } }
        let tiers = params.trackers.map { Int32(clamping: $0.tier) }
        var data: UnsafeMutablePointer<UInt8>?
        var size = 0
        var error = [CChar](repeating: 0, count: 256)
        let made = withoutActuallyEscaping(progress) { progress in
            let context = Context(progress)
            return withExtendedLifetime(context) {
                params.path.withCString { path in
                    (params.comment ?? "").withCString { comment in
                        (params.creator ?? "").withCString { creator in
                            trackers.map { UnsafePointer($0) }.withUnsafeBufferPointer { trackerList in
                                tiers.withUnsafeBufferPointer { tierList in
                                    seeds.map { UnsafePointer($0) }.withUnsafeBufferPointer { seedList in
                                        var raw = ft_create_params()
                                        raw.path = path
                                        raw.trackers = trackerList.baseAddress
                                        raw.tracker_tiers = tierList.baseAddress
                                        raw.tracker_count = trackerList.count
                                        raw.web_seeds = seedList.baseAddress
                                        raw.web_seed_count = seedList.count
                                        raw.comment = comment
                                        raw.creator = creator
                                        raw.is_private = params.isPrivate
                                        raw.piece_size = Int32(clamping: params.pieceSize)
                                        raw.context = Unmanaged.passUnretained(context).toOpaque()
                                        raw.progress = { context, done, total in
                                            guard let context, total > 0 else { return true }
                                            let box = Unmanaged<Context>.fromOpaque(context).takeUnretainedValue()
                                            return box.progress(Double(done) / Double(total))
                                        }
                                        return ft_create_torrent(&raw, &data, &size, &error, error.count)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        guard made, let data else {
            let message = TorrentSession.text(error)
            throw message == "stopped" ? TorrentError.cancelled : TorrentError.rejected(message)
        }
        defer { ft_free(data) }
        return Data(bytes: data, count: size)
    }

    /// The short form the tests use.
    static func create(path: String, webSeed: String? = nil, isPrivate: Bool = false) throws -> Data {
        try create(TorrentCreateParams(path: path, webSeeds: webSeed.map { [$0] } ?? [], isPrivate: isPrivate)) { _ in true }
    }
}

/// libtorrent in this process.
public struct LibtorrentBackend: TorrentBackend {
    public init() {}

    public func openSession(_ settings: TorrentSettings) throws -> any TorrentSessionHandle {
        guard let session = TorrentSession(settings: settings) else { throw TorrentError.sessionUnavailable }
        return session
    }

    public func parse(_ data: Data) throws -> TorrentInfo {
        try TorrentInfo.parse(data)
    }

    public func magnetLink(for data: Data) -> String? {
        TorrentInfo.magnetLink(for: data)
    }

    public func infoHash(ofMagnet magnet: String) -> String? {
        TorrentInfo.infoHash(ofMagnet: magnet)
    }

    public func createTorrent(_ params: TorrentCreateParams, progress: (Double) -> Bool) throws -> Data {
        try TorrentInfo.create(params, progress: progress)
    }
}
