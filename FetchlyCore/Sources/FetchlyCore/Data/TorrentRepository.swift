import Foundation
import GRDB

/// A torrent's own limits. nil uses the default of the settings; a
/// negative ratio or time means no limit, and 0 not to seed at all.
public struct TorrentLimits: Sendable, Equatable {
    /// Bytes per second for this torrent alone; nil for none.
    public var downloadLimit: Int64?
    public var uploadLimit: Int64?
    public var ratioLimit: Double?
    public var seedingMinutes: Int?

    public init(downloadLimit: Int64? = nil, uploadLimit: Int64? = nil, ratioLimit: Double? = nil, seedingMinutes: Int? = nil) {
        self.downloadLimit = downloadLimit
        self.uploadLimit = uploadLimit
        self.ratioLimit = ratioLimit
        self.seedingMinutes = seedingMinutes
    }
}

/// What the torrent engine keeps for one row between sessions.
public struct TorrentState: Sendable, Equatable {
    public var infoHash: String?
    /// The .torrent bytes; nil for a magnet link until its metadata came.
    public var metadata: Data?
    public var resumeData: Data?
    /// Finished and still sharing what it downloaded.
    public var seeding: Bool
    /// The user's own limits for this torrent.
    public var limits: TorrentLimits
    /// The row finished: its files are the result, never to be deleted
    /// with the row's leftovers.
    public var completed: Bool
}

/// Where the torrent engine keeps what it needs between sessions.
public protocol TorrentStateStore: Sendable {
    func torrentState(id: Int64) throws -> TorrentState?
    /// Also names the row after the torrent if it had no better title.
    func saveTorrentMetadata(id: Int64, _ metadata: Data, infoHash: String, name: String) throws
    /// nil forgets it: the files it describes are gone.
    func saveResumeData(id: Int64, _ data: Data?) throws
    func setSeeding(id: Int64, _ seeding: Bool) throws
    func setTorrentLimits(id: Int64, _ limits: TorrentLimits) throws
    /// The row's files are in `outputDir` now.
    func relocate(id: Int64, outputDir: String) throws
    func seedingTorrentIds() throws -> [Int64]
    func clearTorrentState(id: Int64) throws
    /// The row's request; the engine needs its folder after a restart.
    func request(id: Int64) throws -> StartDownloadRequest?
    func setProgress(id: Int64, written: Int64, total: Int64?) throws
    func appendLog(id: Int64, _ kind: ActivityEntry.Kind, detail: String?, at date: Date) throws
}

extension DownloadRepository: TorrentStateStore {
    public func torrentState(id: Int64) throws -> TorrentState? {
        try dbQueue.read { db in
            try Row.fetchOne(db, sql: """
                SELECT t.*, d.status FROM torrents t JOIN downloads d ON d.id = t.download_id
                WHERE t.download_id = ?
                """, arguments: [id])
            .map { row in
                TorrentState(
                    infoHash: row["info_hash"], metadata: row["metadata"], resumeData: row["resume_data"],
                    seeding: row["seeding"],
                    limits: TorrentLimits(
                        downloadLimit: row["download_limit"], uploadLimit: row["upload_limit"],
                        ratioLimit: row["ratio_limit"], seedingMinutes: row["seed_minutes_limit"]
                    ),
                    completed: row["status"] == DownloadStatus.completed.rawValue
                )
            }
        }
    }

    public func saveTorrentMetadata(id: Int64, _ metadata: Data, infoHash: String, name: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO torrents (download_id, info_hash, metadata) VALUES (?, ?, ?)
                ON CONFLICT(download_id) DO UPDATE SET info_hash = excluded.info_hash, metadata = excluded.metadata
                """, arguments: [id, infoHash, metadata])
            guard !name.isEmpty else { return }
            try db.execute(
                sql: "UPDATE downloads SET title = ? WHERE id = ? AND (title = '' OR title = url)",
                arguments: [name, id]
            )
        }
    }

    public func saveResumeData(id: Int64, _ data: Data?) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO torrents (download_id, resume_data) VALUES (?, ?)
                ON CONFLICT(download_id) DO UPDATE SET resume_data = excluded.resume_data
                """, arguments: [id, data])
        }
    }

    public func setSeeding(id: Int64, _ seeding: Bool) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO torrents (download_id, seeding) VALUES (?, ?)
                ON CONFLICT(download_id) DO UPDATE SET seeding = excluded.seeding
                """, arguments: [id, seeding])
        }
    }

    public func setTorrentLimits(id: Int64, _ limits: TorrentLimits) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO torrents (download_id, download_limit, upload_limit, ratio_limit, seed_minutes_limit)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(download_id) DO UPDATE SET download_limit = excluded.download_limit,
                    upload_limit = excluded.upload_limit, ratio_limit = excluded.ratio_limit,
                    seed_minutes_limit = excluded.seed_minutes_limit
                """, arguments: [id, limits.downloadLimit, limits.uploadLimit, limits.ratioLimit, limits.seedingMinutes])
        }
    }

    public func seedingTorrentIds() throws -> [Int64] {
        try dbQueue.read { db in
            try Int64.fetchAll(db, sql: "SELECT download_id FROM torrents WHERE seeding = 1 ORDER BY download_id")
        }
    }

    public func clearTorrentState(id: Int64) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM torrents WHERE download_id = ?", arguments: [id])
        }
    }
}
