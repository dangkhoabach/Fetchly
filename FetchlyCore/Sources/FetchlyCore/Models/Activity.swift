import Foundation

/// One thing that happened to a download, for its log.
public struct ActivityEntry: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case queued
        case started
        /// Sent back to the queue by the schedule, a condition or the disk.
        case held
        case paused
        /// A connection failed and is tried again; the detail says why.
        case retrying
        /// The media link expired and was asked for again.
        case linkRenewed
        /// yt-dlp downloads it itself; the detail says why.
        case fellBack
        /// A hash to check the file against was found; the detail says where.
        case checksumFound
        /// The address failed and the next mirror takes over; the detail
        /// names it.
        case mirrorSwitched
        case completed
        case failed
        case canceled
        /// A kind written by a later version.
        case other
    }

    public var id: Int64
    public var at: Date
    public var kind: Kind
    public var detail: String?

    public init(id: Int64, at: Date, kind: Kind, detail: String? = nil) {
        self.id = id
        self.at = at
        self.kind = kind
        self.detail = detail
    }
}

/// How much was downloaded on one day, and for how long something was.
public struct DailyStat: Sendable, Equatable, Identifiable {
    /// The day in the user's calendar, as yyyy-MM-dd.
    public var day: String
    public var bytes: Int64
    /// Seconds in which at least one byte arrived.
    public var seconds: Int64

    public var id: String { day }

    public init(day: String, bytes: Int64, seconds: Int64) {
        self.day = day
        self.bytes = bytes
        self.seconds = seconds
    }

    /// Bytes per second while downloading; nil before anything was.
    public var averageSpeed: Double? { seconds > 0 ? Double(bytes) / Double(seconds) : nil }

    public static func key(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
