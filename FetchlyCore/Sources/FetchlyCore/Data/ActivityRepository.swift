import Foundation
import GRDB

extension DownloadRepository {
    public func appendLog(id: Int64, _ kind: ActivityEntry.Kind, detail: String? = nil, at date: Date = Date()) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO download_log (download_id, at, kind, detail) VALUES (?, ?, ?, ?)",
                arguments: [id, date, kind.rawValue, detail]
            )
        }
    }

    /// Oldest first.
    public func log(id: Int64) throws -> [ActivityEntry] {
        try dbQueue.read { db in
            try Row.fetchAll(
                db, sql: "SELECT id, at, kind, detail FROM download_log WHERE download_id = ? ORDER BY id", arguments: [id]
            ).map { row in
                ActivityEntry(
                    id: row["id"], at: row["at"], kind: ActivityEntry.Kind(rawValue: row["kind"]) ?? .other,
                    detail: row["detail"]
                )
            }
        }
    }

    public func addDailyStat(day: String, bytes: Int64, seconds: Int64) throws {
        guard bytes > 0 || seconds > 0 else { return }
        try dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO daily_stats (day, bytes, seconds) VALUES (?, ?, ?)
                ON CONFLICT(day) DO UPDATE SET bytes = bytes + excluded.bytes, seconds = seconds + excluded.seconds
                """, arguments: [day, bytes, seconds])
        }
    }

    /// Days from `fromDay` on (yyyy-MM-dd), oldest first; days with nothing
    /// downloaded are left out.
    public func dailyStats(from fromDay: String) throws -> [DailyStat] {
        try dbQueue.read { db in
            try Row.fetchAll(
                db, sql: "SELECT day, bytes, seconds FROM daily_stats WHERE day >= ? ORDER BY day", arguments: [fromDay]
            ).map { DailyStat(day: $0["day"], bytes: $0["bytes"], seconds: $0["seconds"]) }
        }
    }

    /// What the row has written so far, as last stored.
    func storedProgress(id: Int64) throws -> Int64? {
        try progress(id: id)?.written
    }

    public func progress(id: Int64) throws -> (written: Int64?, total: Int64?)? {
        try dbQueue.read { db in
            try Row.fetchOne(db, sql: "SELECT downloaded_bytes, total_bytes FROM downloads WHERE id = ?", arguments: [id])
                .map { ($0["downloaded_bytes"], $0["total_bytes"]) }
        }
    }

    /// How far a paused download got, as the running one showed it: a file's
    /// segments when they are stored, or only its bytes. Nil when nothing is.
    public func pausedSnapshot(id: Int64) throws -> TransferSnapshot? {
        if let state = try loadHTTPState(id: id, part: 0), try partPaths(id: id).count == 1 {
            return TransferSnapshot(
                downloadedBytes: state.segments.map(\.written).reduce(0, +), totalBytes: state.total, connections: 0,
                segments: state.segments
            )
        }
        guard let progress = try progress(id: id), let written = progress.written else { return nil }
        return TransferSnapshot(downloadedBytes: written, totalBytes: progress.total, connections: 0)
    }
}
