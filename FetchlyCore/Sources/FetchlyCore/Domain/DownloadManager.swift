import Foundation

/// Everything needed to run one download, kept as JSON on its row so the
/// download can start, or start again, in a later session. A field added
/// later must decode when missing (`decodeIfPresent`), or rows queued by an
/// older version would no longer load.
public struct StartDownloadRequest: Codable, Sendable, Equatable {
    public var url: String
    public var title: String
    public var formatSelector: String
    public var outputDir: String
    public var outputFormat: String
    public var embedMetadata: Bool
    public var audioOnly: Bool
    public var cookiesBrowser: String?
    /// Path to a Netscape-format cookies.txt. Takes precedence over
    /// `cookiesBrowser` — reading a browser's own store and reading an
    /// exported file are two ways of doing the same thing, and passing both
    /// to yt-dlp is an error.
    public var cookiesFile: String?
    public var useAria2c: Bool
    /// A yt-dlp rate string such as "5M"; `nil` means no cap.
    public var rateLimit: String?
    /// Comma-separated languages for `--sub-langs`. Only consulted when
    /// `embedMetadata` is on, which is what pulls subtitles in at all.
    public var subtitleLanguages: String
    /// Writes one extra file per chapter alongside the full video.
    public var splitChapters: Bool

    public init(
        url: String, title: String, formatSelector: String, outputDir: String, outputFormat: String,
        embedMetadata: Bool = false, audioOnly: Bool = false, cookiesBrowser: String? = nil, useAria2c: Bool = false,
        rateLimit: String? = nil, subtitleLanguages: String = "en,vi",
        cookiesFile: String? = nil, splitChapters: Bool = false
    ) {
        self.url = url
        self.title = title
        self.formatSelector = formatSelector
        self.outputDir = outputDir
        self.outputFormat = outputFormat
        self.embedMetadata = embedMetadata
        self.audioOnly = audioOnly
        self.cookiesBrowser = cookiesBrowser
        self.useAria2c = useAria2c
        self.rateLimit = rateLimit
        self.subtitleLanguages = subtitleLanguages
        self.cookiesFile = cookiesFile
        self.splitChapters = splitChapters
    }
}

public enum DownloadEvent: Sendable, Equatable {
    case progress(downloadId: Int64, progress: DownloadProgress)
    case completed(downloadId: Int64, outputPath: String)
    case failed(downloadId: Int64, message: String)
    case canceled(downloadId: Int64)
    case paused(downloadId: Int64)
}

/// The app's one entry point for downloads. The queue lives in the
/// database: `start` adds a row with its request, and whatever is queued
/// runs as slots free up, in this session or the next. The work itself is
/// done by an engine; this records what the engine reports and admits the
/// next row.
///
/// Every row this session hands to an engine is in `running` until the
/// engine reports how it ended, which is what the concurrency limit counts.
/// `running` and the row's status change before any `await`, so a call that
/// interleaves at a suspension point never admits the same row twice.
public actor DownloadManager {
    private let downloadRepo: DownloadRepository
    private let mediaEngine: YtdlpEngine
    private let partialsDirectory: URL
    private var maxConcurrent: Int
    private var running: [Int64: DownloadKind] = [:]
    /// Set by `shutdown()`: nothing new starts while the app quits.
    private var isShuttingDown = false

    public nonisolated let events: AsyncStream<DownloadEvent>
    private let eventsContinuation: AsyncStream<DownloadEvent>.Continuation

    /// - Parameter partialsDirectory: where each download's work folder is
    ///   created, one per row id. The app passes a folder in Application
    ///   Support, which macOS doesn't clear, so a paused download keeps its
    ///   data across restarts.
    public init(
        ytdlpURL: URL, ffmpegURL: URL?, downloadRepo: DownloadRepository, maxConcurrent: Int = 3,
        partialsDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dkb-downloader", isDirectory: true)
    ) {
        self.downloadRepo = downloadRepo
        self.mediaEngine = YtdlpEngine(ytdlpURL: ytdlpURL, ffmpegURL: ffmpegURL)
        self.partialsDirectory = partialsDirectory
        self.maxConcurrent = max(1, maxConcurrent)
        var continuation: AsyncStream<DownloadEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
        try? downloadRepo.reconcileInterrupted()

        let engineEvents = mediaEngine.events
        Task { [weak self] in
            for await event in engineEvents {
                guard let self else { return }
                await self.handle(event)
            }
        }
    }

    /// Called once at launch: removes work folders no row needs any more,
    /// then starts what was waiting when the app last quit.
    public func restore() async {
        removeOrphanedWorkDirs()
        await admit()
    }

    /// Raising the limit immediately admits whatever is already waiting;
    /// lowering it only applies to downloads that haven't started yet, since
    /// stopping something already in progress to honour a settings change
    /// would be a surprise.
    public func setMaxConcurrent(_ value: Int) async {
        maxConcurrent = max(1, value)
        await admit()
    }

    /// Queues the download and starts it at once if a slot is free. The id is
    /// valid either way. Throws only when this download was due to start and
    /// couldn't; the row is then marked as failed.
    @discardableResult
    public func start(_ request: StartDownloadRequest) async throws -> Int64 {
        let downloadId = try downloadRepo.insertQueued(request: request, kind: .media, engine: "ytdlp")
        if let error = await admit(reportingFailuresExcept: downloadId)[downloadId] {
            throw error
        }
        return downloadId
    }

    /// Running: the engine stops it and keeps its data, then it reads as
    /// paused. Queued: it is held back until resumed.
    @discardableResult
    public func pause(downloadId: Int64) async -> Bool {
        if running[downloadId] != nil {
            await mediaEngine.pause(id: downloadId)
            return true
        }
        guard (try? downloadRepo.status(id: downloadId)) == .queued else { return false }
        try? downloadRepo.setStatus(id: downloadId, status: .paused)
        eventsContinuation.yield(.paused(downloadId: downloadId))
        return true
    }

    /// Puts a paused download back in its old place in the queue; it
    /// continues from its work folder when its turn comes.
    @discardableResult
    public func resume(downloadId: Int64) async -> Bool {
        guard (try? downloadRepo.status(id: downloadId)) == .paused else { return false }
        try? downloadRepo.setStatus(id: downloadId, status: .queued)
        await admit()
        return true
    }

    public func cancel(downloadId: Int64) async {
        if running[downloadId] != nil {
            await mediaEngine.cancel(id: downloadId, deleteData: true)
            return
        }
        // Not running: nothing to stop, so the row and its data go at once, or
        // a queued row would start later as if it had never been cancelled.
        guard let status = try? downloadRepo.status(id: downloadId), status.isActive else { return }
        try? downloadRepo.setStatus(id: downloadId, status: .canceled)
        try? FileManager.default.removeItem(at: workDir(for: downloadId))
        eventsContinuation.yield(.canceled(downloadId: downloadId))
    }

    /// Called when the app quits. Pauses everything running so no yt-dlp or
    /// ffmpeg process is left behind, and waits up to `timeout` for the
    /// engines to confirm. A row that doesn't confirm in time is still
    /// `downloading` in the database, and the next launch reads it as paused
    /// too. Queued rows stay queued.
    public func shutdown(timeout: Duration = .seconds(3)) async {
        isShuttingDown = true
        for id in running.keys {
            await mediaEngine.pause(id: id)
        }
        let deadline = ContinuousClock.now + timeout
        while !running.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    public func snapshot(downloadId: Int64) async -> TransferSnapshot? {
        await mediaEngine.snapshot(id: downloadId)
    }

    // MARK: - Queue

    func workDir(for downloadId: Int64) -> URL {
        partialsDirectory.appendingPathComponent(String(downloadId), isDirectory: true)
    }

    /// Starts queued rows while slots are free. A row that can't start is
    /// marked as failed and the queue moves on rather than stalling behind
    /// it. Returns the errors by id; each one is also reported as a `.failed`
    /// event, except for `silentId`, whose caller throws it instead.
    @discardableResult
    private func admit(reportingFailuresExcept silentId: Int64? = nil) async -> [Int64: any Error] {
        guard !isShuttingDown else { return [:] }
        var failures: [Int64: any Error] = [:]
        let candidates = (try? downloadRepo.queuedCandidates()) ?? []
        let runningByKind = Dictionary(running.values.map { ($0, 1) }, uniquingKeysWith: +)
        let ids = QueueCoordinator.admissions(
            candidates: candidates, running: runningByKind, limits: .init(global: maxConcurrent)
        )
        for id in ids {
            let dir = workDir(for: id)
            running[id] = .media
            try? downloadRepo.setStatus(id: id, status: .downloading)
            do {
                guard let request = try downloadRepo.request(id: id) else {
                    throw CocoaError(.coderValueNotFound)
                }
                try? downloadRepo.setWorkDir(id: id, workDir: dir.path)
                try await mediaEngine.start(DownloadJob(id: id, request: request, workDir: dir))
            } catch {
                running[id] = nil
                try? downloadRepo.setStatus(id: id, status: .error, errorMessage: "\(error)")
                try? FileManager.default.removeItem(at: dir)
                failures[id] = error
                if id != silentId {
                    eventsContinuation.yield(.failed(downloadId: id, message: "\(error)"))
                }
            }
        }
        return failures
    }

    private func handle(_ event: EngineEvent) async {
        switch event {
        case .progress(let id, let progress):
            eventsContinuation.yield(.progress(downloadId: id, progress: progress))
            return
        case .completed(let id, let outputPath):
            running[id] = nil
            try? downloadRepo.setStatus(id: id, status: .completed)
            try? downloadRepo.setOutputPath(id: id, outputPath: outputPath)
            eventsContinuation.yield(.completed(downloadId: id, outputPath: outputPath))
        case .failed(let id, let message):
            running[id] = nil
            try? downloadRepo.setStatus(id: id, status: .error, errorMessage: message)
            eventsContinuation.yield(.failed(downloadId: id, message: message))
        case .paused(let id):
            running[id] = nil
            try? downloadRepo.setStatus(id: id, status: .paused)
            eventsContinuation.yield(.paused(downloadId: id))
        case .canceled(let id):
            running[id] = nil
            try? downloadRepo.setStatus(id: id, status: .canceled)
            eventsContinuation.yield(.canceled(downloadId: id))
        }
        // A slot is free now.
        await admit()
    }

    /// Work folders whose row is finished, failed, cancelled or deleted. A
    /// folder of a row that is still queued or paused holds data it will
    /// continue from, so it stays.
    private func removeOrphanedWorkDirs() {
        guard let active = try? downloadRepo.activeIds(),
              let entries = try? FileManager.default.contentsOfDirectory(
                at: partialsDirectory, includingPropertiesForKeys: nil
              )
        else { return }
        for entry in entries where !(Int64(entry.lastPathComponent).map(active.contains) ?? false) {
            try? FileManager.default.removeItem(at: entry)
        }
    }
}
