import Foundation

/// Where libtorrent runs: the app's torrent service, so a crash or a bad
/// peer can't take the app down, or this process, in tests and in the
/// service itself.
public protocol TorrentBackend: Sendable {
    /// A session with these settings. The service keeps it until the
    /// handle is released.
    func openSession(_ settings: TorrentSettings) throws -> any TorrentSessionHandle
    /// What a .torrent file holds.
    func parse(_ data: Data) throws -> TorrentInfo
    /// A magnet link that names the same torrent.
    func magnetLink(for data: Data) -> String?
    /// The info-hash a magnet link names, as `TorrentInfo.infoHash` gives it.
    func infoHash(ofMagnet magnet: String) -> String?
    /// .torrent bytes for a file or a folder. `progress` hears the share of
    /// pieces hashed, on the calling thread; returning false stops the work,
    /// which then throws.
    func createTorrent(_ params: TorrentCreateParams, progress: (Double) -> Bool) throws -> Data
}

/// What a torrent is added with.
public struct TorrentAddParams: Sendable, Codable {
    public var id: Int64
    public var savePath: String
    /// A .torrent file's content.
    public var torrent: Data?
    public var magnet: String?
    public var resume: Data?
    /// One per file, 0 skipping it; nil takes them all.
    public var priorities: [UInt8]?
    /// Only the metadata is fetched, then the torrent stops.
    public var metadataOnly: Bool
    public var paused: Bool
    public var sequential: Bool

    public init(
        id: Int64, savePath: String, torrent: Data? = nil, magnet: String? = nil, resume: Data? = nil,
        priorities: [UInt8]? = nil, metadataOnly: Bool = false, paused: Bool = false, sequential: Bool = false
    ) {
        self.id = id
        self.savePath = savePath
        self.torrent = torrent
        self.magnet = magnet
        self.resume = resume
        self.priorities = priorities
        self.metadataOnly = metadataOnly
        self.paused = paused
        self.sequential = sequential
    }
}

/// One libtorrent session. Its torrents are known by the row ids they were
/// added with. Calls block until libtorrent answers.
public protocol TorrentSessionHandle: AnyObject, Sendable {
    func apply(_ settings: TorrentSettings)
    var listenPort: Int { get }
    func add(_ params: TorrentAddParams) throws
    func status(id: Int64) -> TorrentStatus?
    func pause(id: Int64)
    func resume(id: Int64)
    func remove(id: Int64, deleteFiles: Bool)
    /// Answered by `.resumeData` or `.resumeFailed`.
    func saveResume(id: Int64)
    func connectPeer(id: Int64, host: String, port: Int)
    /// Bytes per second; nil for no limit.
    func setLimits(id: Int64, download: Int64?, upload: Int64?)
    func setSequential(id: Int64, _ sequential: Bool)
    func setFilePriorities(id: Int64, _ priorities: [UInt8])
    func forceRecheck(id: Int64)
    /// Answered by `.storageMoved` or `.storageMoveFailed`.
    func moveStorage(id: Int64, to path: String)
    func peers(id: Int64) -> [TorrentPeer]
    func trackers(id: Int64) -> [TorrentTracker]
    /// Trackers in the order given, each with its tier.
    func setTrackers(id: Int64, _ trackers: [TorrentTrackerEntry])
    /// One value per piece, true for those the torrent has; empty before its
    /// metadata is known.
    func pieces(id: Int64) -> [Bool]
    /// Empty before the metadata is known.
    func files(id: Int64) -> [TorrentFile]
    /// The metadata as .torrent bytes; nil before it is known.
    func torrentFile(id: Int64) -> Data?
    func popAlerts() -> [TorrentAlert]
    /// Replaces the addresses refused; `.none` refuses nothing.
    func setIPFilter(_ filter: TorrentIPFilter)
}

/// A tracker address and its tier, as a torrent's list holds them.
public struct TorrentTrackerEntry: Sendable, Equatable, Codable {
    public var url: String
    public var tier: Int

    public init(url: String, tier: Int) {
        self.url = url
        self.tier = tier
    }
}

extension TorrentSessionHandle {
    package func add(
        id: Int64, savePath: String, torrent: Data?, magnet: String?, resume: Data?,
        priorities: [UInt8]?, metadataOnly: Bool = false, paused: Bool = false, sequential: Bool = false
    ) throws {
        try add(TorrentAddParams(
            id: id, savePath: savePath, torrent: torrent, magnet: magnet, resume: resume, priorities: priorities,
            metadataOnly: metadataOnly, paused: paused, sequential: sequential
        ))
    }
}
