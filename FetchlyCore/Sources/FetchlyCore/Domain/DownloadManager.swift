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
    /// A yt-dlp rate string such as "5M"; `nil` means no cap.
    public var rateLimit: String?
    /// Comma-separated languages for `--sub-langs`, when subtitles are wanted.
    public var subtitleLanguages: String
    /// Puts subtitles in the video; nil does as `embedMetadata` says.
    public var embedSubtitles: Bool?
    /// Writes one extra file per chapter alongside the full video.
    public var splitChapters: Bool
    /// File downloads: the name to save under; nil lets the server's answer
    /// decide.
    public var fileName: String?
    /// File downloads: extra request headers such as Referer or Cookie.
    public var headers: [String: String]?
    /// File downloads: connections for this file; nil uses the default.
    public var connections: Int?
    /// File downloads: the page the link was found on, kept as "Where from".
    public var referrer: String?
    /// File downloads: a hash to check the finished file against, such as
    /// "sha256:<hex>" (see `Checksum`).
    public var checksum: String?
    /// Torrents: one priority per file in the torrent's order, 0 skipping
    /// the file; nil downloads every file.
    public var filePriorities: [UInt8]?
    /// Torrents: pieces in order, so a video can play before it is done.
    public var sequential: Bool?
    /// File downloads: other addresses of the same file, tried in order when
    /// `url` fails; the bytes already downloaded are kept.
    public var mirrors: [String]?

    public init(
        url: String, title: String, formatSelector: String, outputDir: String, outputFormat: String,
        embedMetadata: Bool = false, audioOnly: Bool = false, cookiesBrowser: String? = nil,
        rateLimit: String? = nil, subtitleLanguages: String = "en,vi", embedSubtitles: Bool? = nil,
        cookiesFile: String? = nil, splitChapters: Bool = false,
        fileName: String? = nil, headers: [String: String]? = nil, connections: Int? = nil, referrer: String? = nil,
        checksum: String? = nil, filePriorities: [UInt8]? = nil, sequential: Bool? = nil, mirrors: [String]? = nil
    ) {
        self.checksum = checksum
        self.mirrors = mirrors
        self.filePriorities = filePriorities
        self.sequential = sequential
        self.fileName = fileName
        self.headers = headers
        self.connections = connections
        self.referrer = referrer
        self.url = url
        self.title = title
        self.formatSelector = formatSelector
        self.outputDir = outputDir
        self.outputFormat = outputFormat
        self.embedMetadata = embedMetadata
        self.audioOnly = audioOnly
        self.cookiesBrowser = cookiesBrowser
        self.rateLimit = rateLimit
        self.subtitleLanguages = subtitleLanguages
        self.embedSubtitles = embedSubtitles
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
    /// The reasons the queue is held changed; empty when nothing holds it.
    case holdsChanged(Set<HoldReason>)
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
    private let mediaEngine: MediaPipeline
    private let httpEngine: HTTPEngine
    private let torrentEngine: TorrentEngine
    private let partialsDirectory: URL
    private var maxConcurrent: Int
    private var running: [Int64: DownloadKind] = [:]
    /// Set by `shutdown()`: nothing new starts while the app quits.
    private var isShuttingDown = false
    /// While any reason holds, nothing starts by itself (Start Now still
    /// does) and what was running waits in the queue.
    private var holds: Set<HoldReason> = []
    /// Running downloads a hold stopped: their pause puts them back in the
    /// queue instead of leaving them paused.
    private var heldBack: Set<Int64> = []
    /// Torrents whose files are moving while out of the session: they wait
    /// in the queue, and nothing deletes them meanwhile.
    private var moving: Set<Int64> = []
    /// The least free space a download folder's disk keeps; nil checks nothing.
    private var minimumFreeSpace: Int64?
    private let freeSpace: @Sendable (String) -> Int64?

    /// Samples the running downloads once a second while any run.
    private var sampler: Task<Void, Never>?
    private let userAgent: String
    private var lastWritten: [Int64: Int64] = [:]
    private var rowSpeeds: [Int64: [Double]] = [:]
    private var totalSpeeds: [Double] = []
    /// Not yet added to the day's statistics.
    private var unsaved = (bytes: Int64(0), seconds: Int64(0), samples: 0)

    public nonisolated let events: AsyncStream<DownloadEvent>
    private let eventsContinuation: AsyncStream<DownloadEvent>.Continuation

    /// - Parameters:
    ///   - partialsDirectory: where each media download's work folder is
    ///     created, one per row id. The app passes a folder in Application
    ///     Support, which macOS doesn't clear, so a paused download keeps its
    ///     data across restarts. File downloads keep their part file next to
    ///     the destination instead.
    ///   - userAgent: what file downloads send as `User-Agent`.
    ///   - httpConnections: connections per file download; nil adjusts them.
    ///   - resumeInterrupted: a download cut off by a quit or a crash goes
    ///     back in the queue instead of waiting paused for Resume.
    ///   - freeSpace: bytes free on the disk of a folder; nil when unknown.
    ///   - torrentSettings: how the torrent session runs.
    ///   - torrentBackend: where libtorrent runs; the app's torrent service.
    public init(
        ytdlpURL: URL, ffmpegURL: URL?, downloadRepo: DownloadRepository, maxConcurrent: Int = 3,
        partialsDirectory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dkb-downloader", isDirectory: true),
        userAgent: String = "Fetchly (Macintosh; macOS)", httpConnections: Int? = nil,
        perHostConnections: Int = 8, httpCredentials: (any HTTPCredentialProvider)? = nil,
        resumeInterrupted: Bool = false, freeSpace: @escaping @Sendable (String) -> Int64? = DownloadManager.volumeFreeSpace,
        torrentSettings: TorrentSettings = TorrentSettings(),
        torrentBackend: any TorrentBackend = ServiceTorrentBackend(xpcServiceName: ServiceTorrentBackend.appServiceName)
    ) {
        self.downloadRepo = downloadRepo
        self.freeSpace = freeSpace
        self.userAgent = userAgent
        let httpEngine = HTTPEngine(
            store: downloadRepo, userAgent: userAgent, connections: httpConnections,
            perHostConnections: perHostConnections, credentials: httpCredentials
        )
        self.httpEngine = httpEngine
        let torrentEngine = TorrentEngine(store: downloadRepo, settings: torrentSettings, backend: torrentBackend)
        self.torrentEngine = torrentEngine
        self.mediaEngine = MediaPipeline(ytdlpURL: ytdlpURL, ffmpegURL: ffmpegURL, http: httpEngine) { id, kind, detail in
            try? downloadRepo.appendLog(id: id, kind, detail: detail)
        }
        self.partialsDirectory = partialsDirectory
        self.maxConcurrent = max(1, maxConcurrent)
        var continuation: AsyncStream<DownloadEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
        try? downloadRepo.reconcileInterrupted(resume: resumeInterrupted)

        for engineEvents in [mediaEngine.events, httpEngine.events, torrentEngine.events] {
            Task { [weak self] in
                for await event in engineEvents {
                    guard let self else { return }
                    await self.handle(event)
                }
            }
        }
    }

    private func engine(for kind: DownloadKind) -> any DownloadEngine {
        switch kind {
        case .http: return httpEngine
        case .media: return mediaEngine
        case .torrent: return torrentEngine
        }
    }

    /// Bytes per second over everything the HTTP engine fetches, media
    /// formats included, and the same again over every torrent; nil for no
    /// limit. A media download yt-dlp fetches itself keeps its own
    /// `--limit-rate`.
    public func setSpeedLimit(_ bytesPerSecond: Int64?) async {
        await httpEngine.setSpeedLimit(bytesPerSecond)
        await torrentEngine.setSpeedLimit(bytesPerSecond)
    }

    /// Where libtorrent runs; it also reads .torrent files and magnet links.
    public nonisolated var torrentBackend: any TorrentBackend {
        torrentEngine.backend
    }

    public func setTorrentSettings(_ settings: TorrentSettings) async {
        await torrentEngine.apply(settings)
    }

    /// Addresses whose peers and trackers are refused; `.none` refuses nothing.
    public func setTorrentIPFilter(_ filter: TorrentIPFilter) async {
        await torrentEngine.setIPFilter(filter)
    }

    /// Stops sharing a finished torrent; its files stay.
    public func stopSeeding(downloadId: Int64) async {
        await torrentEngine.stopSeeding(id: downloadId)
    }

    /// What a torrent link holds, before it is added: a magnet link's
    /// metadata comes from its peers within `timeout`, a .torrent file is
    /// read from disk or downloaded.
    public func loadTorrent(
        _ link: String, userAgent: String, headers: [String: String] = [:], timeout: Duration = .seconds(90)
    ) async throws -> TorrentOffer {
        if link.lowercased().hasPrefix("magnet:") {
            let metadata = try await torrentEngine.fetchMetadata(magnet: link, timeout: timeout)
            return try TorrentOffer(metadata: metadata, magnet: link, backend: torrentEngine.backend)
        }
        guard let url = URL(string: link) else { throw TorrentError.rejected("Not a torrent link") }
        return try await TorrentOffer.read(from: url, userAgent: userAgent, headers: headers, backend: torrentEngine.backend)
    }

    /// A torrent from a feed, with every file of it; nil when it is already
    /// in the queue or was downloaded. A magnet link starts at once and
    /// reads its metadata from its peers in the queue.
    public func startFeedTorrent(_ link: String, title: String, outputDir: String) async throws -> Int64? {
        let request = { (url: String) in
            StartDownloadRequest(url: url, title: title, formatSelector: "", outputDir: outputDir, outputFormat: "")
        }
        if link.lowercased().hasPrefix("magnet:") {
            guard let hash = torrentEngine.backend.infoHash(ofMagnet: link) else {
                throw TorrentError.rejected("Not a torrent link")
            }
            // Its info-hash is saved only once its metadata arrives, so the
            // same link still waiting for its peers is found by the link.
            if try downloadRepo.duplicate(ofTorrent: hash) != nil || downloadRepo.duplicate(of: link) != nil { return nil }
            return try await start(request(link), kind: .torrent)
        }
        guard let url = URL(string: link) else { throw TorrentError.rejected("Not a torrent link") }
        let offer = try await TorrentOffer.read(from: url, userAgent: userAgent, headers: [:], backend: torrentEngine.backend)
        if try downloadRepo.duplicate(ofTorrent: offer.info.infoHash) != nil { return nil }
        return try await start(request(offer.magnet), kind: .torrent, torrentMetadata: offer.metadata)
    }

    /// A torrent in the session, running or seeding; nil otherwise.
    public func torrentStatus(downloadId: Int64) async -> TorrentStatus? {
        await torrentEngine.status(id: downloadId)
    }

    /// The pieces a torrent in the session has; none outside it.
    public func torrentPieces(downloadId: Int64) async -> [Bool] {
        await torrentEngine.pieces(id: downloadId)
    }

    /// The finished torrents sharing now.
    public func seedingTorrents() async -> [Int64: TorrentStatus] {
        await torrentEngine.seeding()
    }

    /// Bytes per second sent over every torrent.
    public func torrentUploadRate() async -> Int {
        await torrentEngine.uploadRate()
    }

    /// Torrents downloading or sharing: what a quit would stop.
    public func activeTorrentCount() async -> Int {
        running.values.filter { $0 == .torrent }.count + (await torrentEngine.seeding()).count
    }

    /// What the inspector shows of a torrent row. One outside the session
    /// has no status, peers or pieces: its files come from its metadata,
    /// with the choices of its request.
    public func torrentDetails(downloadId: Int64) async -> TorrentDetails? {
        if let details = await torrentEngine.details(id: downloadId) { return details }
        guard let state = try? downloadRepo.torrentState(id: downloadId), let metadata = state.metadata,
              let info = try? torrentEngine.backend.parse(metadata)
        else { return nil }
        let priorities = (try? downloadRepo.request(id: downloadId))?.filePriorities
        let files = info.files.enumerated().map { index, file in
            var file = file
            if let priorities, index < priorities.count { file.priority = priorities[index] }
            if state.completed, file.priority > 0 { file.done = file.size }
            return file
        }
        return TorrentDetails(status: nil, files: files, peers: [], trackers: [], pieces: [])
    }

    /// Files to download or skip, kept for later starts and applied at once
    /// to a running torrent. One file at least stays wanted, and a finished
    /// torrent keeps what it has.
    public func setTorrentFilePriorities(downloadId: Int64, _ priorities: [UInt8]) async throws {
        guard priorities.contains(where: { $0 > 0 }) else {
            throw TorrentError.rejected("At least one file must be downloaded")
        }
        guard try downloadRepo.status(id: downloadId) != .completed else {
            throw TorrentError.rejected("The torrent has finished")
        }
        try downloadRepo.updateRequest(id: downloadId) { $0.filePriorities = priorities }
        await torrentEngine.setFilePriorities(id: downloadId, priorities)
    }

    /// In order, both ends of each file first, so a video plays early.
    public func setTorrentSequential(downloadId: Int64, _ sequential: Bool) async throws {
        try downloadRepo.updateRequest(id: downloadId) { $0.sequential = sequential }
        await torrentEngine.setSequential(id: downloadId, sequential)
    }

    public func setTorrentLimits(downloadId: Int64, _ limits: TorrentLimits) async throws {
        try await torrentEngine.setLimits(id: downloadId, limits)
    }

    /// For a torrent in the session.
    public func setTorrentTrackers(downloadId: Int64, _ trackers: [(url: String, tier: Int)]) async {
        await torrentEngine.setTrackers(id: downloadId, trackers)
    }

    /// Checks a torrent's files again, at once or when it next starts.
    public func recheckTorrent(downloadId: Int64) async {
        await torrentEngine.recheck(id: downloadId)
    }

    /// Shares a finished torrent again.
    public func startSeeding(downloadId: Int64) async {
        guard !moving.contains(downloadId), (try? downloadRepo.status(id: downloadId)) == .completed else { return }
        await torrentEngine.startSeeding(id: downloadId)
    }

    /// Moves a torrent's files to `folder`, and the row with them: through
    /// libtorrent while it is in the session, else directly, while the row
    /// waits. Throws when a file of the same name is already there.
    public func moveTorrent(downloadId: Int64, to folder: String) async throws {
        if await torrentEngine.status(id: downloadId) != nil {
            try await torrentEngine.move(id: downloadId, to: folder)
            return
        }
        guard running[downloadId] == nil, !moving.contains(downloadId),
              let request = try downloadRepo.request(id: downloadId)
        else { throw TorrentError.rejected("The torrent can't move now") }
        moving.insert(downloadId)
        defer { moving.remove(downloadId) }
        if let metadata = try downloadRepo.torrentState(id: downloadId)?.metadata {
            let info = try torrentEngine.backend.parse(metadata)
            let source = request.outputDir
            try await Task.detached { try TorrentEngine.moveFiles(of: info, from: source, to: folder) }.value
        }
        try downloadRepo.relocate(id: downloadId, outputDir: folder)
        // It may have been queued meanwhile.
        moving.remove(downloadId)
        await admit()
    }

    /// Connections per file download from now on; nil adjusts them.
    public func setHTTPConnections(_ connections: Int?) async {
        await httpEngine.setConnections(connections)
    }

    /// Most connections to one server over all downloads, from now on.
    public func setPerHostConnections(_ connections: Int) async {
        await httpEngine.setPerHostConnections(connections)
    }

    /// After the server rules were edited.
    public func reloadHostRules() async {
        await httpEngine.reloadHostRules()
    }

    /// Called once at launch: removes work folders no row needs any more,
    /// then starts what was waiting when the app last quit.
    public func restore() async {
        removeOrphanedWorkDirs()
        await httpEngine.startWatchingNetwork()
        await torrentEngine.restoreSeeding()
        await admit()
    }

    /// Before the Mac sleeps: file downloads store their progress, so a
    /// wake that never comes loses nothing.
    public func systemWillSleep() async {
        await httpEngine.checkpointAll()
        await torrentEngine.checkpointAll()
    }

    /// After a wake the old connections are usually dead; file downloads
    /// open them again from where they were.
    public func systemDidWake() async {
        await httpEngine.networkChanged()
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
        try await start(request, kind: .media)
    }

    /// `kind` picks the engine: `.http` for a file fetched straight from its
    /// URL, `.media` for a page yt-dlp reads.
    /// `torrentMetadata` is a .torrent file's content; the request's URL is
    /// then a magnet link for the same torrent.
    @discardableResult
    public func start(
        _ request: StartDownloadRequest, kind: DownloadKind, torrentMetadata: Data? = nil
    ) async throws -> Int64 {
        let engineName = switch kind {
        case .http: "http"
        case .media: "ytdlp"
        case .torrent: "libtorrent"
        }
        let info = try torrentMetadata.map(torrentEngine.backend.parse)
        let downloadId = try downloadRepo.insertQueued(request: request, kind: kind, engine: engineName)
        if let torrentMetadata, let info {
            try downloadRepo.saveTorrentMetadata(id: downloadId, torrentMetadata, infoHash: info.infoHash, name: info.name)
        }
        try? downloadRepo.appendLog(id: downloadId, .queued)
        if let error = await admit(reportingFailuresExcept: downloadId)[downloadId] {
            throw error
        }
        return downloadId
    }

    /// Running: the engine stops it and keeps its data, then it reads as
    /// paused. Queued: it is held back until resumed.
    @discardableResult
    public func pause(downloadId: Int64) async -> Bool {
        if let kind = running[downloadId] {
            await engine(for: kind).pause(id: downloadId)
            return true
        }
        guard (try? downloadRepo.status(id: downloadId)) == .queued else { return false }
        try? downloadRepo.setStatus(id: downloadId, status: .paused)
        try? downloadRepo.appendLog(id: downloadId, .paused)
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

    /// Starts a waiting or paused download at once, past the queue and the
    /// limit of downloads at a time.
    @discardableResult
    public func startNow(downloadId: Int64) async -> Bool {
        guard !isShuttingDown, running[downloadId] == nil, !moving.contains(downloadId),
              let status = try? downloadRepo.status(id: downloadId), status == .queued || status == .paused,
              let kind = try? downloadRepo.kind(id: downloadId)
        else { return false }
        if let error = await launch(downloadId, kind: kind) {
            eventsContinuation.yield(.failed(downloadId: downloadId, message: "\(error)"))
            return false
        }
        return true
    }

    // MARK: - Holds

    public var currentHolds: Set<HoldReason> { holds }

    /// Adds or removes one reason to hold the queue. The first reason sends
    /// what is running back to the queue, keeping its data; when the last
    /// one goes, the queue runs again.
    public func setHold(_ reason: HoldReason, _ active: Bool) async {
        let before = holds
        if active { holds.insert(reason) } else { holds.remove(reason) }
        guard holds != before else { return }
        eventsContinuation.yield(.holdsChanged(holds))
        await torrentEngine.setSeedingHeld(!holds.isEmpty)
        if holds.isEmpty {
            await admit()
        } else if before.isEmpty {
            for (id, kind) in running {
                heldBack.insert(id)
                await engine(for: kind).pause(id: id)
            }
        }
    }

    /// nil stops checking the disks.
    public func setMinimumFreeSpace(_ bytes: Int64?) async {
        minimumFreeSpace = bytes
        await checkDiskSpace()
    }

    /// Holds the queue while the disk of a folder that something is
    /// downloading to, or waiting to, has less free space than the minimum,
    /// and lets it go once there is room again. The app calls it from time
    /// to time while downloads run.
    public func checkDiskSpace() async {
        guard let minimumFreeSpace else {
            await setHold(.diskSpace, false)
            return
        }
        let ids = Array(running.keys) + ((try? downloadRepo.queuedCandidates().map(\.id)) ?? [])
        let folders = Set(ids.compactMap { try? downloadRepo.request(id: $0)?.outputDir })
        await setHold(.diskSpace, folders.contains { (freeSpace($0) ?? .max) < minimumFreeSpace })
    }

    /// The space free for downloads on the disk of `path`, or of its nearest
    /// folder that exists, counting what macOS can clear on its own.
    public static func volumeFreeSpace(_ path: String) -> Int64? {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
        }
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    /// Pauses everything running and holds everything waiting.
    public func pauseAll() async {
        let waiting = (try? downloadRepo.queuedCandidates().map(\.id)) ?? []
        for id in Array(running.keys) + waiting {
            await pause(downloadId: id)
        }
    }

    /// Puts every paused download back in the queue, each in its old place.
    public func resumeAll() async {
        for row in (try? downloadRepo.list()) ?? [] where row.status == .paused {
            if let id = row.id { try? downloadRepo.setStatus(id: id, status: .queued) }
        }
        await admit()
    }

    /// Queues a failed or cancelled download again on the same row, behind
    /// what is already waiting. A failed file download continues from its
    /// part file when the server still has the same file. Rows from before
    /// the queue was kept have no request and can't.
    @discardableResult
    public func retry(downloadId: Int64) async -> Bool {
        guard let status = try? downloadRepo.status(id: downloadId), status == .error || status == .canceled,
              (try? downloadRepo.request(id: downloadId)) != nil,
              (try? downloadRepo.requeue(id: downloadId)) != nil
        else { return false }
        await admit()
        return true
    }

    public func cancel(downloadId: Int64) async {
        if let kind = running[downloadId] {
            await engine(for: kind).cancel(id: downloadId, deleteData: true)
            return
        }
        // Not running: nothing to stop, so the row and its data go at once, or
        // a queued row would start later as if it had never been cancelled.
        guard !moving.contains(downloadId), let status = try? downloadRepo.status(id: downloadId), status.isActive else { return }
        try? downloadRepo.setStatus(id: downloadId, status: .canceled)
        try? downloadRepo.appendLog(id: downloadId, .canceled)
        await discardData(downloadId: downloadId)
        eventsContinuation.yield(.canceled(downloadId: downloadId))
    }

    /// Removes what an unfinished download left on disk: a media download's
    /// work folder, a file download's part file, a torrent's files. A
    /// finished torrent stops seeding. For a row about to be deleted from
    /// the library, or one that won't be retried.
    public func discardData(downloadId: Int64) async {
        guard running[downloadId] == nil, !moving.contains(downloadId) else { return }
        try? FileManager.default.removeItem(at: workDir(for: downloadId))
        await httpEngine.discard(id: downloadId)
        await torrentEngine.discard(id: downloadId)
    }

    /// Called when the app quits. Pauses everything running so no yt-dlp or
    /// ffmpeg process is left behind, and waits up to `timeout` for the
    /// engines to confirm. A row that doesn't confirm in time is still
    /// `downloading` in the database, and the next launch reads it as
    /// interrupted. Queued rows stay queued. With `resumeAtNextLaunch` the
    /// downloads that were running go back in the queue, so the next launch
    /// continues them by itself.
    public func shutdown(timeout: Duration = .seconds(3), resumeAtNextLaunch: Bool = false) async {
        isShuttingDown = true
        let wereRunning = Array(running.keys)
        for (id, kind) in running {
            await engine(for: kind).pause(id: id)
        }
        let deadline = ContinuousClock.now + timeout
        while !running.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        // Seeding torrents store their resume data and seed again next time.
        await torrentEngine.shutdown(timeout: .seconds(2))
        saveStats()
        guard resumeAtNextLaunch else { return }
        for id in wereRunning where running[id] == nil && (try? downloadRepo.status(id: id)) == .paused {
            try? downloadRepo.setStatus(id: id, status: .queued)
        }
    }

    public func snapshot(downloadId: Int64) async -> TransferSnapshot? {
        guard let kind = running[downloadId] else { return nil }
        return await engine(for: kind).snapshot(id: downloadId)
    }

    // MARK: - Speed and statistics

    /// Seconds of speed kept for the charts.
    public static let historyLength = 60

    /// Bytes per second of one running download, one value a second, oldest
    /// first.
    public func speedHistory(downloadId: Int64) -> [Double] {
        rowSpeeds[downloadId] ?? []
    }

    /// The same over every running download.
    public func totalSpeedHistory() -> [Double] {
        totalSpeeds
    }

    private func startSampling(_ id: Int64) {
        lastWritten[id] = (try? downloadRepo.storedProgress(id: id)) ?? 0
        guard sampler == nil else { return }
        sampler = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, await self.sample() else { return }
            }
        }
    }

    /// One second of every running download; false once none runs.
    private func sample() async -> Bool {
        var total: Int64 = 0
        var totalSpeed = 0.0
        for (id, kind) in running {
            guard let snapshot = await engine(for: kind).snapshot(id: id), running[id] != nil else { continue }
            let speed: Double
            if let written = snapshot.downloadedBytes {
                let delta = max(0, written - (lastWritten[id] ?? written))
                lastWritten[id] = written
                total += delta
                speed = Double(delta)
            } else if let progress = snapshot.progress, !progress.percent.hasPrefix("100") {
                // yt-dlp tells its speed, not its bytes, and its last line stays
                // while it merges. `settle` counts the bytes once it is done.
                speed = progress.bytesPerSecond ?? 0
            } else {
                speed = 0
            }
            totalSpeed += speed
            rowSpeeds[id] = Array((rowSpeeds[id, default: []] + [speed]).suffix(Self.historyLength))
        }
        totalSpeeds = Array((totalSpeeds + [totalSpeed]).suffix(Self.historyLength))
        unsaved.bytes += total
        if total > 0 { unsaved.seconds += 1 }
        unsaved.samples += 1
        if unsaved.samples >= 10 { saveStats() }
        guard running.isEmpty else { return true }
        saveStats()
        sampler = nil
        totalSpeeds = []
        return false
    }

    /// A download stopped: what arrived since the last sample still counts.
    private func settle(_ id: Int64, completed: Bool) {
        guard let last = lastWritten.removeValue(forKey: id) else { return }
        rowSpeeds[id] = nil
        let progress = try? downloadRepo.progress(id: id)
        let written = completed ? (progress?.total ?? progress?.written) : progress?.written
        if let written, written > last { unsaved.bytes += written - last }
    }

    private func saveStats() {
        try? downloadRepo.addDailyStat(day: DailyStat.key(for: Date()), bytes: unsaved.bytes, seconds: unsaved.seconds)
        unsaved = (0, 0, 0)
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
        guard !isShuttingDown, holds.isEmpty else { return [:] }
        var failures: [Int64: any Error] = [:]
        let candidates = ((try? downloadRepo.queuedCandidates()) ?? []).filter { !moving.contains($0.id) }
        let runningByKind = Dictionary(running.values.map { ($0, 1) }, uniquingKeysWith: +)
        let ids = QueueCoordinator.admissions(
            candidates: candidates, running: runningByKind, limits: .init(global: maxConcurrent)
        )
        let kinds = Dictionary(candidates.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        for id in ids {
            if let minimumFreeSpace, let folder = try? downloadRepo.request(id: id)?.outputDir,
               let free = freeSpace(folder), free < minimumFreeSpace {
                await setHold(.diskSpace, true)
                break
            }
            guard let error = await launch(id, kind: kinds[id] ?? .media) else { continue }
            failures[id] = error
            if id != silentId {
                eventsContinuation.yield(.failed(downloadId: id, message: "\(error)"))
            }
        }
        return failures
    }

    /// Hands one row to its engine; a row that can't start is marked as
    /// failed and its error returned.
    private func launch(_ id: Int64, kind: DownloadKind) async -> (any Error)? {
        let dir = workDir(for: id)
        running[id] = kind
        try? downloadRepo.setStatus(id: id, status: .downloading)
        try? downloadRepo.appendLog(id: id, .started)
        startSampling(id)
        do {
            guard let request = try downloadRepo.request(id: id) else {
                throw CocoaError(.coderValueNotFound)
            }
            // A file download's `work_dir` holds its part file's path,
            // which the HTTP engine records itself.
            if kind == .media { try? downloadRepo.setWorkDir(id: id, workDir: dir.path) }
            try await engine(for: kind).start(DownloadJob(id: id, request: request, workDir: dir))
            return nil
        } catch {
            running[id] = nil
            settle(id, completed: false)
            try? downloadRepo.setStatus(id: id, status: .error, errorMessage: HTTPTransfer.message(for: error))
            try? downloadRepo.appendLog(id: id, .failed, detail: HTTPTransfer.message(for: error))
            if kind == .media { try? FileManager.default.removeItem(at: dir) }
            return error
        }
    }

    private func handle(_ event: EngineEvent) async {
        switch event {
        case .progress(let id, let progress):
            eventsContinuation.yield(.progress(downloadId: id, progress: progress))
            return
        case .finishing(let id):
            try? downloadRepo.setStatus(id: id, status: .finishing)
            return
        case .completed(let id, let outputPath):
            running[id] = nil
            heldBack.remove(id)
            settle(id, completed: true)
            try? downloadRepo.setStatus(id: id, status: .completed)
            try? downloadRepo.appendLog(id: id, .completed)
            try? downloadRepo.setOutputPath(id: id, outputPath: outputPath)
            eventsContinuation.yield(.completed(downloadId: id, outputPath: outputPath))
        case .failed(let id, let message):
            running[id] = nil
            heldBack.remove(id)
            settle(id, completed: false)
            try? downloadRepo.setStatus(id: id, status: .error, errorMessage: message)
            try? downloadRepo.appendLog(id: id, .failed, detail: message)
            eventsContinuation.yield(.failed(downloadId: id, message: message))
        case .paused(let id):
            running[id] = nil
            // Stopped by a hold: it waits in the queue for the hold to end.
            let held = heldBack.remove(id) != nil
            settle(id, completed: false)
            try? downloadRepo.setStatus(id: id, status: held ? .queued : .paused)
            try? downloadRepo.appendLog(id: id, held ? .held : .paused)
            eventsContinuation.yield(.paused(downloadId: id))
        case .canceled(let id):
            running[id] = nil
            heldBack.remove(id)
            settle(id, completed: false)
            try? downloadRepo.setStatus(id: id, status: .canceled)
            try? downloadRepo.appendLog(id: id, .canceled)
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
