import Foundation
import GRDB

/// What a paused or interrupted HTTP download needs to continue: where its
/// part file is, how big the file is, the validators that prove it is
/// still the same file, and how far each segment got.
public struct HTTPTransferState: Codable, Sendable, Equatable {
    public var partPath: String
    public var total: Int64
    public var etag: String?
    public var lastModified: String?
    public var segments: [Segment]

    public init(partPath: String, total: Int64, etag: String?, lastModified: String?, segments: [Segment]) {
        self.partPath = partPath
        self.total = total
        self.etag = etag
        self.lastModified = lastModified
        self.segments = segments
    }
}

/// Where the HTTP engine keeps its checkpoints. Only resumable transfers
/// (known size, ranges accepted) are stored.
public protocol HTTPStateStore: Sendable {
    func loadHTTPState(id: Int64) throws -> HTTPTransferState?
    func saveHTTPState(id: Int64, _ state: HTTPTransferState) throws
    /// Called when nothing should be continued any more; keeps the row.
    func clearHTTPState(id: Int64) throws
    /// Remembers where a part file is before any checkpoint exists, so a
    /// cancel can find and remove it.
    func setPartPath(id: Int64, path: String?) throws
    func partPath(id: Int64) throws -> String?
    func setProgress(id: Int64, written: Int64, total: Int64?) throws
    func hostCaps() throws -> [String: Int]
    func setHostCap(host: String, cap: Int) throws
}

/// The part file's path lives in `work_dir`, the folder a media download
/// works in: both are "where this row's unfinished data is".
extension DownloadRepository: HTTPStateStore {
    public func loadHTTPState(id: Int64) throws -> HTTPTransferState? {
        try dbQueue.read { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT work_dir, total_bytes, etag, last_modified FROM downloads WHERE id = ?", arguments: [id]
            ), let partPath: String = row["work_dir"], let total: Int64 = row["total_bytes"]
            else { return nil }
            let segments = try Row.fetchAll(db, sql: """
                SELECT idx, start_offset, end_offset, done_bytes FROM download_segments
                WHERE download_id = ? AND part = 0 ORDER BY idx
                """, arguments: [id]).map { segment in
                let start: Int64 = segment["start_offset"]
                let done: Int64 = segment["done_bytes"]
                return Segment(index: segment["idx"], start: start, end: segment["end_offset"], next: start + done)
            }
            guard !segments.isEmpty else { return nil }
            return HTTPTransferState(
                partPath: partPath, total: total, etag: row["etag"], lastModified: row["last_modified"], segments: segments
            )
        }
    }

    /// One transaction, at most once a second per download.
    public func saveHTTPState(id: Int64, _ state: HTTPTransferState) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                UPDATE downloads SET work_dir = ?, total_bytes = ?, downloaded_bytes = ?, etag = ?, last_modified = ?
                WHERE id = ?
                """, arguments: [
                    state.partPath, state.total, SegmentPlanner.written(state.segments), state.etag, state.lastModified, id,
                ])
            try db.execute(sql: "DELETE FROM download_segments WHERE download_id = ? AND part = 0", arguments: [id])
            let insert = try db.makeStatement(sql: """
                INSERT INTO download_segments (download_id, part, idx, start_offset, end_offset, done_bytes)
                VALUES (?, 0, ?, ?, ?, ?)
                """)
            for segment in state.segments {
                try insert.execute(arguments: [id, segment.index, segment.start, segment.end, segment.written])
            }
        }
    }

    public func clearHTTPState(id: Int64) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM download_segments WHERE download_id = ?", arguments: [id])
            try db.execute(
                sql: "UPDATE downloads SET etag = NULL, last_modified = NULL, work_dir = NULL WHERE id = ?", arguments: [id]
            )
        }
    }

    public func setPartPath(id: Int64, path: String?) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE downloads SET work_dir = ? WHERE id = ?", arguments: [path, id])
        }
    }

    public func partPath(id: Int64) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT work_dir FROM downloads WHERE id = ?", arguments: [id])
        }
    }

    public func setProgress(id: Int64, written: Int64, total: Int64?) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE downloads SET downloaded_bytes = ?, total_bytes = ? WHERE id = ?", arguments: [written, total, id]
            )
        }
    }

    public func hostCaps() throws -> [String: Int] {
        try dbQueue.read { db in
            var caps: [String: Int] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT host, max_connections FROM host_rules WHERE max_connections IS NOT NULL") {
                caps[row["host"]] = row["max_connections"]
            }
            return caps
        }
    }

    public func setHostCap(host: String, cap: Int) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO host_rules (host, max_connections) VALUES (?, ?)
                ON CONFLICT(host) DO UPDATE SET max_connections = excluded.max_connections
                """, arguments: [host, cap])
        }
    }
}
