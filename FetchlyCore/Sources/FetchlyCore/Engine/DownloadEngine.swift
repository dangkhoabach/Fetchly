import Foundation

/// What kind of transfer a download is, which decides the engine that runs
/// it. Stored as text in `downloads.kind`; every row written before engines
/// existed is a `media` download.
public enum DownloadKind: String, Codable, Sendable, CaseIterable {
    /// A file fetched straight from its URL.
    case http
    /// A page yt-dlp understands: a video, its audio, a playlist entry.
    case media
    case torrent
}

/// One download handed to an engine: the row it belongs to, what to fetch,
/// and the private folder it works in until the result is moved to the
/// output folder. Starting the same job again after a pause continues it,
/// because the work folder is still there.
public struct DownloadJob: Sendable {
    public let id: Int64
    public let request: StartDownloadRequest
    public let workDir: URL

    public init(id: Int64, request: StartDownloadRequest, workDir: URL) {
        self.id = id
        self.request = request
        self.workDir = workDir
    }
}

/// A running transfer at one moment. What an engine can't know stays nil:
/// yt-dlp reports a percentage, not byte counts.
public struct TransferSnapshot: Sendable, Equatable {
    public var progress: DownloadProgress?
    public var downloadedBytes: Int64?
    public var totalBytes: Int64?
    public var connections: Int
    /// False for a file download that a pause or a failure would start over
    /// (the server doesn't serve ranges); nil when not known yet.
    public var canResume: Bool?
    /// A file download's byte ranges and how far each is written, for the
    /// segment map; empty while the size is unknown, and for media.
    public var segments: [Segment]
    /// Each connection of a file download, working or waiting to try again.
    public var connectionDetails: [ConnectionDetail]

    public init(
        progress: DownloadProgress? = nil, downloadedBytes: Int64? = nil, totalBytes: Int64? = nil, connections: Int,
        canResume: Bool? = nil, segments: [Segment] = [], connectionDetails: [ConnectionDetail] = []
    ) {
        self.progress = progress
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.connections = connections
        self.canResume = canResume
        self.segments = segments
        self.connectionDetails = connectionDetails
    }
}

/// One connection of a file download, as the inspector shows it.
public struct ConnectionDetail: Sendable, Equatable {
    /// The segment it fetches.
    public var segment: Int
    /// Failures so far on this connection.
    public var attempts: Int
    /// Waiting to try again after a failure.
    public var retrying: Bool

    public init(segment: Int, attempts: Int, retrying: Bool) {
        self.segment = segment
        self.attempts = attempts
        self.retrying = retrying
    }
}

/// What an engine reports about a job. Every job that starts ends with
/// exactly one of `completed`, `failed`, `paused` or `canceled`.
public enum EngineEvent: Sendable, Equatable {
    case progress(id: Int64, progress: DownloadProgress)
    /// The result is in the output folder and the work folder is gone.
    case completed(id: Int64, outputPath: String)
    case failed(id: Int64, message: String)
    /// The data is in; what is left is local work such as merging formats.
    case finishing(id: Int64)
    /// Stopped on request with the work folder kept.
    case paused(id: Int64)
    case canceled(id: Int64)
}

/// One way of transferring data. Engines know nothing about the database or
/// the queue: `DownloadManager` decides what runs and records what they
/// report.
public protocol DownloadEngine: Sendable {
    var kind: DownloadKind { get }
    var events: AsyncStream<EngineEvent> { get }
    /// Starts the job, or continues it from what its work folder holds.
    /// Throws when it can't even begin; anything later arrives as an event.
    func start(_ job: DownloadJob) async throws
    /// Stops the job and keeps its work folder; ends with `.paused`.
    func pause(id: Int64) async
    /// Stops the job; ends with `.canceled`.
    func cancel(id: Int64, deleteData: Bool) async
    /// Nil when the engine isn't running that job.
    func snapshot(id: Int64) async -> TransferSnapshot?
}
