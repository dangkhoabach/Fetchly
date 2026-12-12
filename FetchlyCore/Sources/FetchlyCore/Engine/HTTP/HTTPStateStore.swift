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

/// Where the HTTP engine keeps its checkpoints. A file download has one
/// part (0); a media download has one per format it fetches. Only
/// resumable transfers (known size, ranges accepted) store segments.
public protocol HTTPStateStore: Sendable {
    func loadHTTPState(id: Int64, part: Int) throws -> HTTPTransferState?
    /// Stores one part's checkpoint, and the row's progress with it when
    /// `rowProgress` is given, in one transaction.
    func saveHTTPState(id: Int64, part: Int, _ state: HTTPTransferState, rowProgress: (written: Int64, total: Int64?)?) throws
    /// Forgets one part: it finished, or must start over.
    func clearHTTPState(id: Int64, part: Int) throws
    /// Forgets every part of the row; the row itself stays.
    func clearHTTPState(id: Int64) throws
    /// Remembers where a part file is before any checkpoint exists, so a
    /// cancel can find and remove it.
    func setPartPath(id: Int64, part: Int, path: String) throws
    func partPaths(id: Int64) throws -> [Int: String]
    func setProgress(id: Int64, written: Int64, total: Int64?) throws
    /// Connections each server allowed before it answered 429 or 503.
    func hostCaps() throws -> [String: Int]
    func setHostCap(host: String, cap: Int) throws
    func hostRules() throws -> [HostRule]
    /// A line in the row's log.
    func appendLog(id: Int64, _ kind: ActivityEntry.Kind, detail: String?, at date: Date) throws
    /// Changes the request the row starts with from now on: a checksum found
    /// on the server, another address after one failed.
    func updateRequest(id: Int64, _ change: (inout StartDownloadRequest) -> Void) throws
}

extension HTTPStateStore {
    func appendLog(id: Int64, _ kind: ActivityEntry.Kind, detail: String?) throws {
        try appendLog(id: id, kind, detail: detail, at: Date())
    }
}

extension DownloadRepository: HTTPStateStore {
    public func loadHTTPState(id: Int64, part: Int) throws -> HTTPTransferState? {
        try dbQueue.read { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT path, total, etag, last_modified FROM download_parts WHERE download_id = ? AND part = ?",
                arguments: [id, part]
            ), let total: Int64 = row["total"]
            else { return nil }
            let segments = try Row.fetchAll(db, sql: """
                SELECT idx, start_offset, end_offset, done_bytes FROM download_segments
                WHERE download_id = ? AND part = ? ORDER BY idx
                """, arguments: [id, part]).map { segment in
                let start: Int64 = segment["start_offset"]
                let done: Int64 = segment["done_bytes"]
                return Segment(index: segment["idx"], start: start, end: segment["end_offset"], next: start + done)
            }
            guard !segments.isEmpty else { return nil }
            return HTTPTransferState(
                partPath: row["path"], total: total, etag: row["etag"], lastModified: row["last_modified"], segments: segments
            )
        }
    }

    /// One transaction, at most once a second per part.
    public func saveHTTPState(
        id: Int64, part: Int, _ state: HTTPTransferState, rowProgress: (written: Int64, total: Int64?)?
    ) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO download_parts (download_id, part, path, total, etag, last_modified) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(download_id, part) DO UPDATE SET
                    path = excluded.path, total = excluded.total, etag = excluded.etag, last_modified = excluded.last_modified
                """, arguments: [id, part, state.partPath, state.total, state.etag, state.lastModified])
            try db.execute(sql: "DELETE FROM download_segments WHERE download_id = ? AND part = ?", arguments: [id, part])
            let insert = try db.makeStatement(sql: """
                INSERT INTO download_segments (download_id, part, idx, start_offset, end_offset, done_bytes)
                VALUES (?, ?, ?, ?, ?, ?)
                """)
            for segment in state.segments {
                try insert.execute(arguments: [id, part, segment.index, segment.start, segment.end, segment.written])
            }
            if let rowProgress {
                try db.execute(
                    sql: "UPDATE downloads SET downloaded_bytes = ?, total_bytes = ? WHERE id = ?",
                    arguments: [rowProgress.written, rowProgress.total, id]
                )
            }
        }
    }

    public func clearHTTPState(id: Int64, part: Int) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM download_segments WHERE download_id = ? AND part = ?", arguments: [id, part])
            try db.execute(sql: "DELETE FROM download_parts WHERE download_id = ? AND part = ?", arguments: [id, part])
        }
    }

    public func clearHTTPState(id: Int64) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM download_segments WHERE download_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM download_parts WHERE download_id = ?", arguments: [id])
        }
    }

    public func setPartPath(id: Int64, part: Int, path: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO download_parts (download_id, part, path) VALUES (?, ?, ?)
                ON CONFLICT(download_id, part) DO UPDATE SET path = excluded.path
                """, arguments: [id, part, path])
        }
    }

    public func partPaths(id: Int64) throws -> [Int: String] {
        try dbQueue.read { db in
            var paths: [Int: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT part, path FROM download_parts WHERE download_id = ?", arguments: [id]) {
                paths[row["part"]] = row["path"]
            }
            return paths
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
            for row in try Row.fetchAll(db, sql: "SELECT host, learned_connections FROM host_rules WHERE learned_connections IS NOT NULL") {
                caps[row["host"]] = row["learned_connections"]
            }
            return caps
        }
    }

    public func hostRules() throws -> [HostRule] {
        try OrganizationRepository(dbQueue: dbQueue).hostRules()
    }

    public func setHostCap(host: String, cap: Int) throws {
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO host_rules (host, learned_connections) VALUES (?, ?)
                ON CONFLICT(host) DO UPDATE SET learned_connections = excluded.learned_connections
                """, arguments: [host, cap])
        }
    }
}
