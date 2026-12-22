import Foundation

/// How the torrent session runs. One set for every torrent; limits per
/// torrent come from its own row.
public struct TorrentSettings: Sendable, Equatable, Codable {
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
    /// Files added from now on are named "<name>.fetchlydownload" until
    /// they are complete. Files already on disk keep their names.
    public var partialExtension: Bool

    public init(
        userAgent: String = "Fetchly", peerFingerprint: String = "-FE0000-", listenPort: Int = 0,
        interfaceName: String? = nil, downloadLimit: Int64? = nil, uploadLimit: Int64? = nil,
        connectionsLimit: Int? = nil, dht: Bool = true, localDiscovery: Bool = true, portMapping: Bool = true,
        requireEncryption: Bool = false, ratioLimit: Double? = 1.0, seedingMinutes: Int? = 60,
        partialExtension: Bool = false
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
        self.partialExtension = partialExtension
    }

    /// What `partialExtension` adds to an unfinished file's name.
    public static let partialSuffix = ".fetchlydownload"

    /// "-FE" and the first four digits of a version such as "3.3.0".
    public static func fingerprint(version: String) -> String {
        let digits = version.split(separator: ".").compactMap { Int($0) }.map { String(min($0, 9)) }
        return "-FE" + (digits + Array(repeating: "0", count: 4)).prefix(4).joined() + "-"
    }
}

/// One file of a torrent.
public struct TorrentFile: Sendable, Equatable, Codable {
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

    package init(path: String, size: Int64, done: Int64, priority: UInt8, isPad: Bool, firstPiece: Int, lastPiece: Int) {
        self.path = path
        self.size = size
        self.done = done
        self.priority = priority
        self.isPad = isPad
        self.firstPiece = firstPiece
        self.lastPiece = lastPiece
    }
}

/// A peer the torrent is connected to.
public struct TorrentPeer: Sendable, Equatable, Codable {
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

    package init(
        address: String, client: String, downloadRate: Int, uploadRate: Int, progress: Double, isSeed: Bool,
        isIncoming: Bool, isEncrypted: Bool, usesUTP: Bool
    ) {
        self.address = address
        self.client = client
        self.downloadRate = downloadRate
        self.uploadRate = uploadRate
        self.progress = progress
        self.isSeed = isSeed
        self.isIncoming = isIncoming
        self.isEncrypted = isEncrypted
        self.usesUTP = usesUTP
    }
}

public struct TorrentTracker: Sendable, Equatable, Codable {
    public enum State: Sendable, Equatable, Codable {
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

    package init(url: String, tier: Int, state: State, message: String?, seeds: Int?, peers: Int?, nextAnnounce: Int?) {
        self.url = url
        self.tier = tier
        self.state = state
        self.message = message
        self.seeds = seeds
        self.peers = peers
        self.nextAnnounce = nextAnnounce
    }
}

public struct TorrentStatus: Sendable, Equatable, Codable {
    public enum State: Sendable, Equatable, Codable {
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

    package init(
        state: State, paused: Bool, hasMetadata: Bool, progress: Double, wanted: Int64, done: Int64,
        allTimeUpload: Int64, allTimeDownload: Int64, downloadRate: Int, uploadRate: Int, peers: Int, seeds: Int,
        piecesTotal: Int, piecesDone: Int, seedingSeconds: Int64, name: String, error: String?
    ) {
        self.state = state
        self.paused = paused
        self.hasMetadata = hasMetadata
        self.progress = progress
        self.wanted = wanted
        self.done = done
        self.allTimeUpload = allTimeUpload
        self.allTimeDownload = allTimeDownload
        self.downloadRate = downloadRate
        self.uploadRate = uploadRate
        self.peers = peers
        self.seeds = seeds
        self.piecesTotal = piecesTotal
        self.piecesDone = piecesDone
        self.seedingSeconds = seedingSeconds
        self.name = name
        self.error = error
    }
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

    package init(
        status: TorrentStatus?, files: [TorrentFile], peers: [TorrentPeer], trackers: [TorrentTracker], pieces: [Bool]
    ) {
        self.status = status
        self.files = files
        self.peers = peers
        self.trackers = trackers
        self.pieces = pieces
    }
}

public enum TorrentAlert: Sendable, Equatable, Codable {
    case metadata(id: Int64)
    case finished(id: Int64)
    case error(id: Int64, message: String)
    case resumeData(id: Int64, Data)
    case resumeFailed(id: Int64, message: String)
    case listenFailed(message: String)
    case storageMoved(id: Int64)
    case storageMoveFailed(id: Int64, message: String)
    /// The torrent service stopped: every torrent of the session is gone.
    case sessionLost
}

public enum TorrentError: LocalizedError, Equatable, CustomStringConvertible {
    case sessionUnavailable
    case rejected(String)
    /// No peer sent a magnet link's metadata in time.
    case metadataTimedOut
    /// A .torrent file over libtorrent's limit, which no real torrent needs.
    case tooLarge
    /// Making a torrent was stopped before it was done.
    case cancelled

    public var description: String {
        switch self {
        case .sessionUnavailable: return "The torrent engine could not start"
        case .rejected(let reason): return reason
        case .metadataTimedOut: return "No peer sent the torrent's details in time"
        case .tooLarge: return "The .torrent file is too large"
        case .cancelled: return "Stopped"
        }
    }

    public var errorDescription: String? { description }
}

/// What a .torrent file holds, read without a session.
public struct TorrentInfo: Sendable, Equatable, Codable {
    public var name: String
    public var totalSize: Int64
    /// The v1 info-hash in hex, or the v2 one cut to 40 characters.
    public var infoHash: String
    public var isPrivate: Bool
    public var files: [TorrentFile]

    public init(name: String, totalSize: Int64, infoHash: String, isPrivate: Bool, files: [TorrentFile]) {
        self.name = name
        self.totalSize = totalSize
        self.infoHash = infoHash
        self.isPrivate = isPrivate
        self.files = files
    }
}

/// Addresses whose peers and trackers are refused.
public struct TorrentIPFilter: Sendable, Equatable, Codable {
    /// 8 bytes per range: its first IPv4 address, then its last.
    public var v4: Data
    /// 32 bytes per range: its first IPv6 address, then its last.
    public var v6: Data

    public init(v4: Data = Data(), v6: Data = Data()) {
        self.v4 = v4
        self.v6 = v6
    }

    public static let none = TorrentIPFilter()

    public var rangeCount: Int { v4.count / 8 + v6.count / 32 }
}

/// What a new .torrent file holds besides the files.
public struct TorrentCreateParams: Sendable, Equatable, Codable {
    /// A file or a folder.
    public var path: String
    public var trackers: [TorrentTrackerEntry]
    /// Web servers that have the same files.
    public var webSeeds: [String]
    public var comment: String?
    /// The program that made the torrent, such as "Fetchly 3.3.0".
    public var creator: String?
    public var isPrivate: Bool
    /// Bytes, a power of two from 16 KiB; 0 lets libtorrent pick.
    public var pieceSize: Int

    public init(
        path: String, trackers: [TorrentTrackerEntry] = [], webSeeds: [String] = [], comment: String? = nil,
        creator: String? = nil, isPrivate: Bool = false, pieceSize: Int = 0
    ) {
        self.path = path
        self.trackers = trackers
        self.webSeeds = webSeeds
        self.comment = comment
        self.creator = creator
        self.isPrivate = isPrivate
        self.pieceSize = pieceSize
    }
}
