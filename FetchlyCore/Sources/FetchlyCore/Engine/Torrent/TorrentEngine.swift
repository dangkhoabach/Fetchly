import Foundation

/// Downloads torrents and magnet links with libtorrent, and keeps sharing
/// what finished until its limits are reached. One session serves every
/// torrent: it opens with the first one and closes a while after the last.
///
/// The queue stays the app's. A torrent runs only while `DownloadManager`
/// lets it, libtorrent's own queue is off, and a finished torrent leaves its
/// slot at once even while it goes on seeding.
///
/// A pause, a finish and a quit each save libtorrent's resume data first,
/// so the torrent continues later without checking its files again.
public actor TorrentEngine: DownloadEngine {
    public nonisolated let kind = DownloadKind.torrent
    public nonisolated let events: AsyncStream<EngineEvent>
    private let eventsContinuation: AsyncStream<EngineEvent>.Continuation

    struct Timing {
        var tick: Duration = .milliseconds(500)
        /// How long a pause or a finish waits for resume data.
        var resumeTimeout: Duration = .seconds(5)
        var progressSave: Duration = .seconds(5)
        /// Resume data of running torrents, for a crash.
        var resumeSave: Duration = .seconds(120)
        var idleClose: Duration = .seconds(30)
    }

    private enum Phase {
        case downloading
        /// Waits for its resume data, then leaves the session as paused.
        case pausing
        /// All wanted data is in; waits for its resume data, then completes.
        case finishing
        /// Finished, no longer a job of the queue, and uploading.
        case seeding
        /// Waits for its resume data, then leaves the session.
        case stopping
    }

    private struct Torrent {
        var request: StartDownloadRequest
        var phase: Phase
        /// Resume data asked for and not answered yet.
        var pendingSaves = 0
        /// When the phase began waiting for resume data.
        var waitingSince: ContinuousClock.Instant?
        var lastProgressSave: ContinuousClock.Instant
        var lastResumeSave: ContinuousClock.Instant
        var limits: TorrentLimits
        /// Files on their way to another folder; the torrent stays in the
        /// session until they are there.
        var move: (folder: String, continuation: CheckedContinuation<Void, any Error>)?
    }

    private let store: any TorrentStateStore
    /// Where libtorrent runs; it also reads .torrent files.
    nonisolated let backend: any TorrentBackend
    private let timing: Timing
    private var settings: TorrentSettings
    /// Bytes per second that the app's own conditions allow, such as the
    /// slow speed of a schedule; nil for no limit.
    private var speedLimit: Int64?
    private var ipFilter = TorrentIPFilter.none
    private var session: (any TorrentSessionHandle)?
    private var ticker: Task<Void, Never>?
    private var idleSince: ContinuousClock.Instant?
    private var seedingHeld = false
    private var torrents: [Int64: Torrent] = [:]
    /// Magnet links waiting for their metadata, under ids below 0 that no
    /// row has.
    private var probes: [Int64: (continuation: CheckedContinuation<Data, any Error>, deadline: ContinuousClock.Instant)] = [:]
    private var nextProbeId: Int64 = -1

    public init(store: any TorrentStateStore, settings: TorrentSettings = TorrentSettings(), backend: any TorrentBackend) {
        self.init(store: store, settings: settings, backend: backend, timing: Timing())
    }

    init(store: any TorrentStateStore, settings: TorrentSettings, backend: any TorrentBackend, timing: Timing) {
        self.store = store
        self.backend = backend
        self.settings = settings
        self.timing = timing
        var continuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
    }

    // MARK: - Settings

    public func apply(_ settings: TorrentSettings) {
        self.settings = settings
        session?.apply(effectiveSettings)
    }

    /// The app's limit over everything it downloads; the lower of it and
    /// the torrent settings' own limit applies.
    public func setSpeedLimit(_ bytesPerSecond: Int64?) {
        guard bytesPerSecond != speedLimit else { return }
        speedLimit = bytesPerSecond
        session?.apply(effectiveSettings)
    }

    /// Addresses whose peers and trackers are refused, kept for every
    /// session from now on.
    public func setIPFilter(_ filter: TorrentIPFilter) {
        guard filter != ipFilter else { return }
        ipFilter = filter
        session?.setIPFilter(filter)
    }

    private var effectiveSettings: TorrentSettings {
        var effective = settings
        effective.downloadLimit = [settings.downloadLimit, speedLimit].compactMap { $0 }.min()
        return effective
    }

    // MARK: - Jobs

    public func start(_ job: DownloadJob) throws {
        let id = job.id
        let request = job.request
        guard torrents[id] == nil else { throw TorrentError.rejected("This torrent is already running") }
        let state = try store.torrentState(id: id)
        let magnet = request.url.lowercased().hasPrefix("magnet:") ? request.url : nil
        guard state?.metadata != nil || magnet != nil else {
            throw TorrentError.rejected("The torrent's metadata is missing")
        }
        try FileManager.default.createDirectory(atPath: request.outputDir, withIntermediateDirectories: true)
        let session = try openSession()
        // The request holds the latest file choices; they apply over the
        // resume data's.
        func add(resume: Data?) throws {
            try session.add(
                id: id, savePath: request.outputDir, torrent: state?.metadata, magnet: magnet, resume: resume,
                priorities: request.filePriorities, sequential: request.sequential ?? false
            )
        }
        do {
            try add(resume: state?.resumeData)
        } catch where state?.resumeData != nil {
            // Resume data that no longer loads: libtorrent checks the files instead.
            try store.saveResumeData(id: id, nil)
            try add(resume: nil)
        }
        let limits = state?.limits ?? TorrentLimits()
        session.setLimits(id: id, download: limits.downloadLimit, upload: limits.uploadLimit)
        let now = ContinuousClock.now
        torrents[id] = Torrent(
            request: request, phase: .downloading, lastProgressSave: now, lastResumeSave: now, limits: limits
        )
    }

    public func pause(id: Int64) {
        guard let session, torrents[id]?.phase == .downloading else { return }
        session.pause(id: id)
        waitForResumeData(id, phase: .pausing)
    }

    public func cancel(id: Int64, deleteData: Bool) {
        guard let torrent = torrents[id], torrent.phase != .seeding, torrent.phase != .stopping else { return }
        drop(id, deleteFiles: deleteData)
        if deleteData { try? store.saveResumeData(id: id, nil) }
        eventsContinuation.yield(.canceled(id: id))
    }

    public func snapshot(id: Int64) -> TransferSnapshot? {
        guard let torrent = torrents[id], torrent.phase != .seeding, torrent.phase != .stopping,
              let status = session?.status(id: id)
        else { return nil }
        return TransferSnapshot(
            progress: Self.progress(status), downloadedBytes: status.done,
            totalBytes: status.hasMetadata ? status.wanted : nil, connections: status.peers, canResume: true
        )
    }

    /// Where a torrent is, seeding ones included; nil when it isn't in the
    /// session.
    public func status(id: Int64) -> TorrentStatus? {
        guard torrents[id] != nil else { return nil }
        return session?.status(id: id)
    }

    /// The finished torrents sharing now, with their figures.
    public func seeding() -> [Int64: TorrentStatus] {
        guard let session else { return [:] }
        var found: [Int64: TorrentStatus] = [:]
        for (id, torrent) in torrents where torrent.phase == .seeding {
            found[id] = session.status(id: id)
        }
        return found
    }

    /// Bytes per second sent over every torrent, seeding ones included.
    public func uploadRate() -> Int {
        guard let session else { return 0 }
        return torrents.keys.compactMap { session.status(id: $0)?.uploadRate }.reduce(0, +)
    }

    /// The pieces a torrent in the session has, without the rest of its
    /// details: what the list's bars ask for many times a second.
    public func pieces(id: Int64) -> [Bool] {
        guard torrents[id] != nil, let session else { return [] }
        return session.pieces(id: id)
    }

    /// Everything known of a torrent in the session, seeding ones included.
    public func details(id: Int64) -> TorrentDetails? {
        guard torrents[id] != nil, let session, let status = session.status(id: id) else { return nil }
        return TorrentDetails(
            status: status, files: session.files(id: id), peers: session.peers(id: id),
            trackers: session.trackers(id: id), pieces: session.pieces(id: id)
        )
    }

    /// Every running and seeding torrent stores its resume data now.
    public func checkpointAll() {
        guard let session else { return }
        for (id, torrent) in torrents where torrent.phase == .downloading || torrent.phase == .seeding {
            requestResumeData(id, from: session)
        }
    }

    /// Removes what a stopped torrent left: an unfinished one's files and
    /// the state it kept. A finished one stops seeding and keeps its files.
    public func discard(id: Int64) {
        if let torrent = torrents[id], torrent.phase == .seeding || torrent.phase == .stopping {
            drop(id, deleteFiles: false)
        }
        guard let state = try? store.torrentState(id: id) else { return }
        if !state.completed, let metadata = state.metadata, let info = try? backend.parse(metadata),
           let folder = try? store.request(id: id)?.outputDir {
            Self.removeFiles(of: info, in: folder)
        }
        try? store.clearTorrentState(id: id)
    }

    // MARK: - Changes

    /// Files to download or skip from now on, for a torrent that is
    /// downloading. The caller keeps them in the row's request.
    public func setFilePriorities(id: Int64, _ priorities: [UInt8]) {
        guard let session, torrents[id]?.phase == .downloading else { return }
        torrents[id]?.request.filePriorities = priorities
        session.setFilePriorities(id: id, priorities)
    }

    public func setSequential(id: Int64, _ sequential: Bool) {
        guard let session, torrents[id] != nil else { return }
        torrents[id]?.request.sequential = sequential
        session.setSequential(id: id, sequential)
    }

    /// The torrent's own limits from now on, kept for later starts.
    public func setLimits(id: Int64, _ limits: TorrentLimits) throws {
        try store.setTorrentLimits(id: id, limits)
        guard torrents[id] != nil else { return }
        torrents[id]?.limits = limits
        session?.setLimits(id: id, download: limits.downloadLimit, upload: limits.uploadLimit)
    }

    /// Replaces the trackers of a torrent in the session; its resume data
    /// keeps them for later starts.
    public func setTrackers(id: Int64, _ trackers: [(url: String, tier: Int)]) {
        guard let session, let torrent = torrents[id] else { return }
        session.setTrackers(id: id, trackers.map { TorrentTrackerEntry(url: $0.url, tier: $0.tier) })
        if torrent.phase == .downloading || torrent.phase == .seeding { requestResumeData(id, from: session) }
    }

    /// Checks the files on disk again. A torrent outside the session
    /// forgets its resume data, so it checks them when it starts.
    public func recheck(id: Int64) {
        guard let torrent = torrents[id] else {
            try? store.saveResumeData(id: id, nil)
            return
        }
        guard torrent.phase == .downloading || torrent.phase == .seeding else { return }
        session?.forceRecheck(id: id)
    }

    /// Moves the files of a torrent in the session to `folder`, and the row
    /// with them. Throws when a file of the same name is already there.
    public func move(id: Int64, to folder: String) async throws {
        guard let session, let torrent = torrents[id] else { throw TorrentError.rejected("The torrent is not running") }
        guard torrent.move == nil else { throw TorrentError.rejected("The torrent's files are already moving") }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try await withCheckedThrowingContinuation { continuation in
            torrents[id]?.move = (folder, continuation)
            session.moveStorage(id: id, to: folder)
        }
    }

    /// Shares a finished torrent again, until its limits are reached.
    public func startSeeding(id: Int64) {
        guard torrents[id] == nil else { return }
        try? store.setSeeding(id: id, true)
        restoreSeeding()
    }

    // MARK: - Metadata

    /// A magnet link's metadata from its peers, as .torrent bytes. Nothing
    /// is downloaded but the metadata, and the torrent leaves the session
    /// once it has it. Throws `metadataTimedOut` after `timeout`, and
    /// `CancellationError` when the task is cancelled.
    public func fetchMetadata(magnet: String, timeout: Duration) async throws -> Data {
        let session = try openSession()
        let id = nextProbeId
        nextProbeId -= 1
        try session.add(
            id: id, savePath: FileManager.default.temporaryDirectory.path, torrent: nil, magnet: magnet, resume: nil,
            priorities: nil, metadataOnly: true
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                probes[id] = (continuation, .now + timeout)
            }
        } onCancel: {
            Task { await self.endProbe(id, with: .failure(CancellationError())) }
        }
    }

    private func endProbe(_ id: Int64, with result: Result<Data, any Error>) {
        guard let probe = probes.removeValue(forKey: id) else { return }
        session?.remove(id: id, deleteFiles: false)
        probe.continuation.resume(with: result)
    }

    // MARK: - Seeding

    /// Seeds again what was seeding when the app last quit. Called at
    /// launch and when a hold ends.
    public func restoreSeeding() {
        guard !seedingHeld, let ids = try? store.seedingTorrentIds(), !ids.isEmpty,
              let session = try? openSession()
        else { return }
        for id in ids where torrents[id] == nil {
            guard let state = try? store.torrentState(id: id), state.completed, let metadata = state.metadata,
                  let request = try? store.request(id: id),
                  let info = try? backend.parse(metadata),
                  FileManager.default.fileExists(atPath: Self.outputPath(of: info.files, name: info.name, in: request.outputDir))
            else {
                // Its files went, or the row: nothing left to share.
                try? store.setSeeding(id: id, false)
                continue
            }
            do {
                try session.add(
                    id: id, savePath: request.outputDir, torrent: metadata, magnet: nil, resume: state.resumeData,
                    priorities: nil
                )
            } catch {
                try? store.setSeeding(id: id, false)
                continue
            }
            session.setLimits(id: id, download: state.limits.downloadLimit, upload: state.limits.uploadLimit)
            let now = ContinuousClock.now
            torrents[id] = Torrent(
                request: request, phase: .seeding, lastProgressSave: now, lastResumeSave: now, limits: state.limits
            )
        }
    }

    /// Stops sharing a finished torrent for good.
    public func stopSeeding(id: Int64) {
        guard torrents[id]?.phase == .seeding else { return }
        try? store.setSeeding(id: id, false)
        waitForResumeData(id, phase: .stopping)
    }

    /// While the queue is held, seeding stops too and starts again after.
    public func setSeedingHeld(_ held: Bool) {
        guard held != seedingHeld else { return }
        seedingHeld = held
        if held {
            for (id, torrent) in torrents where torrent.phase == .seeding {
                waitForResumeData(id, phase: .stopping)
            }
        } else {
            restoreSeeding()
        }
    }

    public func isSeeding(id: Int64) -> Bool {
        torrents[id]?.phase == .seeding
    }

    /// Stores the resume data of everything still in the session, waiting
    /// up to `timeout`. Seeding torrents seed again at the next launch. The
    /// session itself isn't closed: libtorrent may wait on trackers, and the
    /// process ends anyway.
    public func shutdown(timeout: Duration) async {
        seedingHeld = true
        for (id, torrent) in torrents where torrent.phase == .seeding {
            waitForResumeData(id, phase: .stopping)
        }
        let deadline = ContinuousClock.now + timeout
        while torrents.values.contains(where: { $0.waitingSince != nil }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        ticker?.cancel()
    }

    /// For tests: a peer to connect to without trackers or DHT.
    func connectPeer(id: Int64, host: String, port: Int) {
        session?.connectPeer(id: id, host: host, port: port)
    }

    var hasSession: Bool {
        session != nil
    }

    // MARK: - Session

    private func openSession() throws -> any TorrentSessionHandle {
        if let session { return session }
        let session = try backend.openSession(effectiveSettings)
        if ipFilter != .none { session.setIPFilter(ipFilter) }
        self.session = session
        idleSince = nil
        if ticker == nil {
            let interval = timing.tick
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard let self, await self.tick() else { return }
                }
            }
        }
        return session
    }

    /// One round of alerts and status; false once the session closed.
    private func tick() -> Bool {
        guard let session else {
            ticker = nil
            return false
        }
        for alert in session.popAlerts() {
            handle(alert, in: session)
        }
        let now = ContinuousClock.now
        for (id, probe) in probes where now >= probe.deadline {
            endProbe(id, with: .failure(TorrentError.metadataTimedOut))
        }
        for (id, torrent) in torrents {
            if let since = torrent.waitingSince, now - since > timing.resumeTimeout {
                // No answer in time: go on without fresh resume data.
                torrents[id]?.pendingSaves = 0
                resumeDataSettled(id, in: session)
                continue
            }
            guard let status = session.status(id: id) else { continue }
            switch torrent.phase {
            case .downloading:
                eventsContinuation.yield(.progress(id: id, progress: Self.progress(status)))
                if now - torrent.lastProgressSave >= timing.progressSave {
                    saveProgress(id, status)
                    torrents[id]?.lastProgressSave = now
                }
            case .seeding:
                if status.state == .downloading || status.state == .metadata {
                    // Its files changed on disk since it finished: seeding
                    // would download them again.
                    try? store.setSeeding(id: id, false)
                    waitForResumeData(id, phase: .stopping)
                    continue
                }
                if seedingDone(torrent, status) { stopSeeding(id: id) }
            default:
                break
            }
            if torrent.phase == .downloading || torrent.phase == .seeding,
               now - torrent.lastResumeSave >= timing.resumeSave {
                requestResumeData(id, from: session)
                torrents[id]?.lastResumeSave = now
            }
        }
        return closeIfIdle(now)
    }

    /// Closes the session after it held nothing for a while. libtorrent's
    /// close waits on trackers, so it happens off the actor.
    private func closeIfIdle(_ now: ContinuousClock.Instant) -> Bool {
        guard torrents.isEmpty, probes.isEmpty else {
            idleSince = nil
            return true
        }
        let since = idleSince ?? now
        idleSince = since
        guard now - since >= timing.idleClose, let closing = session else { return true }
        session = nil
        ticker = nil
        idleSince = nil
        Task.detached { withExtendedLifetime(closing) {} }
        return false
    }

    private func handle(_ alert: TorrentAlert, in session: any TorrentSessionHandle) {
        switch alert {
        case .metadata(let id) where probes[id] != nil:
            if let data = session.torrentFile(id: id) {
                endProbe(id, with: .success(data))
            } else {
                endProbe(id, with: .failure(TorrentError.rejected("The torrent's metadata could not be read")))
            }
        case .error(let id, let message) where probes[id] != nil:
            endProbe(id, with: .failure(TorrentError.rejected(message)))
        case .metadata(let id):
            guard torrents[id] != nil, let data = session.torrentFile(id: id),
                  let info = try? backend.parse(data)
            else { return }
            try? store.saveTorrentMetadata(id: id, data, infoHash: info.infoHash, name: info.name)
        case .finished(let id):
            // Also arrives when a finished torrent is added to seed.
            guard torrents[id]?.phase == .downloading else { return }
            if let status = session.status(id: id) { saveProgress(id, status) }
            waitForResumeData(id, phase: .finishing)
            eventsContinuation.yield(.finishing(id: id))
        case .error(let id, let message):
            guard let torrent = torrents[id] else { return }
            drop(id, deleteFiles: false)
            switch torrent.phase {
            case .seeding, .stopping:
                try? store.setSeeding(id: id, false)
                try? store.appendLog(id: id, .failed, detail: message, at: Date())
            case .downloading, .pausing, .finishing:
                eventsContinuation.yield(.failed(id: id, message: message))
            }
        case .resumeData(let id, let data):
            guard torrents[id] != nil else { return }
            try? store.saveResumeData(id: id, data)
            resumeDataArrived(id, in: session)
        case .resumeFailed(let id, _):
            // A magnet without metadata yet has nothing to save.
            resumeDataArrived(id, in: session)
        case .storageMoved(let id):
            guard let move = torrents[id]?.move else { return }
            torrents[id]?.move = nil
            torrents[id]?.request.outputDir = move.folder
            try? store.relocate(id: id, outputDir: move.folder)
            move.continuation.resume()
            moveEnded(id)
        case .storageMoveFailed(let id, let message):
            guard let move = torrents[id]?.move else { return }
            torrents[id]?.move = nil
            move.continuation.resume(throwing: TorrentError.rejected(message))
            moveEnded(id)
        case .listenFailed:
            break
        case .sessionLost:
            loseSession()
        }
    }

    /// The torrent service stopped, and every torrent of the session with it.
    /// Downloading ones fail and continue from their last resume data when
    /// started again; seeding ones keep their flag and seed again at the
    /// next launch, so a peer that brings the service down can't do it again
    /// at once. The next torrent opens a new session.
    private func loseSession() {
        session = nil
        let message = "The torrent engine stopped unexpectedly"
        let lostProbes = probes
        probes = [:]
        for probe in lostProbes.values {
            probe.continuation.resume(throwing: TorrentError.rejected(message))
        }
        let lost = torrents
        torrents = [:]
        for (id, torrent) in lost {
            torrent.move?.continuation.resume(throwing: TorrentError.rejected(message))
            switch torrent.phase {
            case .downloading, .finishing:
                eventsContinuation.yield(.failed(id: id, message: message))
            case .pausing:
                eventsContinuation.yield(.paused(id: id))
            case .seeding, .stopping:
                try? store.appendLog(id: id, .failed, detail: message, at: Date())
            }
        }
    }

    /// A pause, finish or stop that waited for the move goes on now, with
    /// resume data that names the new folder.
    private func moveEnded(_ id: Int64) {
        guard let torrent = torrents[id], torrent.waitingSince == nil else { return }
        switch torrent.phase {
        case .pausing, .finishing, .stopping: waitForResumeData(id, phase: torrent.phase)
        case .downloading, .seeding: break
        }
    }

    /// The torrent leaves the session; a move still under way ends with an
    /// error, as libtorrent won't report it any more.
    private func drop(_ id: Int64, deleteFiles: Bool) {
        session?.remove(id: id, deleteFiles: deleteFiles)
        torrents.removeValue(forKey: id)?.move?.continuation.resume(
            throwing: TorrentError.rejected("The torrent stopped before its files were moved")
        )
    }

    private func requestResumeData(_ id: Int64, from session: any TorrentSessionHandle) {
        torrents[id]?.pendingSaves += 1
        session.saveResume(id: id)
    }

    private func waitForResumeData(_ id: Int64, phase: Phase) {
        guard let session, torrents[id] != nil else { return }
        torrents[id]?.phase = phase
        torrents[id]?.waitingSince = .now
        requestResumeData(id, from: session)
    }

    private func resumeDataArrived(_ id: Int64, in session: any TorrentSessionHandle) {
        guard let torrent = torrents[id] else { return }
        torrents[id]?.pendingSaves = max(0, torrent.pendingSaves - 1)
        // An earlier save may answer first; the last one is the newest.
        guard torrent.pendingSaves <= 1 else { return }
        resumeDataSettled(id, in: session)
    }

    /// The phase that waited for resume data moves on.
    private func resumeDataSettled(_ id: Int64, in session: any TorrentSessionHandle) {
        guard let torrent = torrents[id], torrent.waitingSince != nil else { return }
        torrents[id]?.waitingSince = nil
        // Moving files: it goes on once they are in the new folder.
        guard torrent.move == nil else { return }
        switch torrent.phase {
        case .pausing:
            drop(id, deleteFiles: false)
            eventsContinuation.yield(.paused(id: id))
        case .finishing:
            complete(id, torrent, in: session)
        case .stopping:
            drop(id, deleteFiles: false)
        case .downloading, .seeding:
            break
        }
    }

    private func complete(_ id: Int64, _ torrent: Torrent, in session: any TorrentSessionHandle) {
        let files = session.files(id: id).filter { !$0.isPad }
        let folder = torrent.request.outputDir
        if let source = URL(string: torrent.request.url) {
            let referrer = torrent.request.referrer.flatMap(URL.init(string:))
            for file in files where file.priority > 0 {
                FinishedFile.markDownloaded(
                    URL(fileURLWithPath: folder).appendingPathComponent(file.path), from: source, referrer: referrer
                )
            }
        }
        let output = Self.outputPath(of: files, name: session.status(id: id)?.name ?? "", in: folder)
        // While held it waits for the hold to end, like one restored at launch.
        let seeds = shouldSeed(torrent)
        if seeds && !seedingHeld {
            torrents[id]?.phase = .seeding
        } else {
            drop(id, deleteFiles: false)
        }
        try? store.setSeeding(id: id, seeds)
        eventsContinuation.yield(.completed(id: id, outputPath: output))
    }

    private func saveProgress(_ id: Int64, _ status: TorrentStatus) {
        try? store.setProgress(id: id, written: status.done, total: status.hasMetadata ? status.wanted : nil)
    }

    private func limits(_ torrent: Torrent) -> (ratio: Double?, minutes: Int?) {
        (torrent.limits.ratioLimit ?? settings.ratioLimit, torrent.limits.seedingMinutes ?? settings.seedingMinutes)
    }

    /// A limit of 0 means not to seed at all.
    private func shouldSeed(_ torrent: Torrent) -> Bool {
        let limits = limits(torrent)
        return limits.ratio != 0 && limits.minutes != 0
    }

    private func seedingDone(_ torrent: Torrent, _ status: TorrentStatus) -> Bool {
        let limits = limits(torrent)
        return Self.limitReached(ratio: limits.ratio, minutes: limits.minutes, status: status)
    }

    /// Uploaded `ratio` times the wanted bytes, or seeded `minutes`. A nil
    /// or negative limit never ends it.
    static func limitReached(ratio: Double?, minutes: Int?, status: TorrentStatus) -> Bool {
        if let ratio, ratio >= 0, status.wanted > 0, Double(status.allTimeUpload) >= ratio * Double(status.wanted) {
            return true
        }
        if let minutes, minutes >= 0, status.seedingSeconds >= Int64(minutes) * 60 {
            return true
        }
        return false
    }

    // MARK: - Helpers

    static func progress(_ status: TorrentStatus) -> DownloadProgress {
        .transfer(
            written: status.done, total: status.hasMetadata ? status.wanted : nil,
            bytesPerSecond: Double(status.downloadRate)
        )
    }

    /// The file itself for a torrent of one file, else its top folder.
    static func outputPath(of files: [TorrentFile], name: String, in folder: String) -> String {
        let shown = files.filter { !$0.isPad }
        let base = URL(fileURLWithPath: folder)
        if shown.count == 1 { return base.appendingPathComponent(shown[0].path).path }
        let top = shown.first?.path.split(separator: "/").first.map(String.init) ?? name
        return base.appendingPathComponent(top).path
    }

    /// Deletes the files a torrent wrote in `folder`, its part file, and the
    /// folders it made that are empty now. Only paths inside `folder`.
    static func removeFiles(of info: TorrentInfo, in folder: String) {
        for name in ownNames(info, in: folder) {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: folder).appendingPathComponent(name))
        }
        removeEmptyFolders(of: info, in: folder)
    }

    /// Moves the files a torrent wrote, and its part file, from one folder
    /// to another, and removes the folders it leaves empty. Nothing moves
    /// when a file of the same name is already in `target`.
    static func moveFiles(of info: TorrentInfo, from source: String, to target: String) throws {
        let from = URL(fileURLWithPath: source), to = URL(fileURLWithPath: target)
        let names = ownNames(info, in: source).filter {
            FileManager.default.fileExists(atPath: from.appendingPathComponent($0).path)
        }
        if let clash = names.first(where: { FileManager.default.fileExists(atPath: to.appendingPathComponent($0).path) }) {
            throw TorrentError.rejected("\(clash) is already in the new folder")
        }
        var moved: [String] = []
        do {
            for name in names {
                let destination = to.appendingPathComponent(name)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: from.appendingPathComponent(name), to: destination)
                moved.append(name)
            }
        } catch {
            for name in moved.reversed() {
                try? FileManager.default.moveItem(at: to.appendingPathComponent(name), to: from.appendingPathComponent(name))
            }
            removeEmptyFolders(of: info, in: target)
            throw error
        }
        removeEmptyFolders(of: info, in: source)
    }

    /// The paths inside `folder` that a torrent writes: its files, under
    /// their own names or as unfinished ones, and its part file, without
    /// any that would lead out of `folder`.
    private static func ownNames(_ info: TorrentInfo, in folder: String) -> [String] {
        let base = URL(fileURLWithPath: folder).standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        let files = info.files.filter { !$0.isPad }.map(\.path)
        let names = files + files.map { $0 + TorrentSettings.partialSuffix } + ["." + info.infoHash + ".parts"]
        return names.filter { base.appendingPathComponent($0).standardizedFileURL.path.hasPrefix(prefix) }
    }

    /// The folders a torrent's files are in, inside `folder`, that hold
    /// nothing now.
    private static func removeEmptyFolders(of info: TorrentInfo, in folder: String) {
        let base = URL(fileURLWithPath: folder).standardizedFileURL
        let prefix = base.path.hasSuffix("/") ? base.path : base.path + "/"
        var folders: Set<String> = []
        for name in ownNames(info, in: folder) {
            var parent = base.appendingPathComponent(name).standardizedFileURL.deletingLastPathComponent()
            while parent.path.hasPrefix(prefix) {
                folders.insert(parent.path)
                parent = parent.deletingLastPathComponent()
            }
        }
        // Deepest first; rmdir leaves a folder that still holds anything.
        for path in folders.sorted(by: { $0.count > $1.count }) {
            rmdir(path)
        }
    }

    /// A file still downloading can open in a player once its last piece
    /// and the first tenth of it, at least one piece, are in.
    public static func canPreview(_ file: TorrentFile, pieces: [Bool]) -> Bool {
        guard !file.isPad, file.priority > 0, file.size > 0 else { return false }
        if file.done >= file.size { return true }
        guard file.firstPiece >= 0, file.firstPiece <= file.lastPiece, file.lastPiece < pieces.count else { return false }
        let head = max(1, Int((Double(file.lastPiece - file.firstPiece + 1) * 0.1).rounded(.up)))
        return pieces[file.lastPiece] && pieces[file.firstPiece ..< file.firstPiece + head].allSatisfy { $0 }
    }
}
