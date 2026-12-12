import CLibtorrentShim
import Foundation

/// How the torrent session runs. One set for every torrent; limits per
/// torrent come from its own row.
public struct TorrentSettings: Sendable, Equatable {
    /// Sent to trackers and peers.
    public var userAgent: String
    /// The start of the peer id: "-FE" and four version digits.
    public var peerFingerprint: String
    /// 0 picks a free port each time.
    public var listenPort: Int
    /// Torrents use only this network interface, such as a VPN's "utun4";
    /// nil uses any.
    public var interfaceName: String?
    /// Bytes per second over every torrent; nil for no limit.
    public var downloadLimit: Int64?
    public var uploadLimit: Int64?
    /// Most peer connections over every torrent; nil for libtorrent's default.
    public var connectionsLimit: Int?
    public var dht: Bool
    public var localDiscovery: Bool
    /// UPnP and NAT-PMP on the router.
    public var portMapping: Bool
    public var requireEncryption: Bool
    /// Seeding stops once this much was uploaded for each byte of the
    /// torrent; nil for no limit.
    public var ratioLimit: Double?
    /// Seeding stops after this long; nil for no limit.
    public var seedingMinutes: Int?

    public init(
        userAgent: String = "Fetchly", peerFingerprint: String = "-FE0000-", listenPort: Int = 0,
        interfaceName: String? = nil, downloadLimit: Int64? = nil, uploadLimit: Int64? = nil,
        connectionsLimit: Int? = nil, dht: Bool = true, localDiscovery: Bool = true, portMapping: Bool = true,
        requireEncryption: Bool = false, ratioLimit: Double? = 1.0, seedingMinutes: Int? = 60
    ) {
        self.userAgent = userAgent
        self.peerFingerprint = peerFingerprint
        self.listenPort = listenPort
        self.interfaceName = interfaceName
        self.downloadLimit = downloadLimit
        self.uploadLimit = uploadLimit
        self.connectionsLimit = connectionsLimit
        self.dht = dht
        self.localDiscovery = localDiscovery
        self.portMapping = portMapping
        self.requireEncryption = requireEncryption
        self.ratioLimit = ratioLimit
        self.seedingMinutes = seedingMinutes
    }

    /// "-FE" and the first four digits of a version such as "3.3.0".
    public static func fingerprint(version: String) -> String {
        let digits = version.split(separator: ".").compactMap { Int($0) }.map { String(min($0, 9)) }
        return "-FE" + (digits + Array(repeating: "0", count: 4)).prefix(4).joined() + "-"
    }
}

/// One file of a torrent.
public struct TorrentFile: Sendable, Equatable {
    /// Inside the torrent, with "/" between folders; the torrent's name is
    /// the first folder when it has several files.
    public var path: String
    public var size: Int64
    public var done: Int64
    /// 0 skips the file, 4 is normal, 7 the highest.
    public var priority: UInt8
    /// Filler between files that is never shown or saved as a file.
    public var isPad: Bool
    /// The pieces the file begins and ends in.
    public var firstPiece: Int
    public var lastPiece: Int
}

/// A peer the torrent is connected to.
public struct TorrentPeer: Sendable, Equatable {
    /// "address:port".
    public var address: String
    /// The program the peer says it runs.
    public var client: String
    /// Bytes per second of file data.
    public var downloadRate: Int
    public var uploadRate: Int
    /// 0 to 1 of the torrent the peer has.
    public var progress: Double
    public var isSeed: Bool
    /// The peer connected to us.
    public var isIncoming: Bool
    public var isEncrypted: Bool
    public var usesUTP: Bool
}

public struct TorrentTracker: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// Not asked yet.
        case idle
        case working
        case updating
        case failed
    }

    public var url: String
    /// Trackers of a lower tier are asked first.
    public var tier: Int
    public var state: State
    /// The tracker's own message, or why it failed.
    public var message: String?
    /// Counts from the tracker's last answer.
    public var seeds: Int?
    public var peers: Int?
    /// Seconds until it is asked again.
    public var nextAnnounce: Int?
}

public struct TorrentStatus: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case checking, metadata, downloading, finished, seeding
    }

    public var state: State
    public var paused: Bool
    public var hasMetadata: Bool
    public var progress: Double
    /// Bytes of the files that are wanted, and how many of them are in.
    public var wanted: Int64
    public var done: Int64
    public var allTimeUpload: Int64
    public var allTimeDownload: Int64
    public var downloadRate: Int
    public var uploadRate: Int
    public var peers: Int
    public var seeds: Int
    public var piecesTotal: Int
    public var piecesDone: Int
    public var seedingSeconds: Int64
    public var name: String
    public var error: String?
}

/// What the inspector shows of one torrent.
public struct TorrentDetails: Sendable, Equatable {
    /// nil when the torrent isn't in the session: queued, paused or done.
    public var status: TorrentStatus?
    public var files: [TorrentFile]
    public var peers: [TorrentPeer]
    public var trackers: [TorrentTracker]
    /// One value per piece, true for those it has.
    public var pieces: [Bool]
}

enum TorrentAlert: Equatable {
    case metadata(id: Int64)
    case finished(id: Int64)
    case error(id: Int64, message: String)
    case resumeData(id: Int64, Data)
    case resumeFailed(id: Int64, message: String)
    case listenFailed(message: String)
    case storageMoved(id: Int64)
    case storageMoveFailed(id: Int64, message: String)
}

public enum TorrentError: Error, Equatable, CustomStringConvertible {
    case sessionUnavailable
    case rejected(String)
    /// No peer sent a magnet link's metadata in time.
    case metadataTimedOut
    /// A .torrent file over libtorrent's limit, which no real torrent needs.
    case tooLarge

    public var description: String {
        switch self {
        case .sessionUnavailable: return "The torrent engine could not start"
        case .rejected(let reason): return reason
        case .metadataTimedOut: return "No peer sent the torrent's details in time"
        case .tooLarge: return "The .torrent file is too large"
        }
    }
}

/// The libtorrent session behind the C shim. libtorrent's calls are safe
/// from any thread; the engine still makes them from its actor only.
final class TorrentSession: @unchecked Sendable {
    private let session: OpaquePointer

    init?(settings: TorrentSettings) {
        guard let session = Self.withCSettings(settings, { ft_session_new($0) }) else { return nil }
        self.session = session
    }

    deinit {
        ft_session_free(session)
    }

    func apply(_ settings: TorrentSettings) {
        Self.withCSettings(settings) { ft_apply_settings(session, $0) }
    }

    var listenPort: Int {
        Int(ft_listen_port(session))
    }

    func add(
        id: Int64, savePath: String, torrent: Data?, magnet: String?, resume: Data?,
        priorities: [UInt8]?, metadataOnly: Bool = false, paused: Bool = false, sequential: Bool = false
    ) throws {
        var error = [CChar](repeating: 0, count: 256)
        let added = savePath.withCString { savePath in
            (magnet ?? "").withCString { magnetText in
                Self.withBytes(torrent) { torrentBytes in
                    Self.withBytes(resume) { resumeBytes in
                        (priorities ?? []).withUnsafeBufferPointer { prioritiesBuffer in
                            var params = ft_add_params()
                            params.id = id
                            params.save_path = savePath
                            params.torrent = torrentBytes.baseAddress
                            params.torrent_size = torrentBytes.count
                            params.magnet = magnet == nil ? nil : magnetText
                            params.resume = resumeBytes.baseAddress
                            params.resume_size = resumeBytes.count
                            params.file_priorities = priorities == nil ? nil : prioritiesBuffer.baseAddress
                            params.file_priority_count = prioritiesBuffer.count
                            params.metadata_only = metadataOnly
                            params.paused = paused
                            params.sequential = sequential
                            return ft_add(session, &params, &error, error.count)
                        }
                    }
                }
            }
        }
        if !added { throw TorrentError.rejected(Self.text(error)) }
    }

    func status(id: Int64) -> TorrentStatus? {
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

    func pause(id: Int64) { ft_pause(session, id) }
    func resume(id: Int64) { ft_resume(session, id) }
    func remove(id: Int64, deleteFiles: Bool) { ft_remove(session, id, deleteFiles) }
    func saveResume(id: Int64) { ft_save_resume(session, id) }
    func connectPeer(id: Int64, host: String, port: Int) { ft_connect_peer(session, id, host, Int32(port)) }

    /// Bytes per second; nil for no limit.
    func setLimits(id: Int64, download: Int64?, upload: Int64?) {
        ft_set_limits(session, id, Self.rate(download), Self.rate(upload))
    }

    func setSequential(id: Int64, _ sequential: Bool) {
        ft_set_sequential(session, id, sequential)
    }

    func setFilePriorities(id: Int64, _ priorities: [UInt8]) {
        priorities.withUnsafeBufferPointer { ft_set_file_priorities(session, id, $0.baseAddress, $0.count) }
    }

    func forceRecheck(id: Int64) { ft_force_recheck(session, id) }

    /// Answered by `.storageMoved` or `.storageMoveFailed`.
    func moveStorage(id: Int64, to path: String) { ft_move_storage(session, id, path) }

    func peers(id: Int64) -> [TorrentPeer] {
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

    func trackers(id: Int64) -> [TorrentTracker] {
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
    func setTrackers(id: Int64, _ trackers: [(url: String, tier: Int)]) {
        let urls = trackers.map { strdup($0.url) }
        defer { urls.forEach { free($0) } }
        let tiers = trackers.map { Int32(clamping: $0.tier) }
        urls.map { UnsafePointer($0) }.withUnsafeBufferPointer { list in
            tiers.withUnsafeBufferPointer { ft_set_trackers(session, id, list.baseAddress, $0.baseAddress, list.count) }
        }
    }

    /// One value per piece, true for those the torrent has; empty before
    /// its metadata is known.
    func pieces(id: Int64) -> [Bool] {
        let total = Int(ft_get_pieces(session, id, nil, 0))
        guard total > 0 else { return [] }
        var have = [UInt8](repeating: 0, count: total)
        let count = Int(ft_get_pieces(session, id, &have, Int32(total)))
        return have.prefix(min(count, total)).map { $0 != 0 }
    }

    /// Empty before the metadata is known.
    func files(id: Int64) -> [TorrentFile] {
        Self.pages { first, buffer, count in ft_get_files(session, id, first, buffer, count) }
    }

    /// The metadata as .torrent bytes; nil before it is known.
    func torrentFile(id: Int64) -> Data? {
        var data: UnsafeMutablePointer<UInt8>?
        var size = 0
        guard ft_torrent_file(session, id, &data, &size), let data else { return nil }
        defer { ft_free(data) }
        return Data(bytes: data, count: size)
    }

    func popAlerts() -> [TorrentAlert] {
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
                    return body(&raw)
                }
            }
        }
    }
}

/// What a .torrent file holds, read without a session.
public struct TorrentInfo: Sendable, Equatable {
    public var name: String
    public var totalSize: Int64
    /// The v1 info-hash in hex, or the v2 one cut to 40 characters.
    public var infoHash: String
    public var isPrivate: Bool
    public var files: [TorrentFile]

    public static func parse(_ data: Data) throws -> TorrentInfo {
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
    public static func magnetLink(for data: Data) -> String? {
        let link = data.withUnsafeBytes { ft_magnet_link($0.baseAddress, $0.count) }
        guard let link else { return nil }
        defer { ft_free(link) }
        return String(cString: link)
    }

    /// The info-hash a magnet link names, as `infoHash` gives it.
    public static func infoHash(ofMagnet magnet: String) -> String? {
        var hash = [CChar](repeating: 0, count: 41)
        guard ft_magnet_info_hash(magnet, &hash) else { return nil }
        return TorrentSession.text(hash)
    }

    /// .torrent bytes for a file or a folder; `webSeed` is a web server
    /// that has the same files.
    public static func create(path: String, webSeed: String? = nil, isPrivate: Bool = false) throws -> Data {
        var data: UnsafeMutablePointer<UInt8>?
        var size = 0
        var error = [CChar](repeating: 0, count: 256)
        guard ft_create_torrent(path, webSeed, isPrivate, &data, &size, &error, error.count), let data else {
            throw TorrentError.rejected(TorrentSession.text(error))
        }
        defer { ft_free(data) }
        return Data(bytes: data, count: size)
    }
}
