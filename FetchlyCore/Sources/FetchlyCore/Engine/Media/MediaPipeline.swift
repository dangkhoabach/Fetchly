import Foundation
import os

/// Media downloads. yt-dlp resolves the page first; when every format it
/// picked is a plain HTTP(S) file, the HTTP engine fetches them with several
/// connections under the names yt-dlp expects, and yt-dlp then only merges
/// and post-processes from the info it resolved (`--load-info-json`).
/// Everything else, and anything that goes wrong on that way before the
/// end, runs as one yt-dlp process as before. The way taken is kept in the
/// work folder, so a resume after a pause or a quit goes on the same way.
public actor MediaPipeline: DownloadEngine {
    public nonisolated let kind = DownloadKind.media
    public nonisolated let events: AsyncStream<EngineEvent>
    private let eventsContinuation: AsyncStream<EngineEvent>.Continuation

    static let planFile = "fetchly-media.json"
    static let infoFile = "fetchly-info.json"
    /// Present when yt-dlp downloads the job itself; holds the reason.
    static let ytdlpMarker = "fetchly-ytdlp.txt"

    private let ytdlpURL: URL
    private let ffmpegURL: URL?
    private let ytdlp: YtdlpEngine
    private let http: HTTPEngine
    private let resolveTimeout: Duration
    private let log = Logger(subsystem: "com.dangkhoabach.dkb-downloader", category: "media")

    private enum Stage {
        case resolving
        case parts
        /// A link expired; a fresh one is being resolved.
        case refreshing
        case finishing
        /// yt-dlp downloads the job itself.
        case ytdlp
    }

    private enum Stop: Equatable {
        case pause
        case cancel
    }

    /// What to do once every part has stopped after one failed.
    private enum Next {
        case refresh
        case fallBack(String)
    }

    private struct Run {
        let job: DownloadJob
        var stage: Stage
        var plan: MediaPlan?
        var resolve: Task<Void, Never>?
        /// Parts the HTTP engine is fetching now.
        var active: Set<Int> = []
        var progress: [Int: HTTPTransfer.Progress] = [:]
        /// Sizes of the parts already complete.
        var done: [Int: Int64] = [:]
        var stop: Stop?
        var next: Next?
        var refreshed = false
    }

    private var runs: [Int64: Run] = [:]
    /// Writes a line in the row's log.
    private let note: @Sendable (Int64, ActivityEntry.Kind, String?) -> Void

    public init(
        ytdlpURL: URL, ffmpegURL: URL?, http: HTTPEngine, resolveTimeout: Duration = .seconds(180),
        note: @escaping @Sendable (Int64, ActivityEntry.Kind, String?) -> Void = { _, _, _ in }
    ) {
        self.note = note
        self.ytdlpURL = ytdlpURL
        self.ffmpegURL = ffmpegURL
        self.http = http
        self.resolveTimeout = resolveTimeout
        let ytdlp = YtdlpEngine(ytdlpURL: ytdlpURL, ffmpegURL: ffmpegURL)
        self.ytdlp = ytdlp
        var continuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
        Task { [weak self] in
            for await event in ytdlp.events {
                await self?.ytdlpEvent(event)
            }
        }
    }

    // MARK: - Control

    public func start(_ job: DownloadJob) async throws {
        // Every way needs yt-dlp; without it the job fails here, not later.
        guard FileManager.default.isExecutableFile(atPath: ytdlpURL.path) else {
            throw YtdlpError.processFailed("yt-dlp isn't available at \(ytdlpURL.path)")
        }
        try FileManager.default.createDirectory(at: job.workDir, withIntermediateDirectories: true)
        if Self.usesCookies(job.request) {
            // Formats behind cookies stay with yt-dlp anyway; resolving would
            // only read the browser's cookies, and ask for its Keychain, twice.
            try? Data("cookies".utf8).write(to: Self.file(Self.ytdlpMarker, of: job))
        }
        if FileManager.default.fileExists(atPath: Self.file(Self.ytdlpMarker, of: job).path) {
            runs[job.id] = Run(job: job, stage: .ytdlp)
            try await startYtdlp(job.id, finishing: nil)
        } else if let plan = Self.loadPlan(of: job),
                  FileManager.default.fileExists(atPath: Self.file(Self.infoFile, of: job).path) {
            runs[job.id] = Run(job: job, stage: .parts, plan: plan)
            await startParts(job.id)
        } else {
            runs[job.id] = Run(job: job, stage: .resolving)
            runs[job.id]?.resolve = Task { await self.resolve(job) }
        }
    }

    public func pause(id: Int64) async {
        await stop(id, .pause)
    }

    public func cancel(id: Int64, deleteData: Bool) async {
        await stop(id, .cancel)
    }

    public func snapshot(id: Int64) async -> TransferSnapshot? {
        guard let run = runs[id] else { return nil }
        switch run.stage {
        case .parts:
            var connections = 0
            for index in run.active {
                connections += await http.snapshot(id: id, part: index)?.connections ?? 0
            }
            let total = aggregate(run)
            return TransferSnapshot(
                progress: .transfer(written: total.written, total: total.total, bytesPerSecond: total.speed),
                downloadedBytes: total.written, totalBytes: total.total, connections: connections, canResume: true
            )
        case .finishing, .ytdlp:
            return await ytdlp.snapshot(id: id) ?? TransferSnapshot(connections: 0)
        case .resolving, .refreshing:
            return TransferSnapshot(connections: 0)
        }
    }

    private func stop(_ id: Int64, _ stop: Stop) async {
        guard var run = runs[id], run.stop != stop, run.stop != .cancel else { return }
        run.stop = stop
        runs[id] = run
        switch run.stage {
        case .resolving, .refreshing:
            run.resolve?.cancel()
        case .parts:
            if run.active.isEmpty {
                await settle(id)
            } else if stop == .pause {
                await http.pause(id: id)
            } else {
                await http.cancel(id: id, deleteData: true)
            }
        case .finishing, .ytdlp:
            if stop == .pause {
                await ytdlp.pause(id: id)
            } else {
                await ytdlp.cancel(id: id, deleteData: true)
            }
        }
    }

    // MARK: - Resolving

    private func resolve(_ job: DownloadJob) async {
        let args = Self.resolveArguments(request: job.request, workDir: job.workDir, ffmpegURL: ffmpegURL)
        let outcome: Result<Data, any Error>
        do {
            outcome = .success(Data(try await YtdlpClient.run(ytdlpURL, args, timeout: resolveTimeout).stdout.utf8))
        } catch {
            outcome = .failure(error)
        }
        await resolved(job.id, outcome)
    }

    private func resolved(_ id: Int64, _ outcome: Result<Data, any Error>) async {
        guard var run = runs[id], run.stage == .resolving || run.stage == .refreshing else { return }
        run.resolve = nil
        runs[id] = run
        if let stop = run.stop {
            await finishStop(id, stop)
            return
        }
        let info: [String: Any]
        switch outcome {
        case .failure(let error):
            await fallBack(id, "resolving failed: \(HTTPTransfer.message(for: error))")
            return
        case .success(let data):
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                await fallBack(id, "yt-dlp's resolved info didn't read as JSON")
                return
            }
            info = object
        }
        switch MediaRoute.decide(info: info) {
        case .ytdlp(let reason):
            await fallBack(id, reason)
        case .http(var plan):
            if run.stage == .refreshing, let old = run.plan {
                // The files on disk keep their names; only the links change.
                guard plan.formatId == old.formatId, plan.parts.count == old.parts.count,
                      zip(plan.parts, old.parts).allSatisfy({ new, old in
                          new.formatId == old.formatId
                              && (new.expectedSize == nil || old.expectedSize == nil || new.expectedSize == old.expectedSize)
                      })
                else {
                    await fallBack(id, "the formats changed when the link was renewed")
                    return
                }
                for index in plan.parts.indices { plan.parts[index].path = old.parts[index].path }
                log.notice("download \(id): renewed the links of \(plan.formatId, privacy: .public)")
            }
            guard (try? Self.save(plan: plan, info: outcome.successData, of: run.job)) != nil else {
                await fallBack(id, "couldn't write to the work folder")
                return
            }
            run.plan = plan
            run.stage = .parts
            runs[id] = run
            await startParts(id)
        }
    }

    // MARK: - Parts

    private func startParts(_ id: Int64) async {
        guard var run = runs[id], let plan = run.plan else { return }
        for (index, part) in plan.parts.enumerated() {
            if let size = Self.size(of: part.path) { run.done[index] = size }
        }
        let missing = plan.parts.indices.filter { run.done[$0] == nil }
        guard !missing.isEmpty else {
            runs[id] = run
            await beginFinishing(id)
            return
        }
        run.stage = .parts
        run.active = Set(missing)
        runs[id] = run
        await http.setRate(MediaRoute.parseRate(run.job.request.rateLimit), for: id)
        for index in missing {
            // A stop may have come in while an earlier part was starting.
            if runs[id]?.stop != nil {
                runs[id]?.active.remove(index)
                continue
            }
            let part = plan.parts[index]
            let target = HTTPTransfer.Target(
                url: part.url, headers: part.headers, destination: .exact(URL(fileURLWithPath: part.path)),
                part: index, ownsRow: false
            )
            do {
                try await http.startPart(
                    id: id, target: target, maxRequestBytes: part.chunkSize,
                    onProgress: { [weak self] progress in Task { await self?.partProgress(id, index, progress) } },
                    onFinish: { [weak self] outcome in Task { await self?.partFinished(id, index, outcome) } }
                )
            } catch {
                runs[id]?.active.remove(index)
                if runs[id]?.next == nil {
                    runs[id]?.next = .fallBack("format \(part.formatId) couldn't start: \(HTTPTransfer.message(for: error))")
                }
            }
        }
        if let run = runs[id], run.active.isEmpty {
            await settle(id)
        }
    }

    private func partProgress(_ id: Int64, _ index: Int, _ progress: HTTPTransfer.Progress) {
        guard var run = runs[id], run.stage == .parts, run.active.contains(index) else { return }
        run.progress[index] = progress
        runs[id] = run
        let total = aggregate(run)
        eventsContinuation.yield(.progress(id: id, progress: .transfer(
            written: total.written, total: total.total, bytesPerSecond: total.speed
        )))
    }

    /// All parts as one: bytes over every format, the sum of their speeds.
    private func aggregate(_ run: Run) -> (written: Int64, total: Int64?, speed: Double) {
        var written: Int64 = 0
        var total: Int64 = 0
        var known = true
        var speed = 0.0
        for (index, part) in (run.plan?.parts ?? []).enumerated() {
            if let size = run.done[index] {
                written += size
                total += size
            } else {
                let progress = run.progress[index]
                written += progress?.written ?? 0
                speed += progress?.bytesPerSecond ?? 0
                if let size = progress?.total ?? part.expectedSize { total += size } else { known = false }
            }
        }
        return (written, known ? total : nil, speed)
    }

    private func partFinished(_ id: Int64, _ index: Int, _ outcome: HTTPTransfer.Outcome) async {
        guard var run = runs[id], run.stage == .parts, run.active.remove(index) != nil else { return }
        var stopOthers = false
        switch outcome {
        case .completed(let path):
            run.done[index] = Self.size(of: path) ?? 0
        case .paused, .canceled:
            break
        case .failed(let message, let status):
            if run.stop == nil, run.next == nil {
                let format = run.plan?.parts[index].formatId ?? "?"
                if status == 403 || status == 410, !run.refreshed {
                    run.next = .refresh
                } else {
                    run.next = .fallBack("format \(format): \(message)")
                }
                stopOthers = !run.active.isEmpty
            }
        }
        runs[id] = run
        // The others stop too, keeping what they have: a renewed link goes
        // on from there, and yt-dlp starts clean anyway.
        if stopOthers { await http.pause(id: id) }
        if let run = runs[id], run.stage == .parts, run.active.isEmpty {
            await settle(id)
        }
    }

    /// Every part has stopped: do what was asked, or what a failure needs,
    /// or finish when every part is complete.
    private func settle(_ id: Int64) async {
        guard var run = runs[id] else { return }
        if let stop = run.stop {
            await finishStop(id, stop)
            return
        }
        switch run.next {
        case .refresh:
            run.next = nil
            run.refreshed = true
            run.stage = .refreshing
            note(id, .linkRenewed, nil)
            run.progress = [:]
            runs[id] = run
            let job = run.job
            runs[id]?.resolve = Task { await self.resolve(job) }
        case .fallBack(let reason):
            await fallBack(id, reason)
        case nil:
            if let plan = run.plan, run.done.count == plan.parts.count {
                await beginFinishing(id)
            } else {
                await fallBack(id, "a format stopped before it was complete")
            }
        }
    }

    // MARK: - Finishing and yt-dlp

    private func beginFinishing(_ id: Int64) async {
        guard var run = runs[id], let plan = run.plan else { return }
        run.stage = .finishing
        runs[id] = run
        eventsContinuation.yield(.finishing(id: id))
        do {
            try await startYtdlp(id, finishing: .init(infoJSON: Self.file(Self.infoFile, of: run.job), formatId: plan.formatId))
        } catch {
            await fallBack(id, "finishing couldn't start: \(HTTPTransfer.message(for: error))")
        }
    }

    /// Hands the job to yt-dlp from the start, in a clean work folder.
    private func fallBack(_ id: Int64, _ reason: String) async {
        guard var run = runs[id] else { return }
        if run.stage == .ytdlp { return }
        log.notice("download \(id): yt-dlp downloads it itself: \(reason, privacy: .public)")
        note(id, .fellBack, reason)
        run.stage = .ytdlp
        run.plan = nil
        run.active = []
        runs[id] = run
        await http.discard(id: id)
        let dir = run.job.workDir
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? Data(reason.utf8).write(to: Self.file(Self.ytdlpMarker, of: run.job))
        do {
            try await startYtdlp(id, finishing: nil)
        } catch {
            runs[id] = nil
            eventsContinuation.yield(.failed(id: id, message: HTTPTransfer.message(for: error)))
        }
    }

    /// Starts yt-dlp, then passes on a stop that came in meanwhile.
    private func startYtdlp(_ id: Int64, finishing: YtdlpEngine.Finishing?) async throws {
        guard let job = runs[id]?.job else { return }
        try await ytdlp.start(job, finishing: finishing)
        switch runs[id]?.stop {
        case .pause: await ytdlp.pause(id: id)
        case .cancel: await ytdlp.cancel(id: id, deleteData: true)
        case nil: break
        }
    }

    private func ytdlpEvent(_ event: EngineEvent) async {
        guard let id = event.id, let run = runs[id], run.stage == .ytdlp || run.stage == .finishing else { return }
        switch event {
        case .progress:
            // While finishing, yt-dlp only reports side files (subtitles,
            // thumbnails); the download itself is already at 100%.
            if run.stage == .ytdlp { eventsContinuation.yield(event) }
        case .finishing:
            break
        case .completed, .paused:
            runs[id] = nil
            if case .completed = event { await http.discard(id: id) }
            eventsContinuation.yield(event)
        case .canceled:
            runs[id] = nil
            await http.discard(id: id)
            eventsContinuation.yield(event)
        case .failed(_, let message):
            if run.stage == .finishing, run.stop == nil {
                await fallBack(id, "finishing failed: \(message)")
            } else {
                runs[id] = nil
                eventsContinuation.yield(event)
            }
        }
    }

    private func finishStop(_ id: Int64, _ stop: Stop) async {
        guard let run = runs.removeValue(forKey: id) else { return }
        switch stop {
        case .pause:
            eventsContinuation.yield(.paused(id: id))
        case .cancel:
            await http.discard(id: id)
            try? FileManager.default.removeItem(at: run.job.workDir)
            eventsContinuation.yield(.canceled(id: id))
        }
    }

    // MARK: - Helpers

    /// The download's own arguments, asking yt-dlp to resolve and print the
    /// info instead of downloading: the same selector, output template and
    /// cookies give the same formats and file names.
    static func resolveArguments(request: StartDownloadRequest, workDir: URL, ffmpegURL: URL?) -> [String] {
        let full = YtdlpEngine.buildArguments(request: request, tempDir: workDir, ffmpegURL: ffmpegURL)
        var args: [String] = []
        var index = 0
        while index < full.count {
            switch full[index] {
            case "--progress-template", "--print":
                index += 2
                continue
            case "--progress", "--newline":
                break
            case "--":
                args.append("-J")
                args.append(contentsOf: full[index...])
                return args
            default:
                args.append(full[index])
            }
            index += 1
        }
        return args
    }

    static func usesCookies(_ request: StartDownloadRequest) -> Bool {
        request.cookiesBrowser?.isEmpty == false || request.cookiesFile?.isEmpty == false
    }

    static func file(_ name: String, of job: DownloadJob) -> URL {
        job.workDir.appendingPathComponent(name)
    }

    private static func loadPlan(of job: DownloadJob) -> MediaPlan? {
        guard let data = try? Data(contentsOf: file(planFile, of: job)) else { return nil }
        return try? JSONDecoder().decode(MediaPlan.self, from: data)
    }

    private static func save(plan: MediaPlan, info: Data?, of job: DownloadJob) throws {
        if let info { try info.write(to: file(infoFile, of: job), options: .atomic) }
        try JSONEncoder().encode(plan).write(to: file(planFile, of: job), options: .atomic)
    }

    private static func size(of path: String) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
    }
}

private extension Result where Success == Data {
    var successData: Data? {
        if case .success(let data) = self { data } else { nil }
    }
}

extension EngineEvent {
    var id: Int64? {
        switch self {
        case .progress(let id, _), .completed(let id, _), .failed(let id, _), .finishing(let id), .paused(let id),
             .canceled(let id):
            id
        }
    }
}
