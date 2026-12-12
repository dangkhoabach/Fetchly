import Foundation
import GRDB

/// The torrent feeds and the items each one has seen.
public struct TorrentFeedRepository: Sendable {
    let dbQueue: DatabaseQueue

    public init(dbQueue: DatabaseQueue) {
        self.dbQueue = dbQueue
    }

    /// A new feed that knows `items` already, so only later ones download.
    @discardableResult
    public func insert(url: String, title: String, outputDir: String, knownItems items: [String]) throws -> Int64 {
        try dbQueue.write { db in
            var feed = TorrentFeed(url: url, title: title, outputDir: outputDir, lastCheckedAt: Date())
            try feed.insert(db)
            let id = feed.id!
            for item in items {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO torrent_feed_items (feed_id, item_id) VALUES (?, ?)", arguments: [id, item]
                )
            }
            return id
        }
    }

    public func list() throws -> [TorrentFeed] {
        try dbQueue.read { db in try TorrentFeed.order(sql: "id DESC").fetchAll(db) }
    }

    public func feed(id: Int64) throws -> TorrentFeed? {
        try dbQueue.read { db in try TorrentFeed.fetchOne(db, key: id) }
    }

    /// Enabled feeds never checked, or checked longer ago than their interval.
    public func due() throws -> [TorrentFeed] {
        try dbQueue.read { db in
            try TorrentFeed.fetchAll(
                db,
                sql: """
                    SELECT * FROM torrent_feeds
                    WHERE enabled = 1 AND (
                        last_checked_at IS NULL
                        OR datetime(last_checked_at, '+' || interval_minutes || ' minutes') <= datetime('now')
                    )
                    """
            )
        }
    }

    /// Saves what the user changed: title, words, interval, folder, on or off.
    public func update(_ feed: TorrentFeed) throws {
        try dbQueue.write { db in try feed.update(db) }
    }

    /// The feed was checked now; `error` says why it failed, nil when it worked.
    public func touch(id: Int64, error: String?) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE torrent_feeds SET last_checked_at = datetime('now'), last_error = ? WHERE id = ?",
                arguments: [error, id]
            )
        }
    }

    public func setEnabled(id: Int64, enabled: Bool) throws {
        try dbQueue.write { db in
            try db.execute(sql: "UPDATE torrent_feeds SET enabled = ? WHERE id = ?", arguments: [enabled, id])
        }
    }

    public func remove(id: Int64) throws {
        _ = try dbQueue.write { db in try TorrentFeed.deleteOne(db, key: id) }
    }

    public func isItemKnown(feedId: Int64, itemId: String) throws -> Bool {
        try dbQueue.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT 1 FROM torrent_feed_items WHERE feed_id = ? AND item_id = ?", arguments: [feedId, itemId]
            ) ?? false
        }
    }

    public func markItemKnown(feedId: Int64, itemId: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO torrent_feed_items (feed_id, item_id) VALUES (?, ?)", arguments: [feedId, itemId]
            )
        }
    }
}
