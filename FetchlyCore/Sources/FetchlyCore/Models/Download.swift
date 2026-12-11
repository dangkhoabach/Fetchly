import Foundation
import GRDB

public enum DownloadStatus: String, Codable, Sendable, CaseIterable {
    /// Accepted and waiting for a slot. The queue lives in the database, so
    /// a queued row starts by itself after the app opens again.
    case queued
    case downloading
    /// Stopped with its work folder kept; Resume continues where it was.
    case paused
    /// Downloaded and being merged or post-processed.
    case finishing
    case completed
    case error
    case canceled

    /// Still the queue's business rather than history.
    public var isActive: Bool {
        switch self {
        case .queued, .downloading, .paused, .finishing: return true
        case .completed, .error, .canceled: return false
        }
    }

    /// Statuses are plain text and later versions add more of them. One this
    /// version doesn't know reads as an error instead of failing the whole
    /// list, so opening the library after a downgrade still shows it.
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = DownloadStatus(rawValue: raw) ?? .error
    }
}

public struct Download: Codable, Identifiable, Equatable, Sendable {
    public var id: Int64?
    public var url: String
    public var title: String
    public var formatSelector: String
    public var outputDir: String
    public var outputPath: String?
    public var status: DownloadStatus
    public var errorMessage: String?
    public var createdAt: Date
    public var kind: DownloadKind
    /// Order in the queue; new rows go to the end.
    public var position: Int64
    /// Higher starts first.
    public var priority: Int
    public var completedAt: Date?
    /// Set only when the user moved the row to a category; otherwise
    /// `CategoryRules.category(of:)` works it out.
    public var category: FileCategory?

    public init(
        id: Int64? = nil,
        url: String,
        title: String,
        formatSelector: String,
        outputDir: String,
        outputPath: String? = nil,
        status: DownloadStatus = .downloading,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        kind: DownloadKind = .media,
        position: Int64 = 0,
        priority: Int = 0,
        completedAt: Date? = nil,
        category: FileCategory? = nil
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.formatSelector = formatSelector
        self.outputDir = outputDir
        self.outputPath = outputPath
        self.status = status
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.kind = kind
        self.position = position
        self.priority = priority
        self.completedAt = completedAt
        self.category = category
    }
}

extension Download: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "downloads"

    enum CodingKeys: String, CodingKey {
        case id, url, title
        case formatSelector = "format_selector"
        case outputDir = "output_dir"
        case outputPath = "output_path"
        case status
        case errorMessage = "error_message"
        case createdAt = "created_at"
        case kind, position, priority
        case completedAt = "completed_at"
        case category
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
