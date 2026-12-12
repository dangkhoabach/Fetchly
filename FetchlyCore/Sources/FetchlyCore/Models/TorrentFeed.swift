import Foundation
import GRDB

/// An RSS or Atom feed whose new torrents download by themselves.
public struct TorrentFeed: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64?
    public var url: String
    public var title: String
    public var enabled: Bool
    public var intervalMinutes: Int
    /// Words an item's title must all have, separated by spaces; empty
    /// takes every item.
    public var mustContain: String
    /// Words none of which an item's title may have.
    public var mustNotContain: String
    public var outputDir: String
    public var lastCheckedAt: Date?
    /// Why the last check failed; nil when it worked.
    public var lastError: String?
    public var createdAt: Date

    public init(
        id: Int64? = nil, url: String, title: String, enabled: Bool = true, intervalMinutes: Int = 30,
        mustContain: String = "", mustNotContain: String = "", outputDir: String, lastCheckedAt: Date? = nil,
        lastError: String? = nil, createdAt: Date = Date()
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.enabled = enabled
        self.intervalMinutes = intervalMinutes
        self.mustContain = mustContain
        self.mustNotContain = mustNotContain
        self.outputDir = outputDir
        self.lastCheckedAt = lastCheckedAt
        self.lastError = lastError
        self.createdAt = createdAt
    }

    /// Whether an item's title passes the feed's words, ignoring case and
    /// accents.
    public func accepts(_ title: String) -> Bool {
        func words(_ text: String) -> [String] {
            text.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return words(mustContain).allSatisfy { title.range(of: $0, options: options) != nil }
            && !words(mustNotContain).contains { title.range(of: $0, options: options) != nil }
    }
}

extension TorrentFeed: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "torrent_feeds"

    enum CodingKeys: String, CodingKey {
        case id, url, title, enabled
        case intervalMinutes = "interval_minutes"
        case mustContain = "must_contain"
        case mustNotContain = "must_not_contain"
        case outputDir = "output_dir"
        case lastCheckedAt = "last_checked_at"
        case lastError = "last_error"
        case createdAt = "created_at"
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
