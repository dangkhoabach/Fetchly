import Foundation
import GRDB

/// Mirrors db.rs's `downloads`-table functions, plus the queue that lives in
/// the same table: a row keeps the request that started it, so a queued or
/// paused download survives the app quitting.
public struct DownloadRepository: Sendable {
    let dbQueue: DatabaseQueue

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    @discardableResult
    public func insert(url: String, title: String, formatSelector: String, outputDir: String) throws -> Int64 {
        try dbQueue.write { db in
            var download = Download(url: url, title: title, formatSelector: formatSelector, outputDir: outputDir)
            download.position = try Self.nextPosition(db)
            try download.insert(db)
            return download.id!
        }
    }

    /// Adds a row at the end of the queue, with the request kept so it can
    /// start, or start again, in a later session.
    @discardableResult
    public func insertQueued(request: StartDownloadRequest, kind: DownloadKind, engine: String) throws -> Int64 {
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        return try dbQueue.write { db in
            var download = Download(
                url: request.url, title: request.title, formatSelector: request.formatSelector,
                outputDir: request.outputDir, status: .queued, kind: kind, position: try Self.nextPosition(db)
            )
            try download.insert(db)
            try db.execute(
                sql: "UPDATE downloads SET request_json = ?, engine = ? WHERE id = ?",
                arguments: [json, engine, download.id]
            )
            return download.id!
        }
    }

    private static func nextPosition(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(position), 0) + 1 FROM downloads") ?? 1
    }

    /// The request a row was started with; nil for rows written before the
    /// queue was kept in the database.
    public func request(id: Int64) throws -> StartDownloadRequest? {
        let json = try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT request_json FROM downloads WHERE id = ?", arguments: [id])
        }
        guard let json else { return nil }
        return try JSONDecoder().decode(StartDownloadRequest.self, from: Data(json.utf8))
    }

    /// Queued rows that can run, in queue order.
    public func queuedCandidates() throws -> [QueueCoordinator.Candidate] {
        try dbQueue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, kind, priority, position FROM downloads
                WHERE status = ? AND request_json IS NOT NULL
                ORDER BY priority DESC, position, id
                """, arguments: [DownloadStatus.queued.rawValue])
            .map { row in
                QueueCoordinator.Candidate(
                    id: row["id"], kind: DownloadKind(rawValue: row["kind"]) ?? .media,
                    priority: row["priority"], position: row["position"]
                )
            }
        }
    }

    /// Ids of the rows the queue still owns, whose work folders must stay.
    public func activeIds() throws -> Set<Int64> {
        let active = DownloadStatus.allCases.filter(\.isActive).map(\.rawValue)
        return try dbQueue.read { db in
            Set(try Int64.fetchAll(
                db, sql: "SELECT id FROM downloads WHERE status IN (\(active.map { _ in "?" }.joined(separator: ",")))",
                arguments: StatementArguments(active)
            ))
        }
    }

    /// Also stamps `completed_at` when the status becomes `.completed`.
    public func setStatus(id: Int64, status: DownloadStatus, errorMessage: String? = nil) throws {
        try dbQueue.write { db in
            if status == .completed {
                try db.execute(
                    sql: "UPDATE downloads SET status = ?, error_message = ?, completed_at = ? WHERE id = ?",
                    arguments: [status.rawValue, errorMessage, Date(), id]
                )
            } else {
                try db.execute(
                    sql: "UPDATE downloads SET status = ?, error_message = ? WHERE id = ?",
                    arguments: [status.rawValue, errorMessage, id]
                )
            }
        }
    }

    /// Puts a finished-badly row back in the queue, behind everything
    /// already waiting, as if it had just been added.
    public func requeue(id: Int64) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                UPDATE downloads SET status = ?, error_message = NULL,
                    position = (SELECT COALESCE(MAX(position), 0) + 1 FROM downloads)
                WHERE id = ?
                """,
                arguments: [DownloadStatus.queued.rawValue, id]
            )
        }
    }

    public func setWorkDir(id: Int64, workDir: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE downloads SET work_dir = ? WHERE id = ?", arguments: [workDir, id])
        }
    }

    public func setOutputPath(id: Int64, outputPath: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE downloads SET output_path = ? WHERE id = ?", arguments: [outputPath, id])
        }
    }

    public func status(id: Int64) throws -> DownloadStatus? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT status FROM downloads WHERE id = ?", arguments: [id])
                .map { DownloadStatus(rawValue: $0) ?? .error }
        }
    }

    public func outputPath(id: Int64) throws -> String? {
        try dbQueue.read { db in
            try String.fetchOne(db, sql: "SELECT output_path FROM downloads WHERE id = ?", arguments: [id])
        }
    }

    /// Written into `error_message` by `reconcileInterrupted` instead of a
    /// human-readable sentence: Core has no business choosing the user's
    /// language, so the App layer maps this marker to a localized string when
    /// it displays the row.
    public static let interruptedErrorMessage = "dkb.error.interrupted"

    /// Called once at startup, when no process of this session is running
    /// anything yet. A row still downloading or finishing was cut off by a
    /// quit or crash: it becomes `.paused`, and Resume continues it from its
    /// work folder. Queued rows stay queued and start by themselves. Rows
    /// written before the queue was kept in the database have no request to
    /// run again, so those are marked as interrupted, as before.
    public func reconcileInterrupted() throws {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    UPDATE downloads SET status = ?
                    WHERE status IN (?, ?) AND request_json IS NOT NULL
                    """,
                arguments: [
                    DownloadStatus.paused.rawValue,
                    DownloadStatus.downloading.rawValue, DownloadStatus.finishing.rawValue,
                ]
            )
            try db.execute(
                sql: """
                    UPDATE downloads SET status = ?, error_message = ?
                    WHERE status IN (?, ?, ?, ?) AND request_json IS NULL
                    """,
                arguments: [
                    DownloadStatus.error.rawValue, Self.interruptedErrorMessage,
                    DownloadStatus.downloading.rawValue, DownloadStatus.queued.rawValue,
                    DownloadStatus.paused.rawValue, DownloadStatus.finishing.rawValue,
                ]
            )
        }
    }

    public func delete(id: Int64) throws {
        _ = try dbQueue.write { db in try Download.deleteOne(db, key: id) }
    }

    public func list() throws -> [Download] {
        try dbQueue.read { db in try Download.order(sql: "id DESC").fetchAll(db) }
    }
}
