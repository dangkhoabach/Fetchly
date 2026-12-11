import Foundation

/// Runs a media download as one yt-dlp process: builds the argument list for
/// every option combination, reads its progress, and moves the finished file
/// out of the job's work folder into the user's chosen output folder.
///
/// Pausing ends the process and keeps the work folder; starting the same job
/// again runs the same command there, and yt-dlp continues its `.part` files
/// and HLS/DASH fragments instead of fetching them again. Nothing here needs
/// AppKit, so it is tested without a UI, with the sidecar paths injected.
public actor YtdlpEngine: DownloadEngine {
    public nonisolated let kind = DownloadKind.media
    public nonisolated let events: AsyncStream<EngineEvent>
    private let eventsContinuation: AsyncStream<EngineEvent>.Continuation

    private let ytdlpURL: URL
    private let ffmpegURL: URL?
    private var runners: [Int64: ProcessRunner] = [:]
    private var lastProgress: [Int64: DownloadProgress] = [:]

    /// Why a process was ended on purpose. Its exit then reports what was
    /// asked for, never a failure: a killed process exits non-zero too.
    private enum StopReason {
        case pause
        case cancel(deleteData: Bool)
    }

    private var stopping: [Int64: StopReason] = [:]

    public init(ytdlpURL: URL, ffmpegURL: URL?) {
        self.ytdlpURL = ytdlpURL
        self.ffmpegURL = ffmpegURL
        var continuation: AsyncStream<EngineEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.eventsContinuation = continuation
    }

    /// Finishing a download whose formats are already in the work folder:
    /// yt-dlp reads the info it resolved earlier instead of the page, finds
    /// the files under the names it expects, and only merges and
    /// post-processes.
    struct Finishing: Sendable, Equatable {
        var infoJSON: URL
        /// Exactly the formats resolved, such as "398+251".
        var formatId: String
    }

    public func start(_ job: DownloadJob) throws {
        try start(job, finishing: nil)
    }

    func start(_ job: DownloadJob, finishing: Finishing?) throws {
        try FileManager.default.createDirectory(at: job.workDir, withIntermediateDirectories: true)
        let args = Self.buildArguments(request: job.request, tempDir: job.workDir, ffmpegURL: ffmpegURL, finishing: finishing)
        let runner = try ProcessRunner(executableURL: ytdlpURL, arguments: args)
        runners[job.id] = runner
        Task { await self.observe(runner: runner, job: job) }
    }

    public func pause(id: Int64) {
        guard let runner = runners[id] else { return }
        stopping[id] = .pause
        runner.terminate()
    }

    public func cancel(id: Int64, deleteData: Bool) {
        guard let runner = runners[id] else { return }
        stopping[id] = .cancel(deleteData: deleteData)
        runner.terminate()
    }

    public func snapshot(id: Int64) -> TransferSnapshot? {
        guard runners[id] != nil else { return nil }
        return TransferSnapshot(progress: lastProgress[id], connections: 1)
    }

    private func observe(runner: ProcessRunner, job: DownloadJob) async {
        var finalPath: String?
        var lastErrorLine: String?
        var exitCode: Int32 = 0

        for await event in runner.events {
            switch event {
            case .stdoutLine(let line):
                if let progress = parseDownloadProgressLine(line) {
                    lastProgress[job.id] = progress
                    eventsContinuation.yield(.progress(id: job.id, progress: progress))
                } else if !line.isEmpty {
                    // With --quiet --no-warnings, the only other stdout line
                    // is the --print after_move:filepath output.
                    finalPath = line
                }
            case .stderrLine(let line):
                if !line.isEmpty { lastErrorLine = line }
            case .terminated(let code):
                exitCode = code
            }
        }

        finish(job: job, exitCode: exitCode, finalPath: finalPath, errorMessage: lastErrorLine)
    }

    /// A process ended on purpose still reports its own exit afterwards, so
    /// `stopping` is checked first and a pause or cancel never reads as an
    /// error.
    private func finish(job: DownloadJob, exitCode: Int32, finalPath: String?, errorMessage: String?) {
        runners[job.id] = nil
        lastProgress[job.id] = nil
        let tempDir = job.workDir
        let outputDir = job.request.outputDir

        switch stopping.removeValue(forKey: job.id) {
        case .pause:
            eventsContinuation.yield(.paused(id: job.id))
            return
        case .cancel(let deleteData):
            if deleteData { try? FileManager.default.removeItem(at: tempDir) }
            eventsContinuation.yield(.canceled(id: job.id))
            return
        case nil:
            break
        }

        guard exitCode == 0, let finalPath else {
            let message = errorMessage ?? "yt-dlp exited with code \(exitCode) without reporting an output file"
            try? FileManager.default.removeItem(at: tempDir)
            eventsContinuation.yield(.failed(id: job.id, message: message))
            return
        }

        // A move failure used to be reported as a bare "Couldn't move the
        // finished file" with the actual reason thrown away, which made user
        // reports impossible to act on — the two causes seen so far are the
        // output folder no longer existing (external drive unplugged, folder
        // renamed) and macOS denying the app access to ~/Downloads. The
        // finished file stays in the work folder for the rest of the session;
        // the next launch clears work folders no row is using any more.
        let movedPath: String
        do {
            movedPath = try OutputPlacement.moveToOutputDir(tempPath: finalPath, outputDir: outputDir)
        } catch {
            let message = "Couldn't move the finished file to \(outputDir): \(error.localizedDescription)"
            eventsContinuation.yield(.failed(id: job.id, message: message))
            return
        }

        // The chapter files are separate outputs that `--print
        // after_move:filepath` never mentions, so they'd be thrown away with
        // the work folder below. The row keeps pointing at the full video,
        // which is what Open/Reveal should land on.
        if job.request.splitChapters {
            OutputPlacement.moveLeftoverFiles(tempDir: tempDir, outputDir: outputDir)
        }

        try? FileManager.default.removeItem(at: tempDir)
        eventsContinuation.yield(.completed(id: job.id, outputPath: movedPath))
    }

    // MARK: - Pure helpers (unit-tested without spawning any process)

    /// Builds the exact yt-dlp argument list for one download — pure and
    /// order-preserving so it can be unit-tested for every option
    /// combination without spawning anything. Mirrors
    /// `ytdlp.rs::start_download`'s argument construction flag-for-flag.
    static func buildArguments(
        request: StartDownloadRequest, tempDir: URL, ffmpegURL: URL?, finishing: Finishing? = nil
    ) -> [String] {
        var args: [String] = [
            "-f", finishing?.formatId ?? request.formatSelector,
            "--merge-output-format", request.outputFormat,
            "-o", tempDir.appendingPathComponent("%(title)s.%(ext)s").path,
            "--quiet",
            "--no-warnings",
            // start_download always targets exactly one video — a
            // `watch?v=X&list=Y` URL would otherwise download the entire
            // playlist Y. Bulk playlist downloads go through
            // expandPlaylist + batch mode instead.
            "--no-playlist",
            // Forces the progress bar even though stdout is a pipe, not a
            // tty — yt-dlp otherwise silently skips all progress output,
            // confirmed empirically.
            "--progress",
            "--newline",
            "--progress-template", "download:DKB|%(progress._percent_str)s|%(progress._speed_str)s|%(progress._eta_str)s",
            "--print", "after_move:filepath",
        ]

        if let ffmpegURL {
            args.append("--ffmpeg-location")
            args.append(ffmpegURL.path)
        }

        if request.embedMetadata {
            args.append("--embed-thumbnail")
            args.append("--embed-chapters")
            args.append("--embed-metadata")
            // Thumbnail embedding only supports a fixed list of containers
            // — audio-only formats commonly download as webm/opus, which
            // isn't on that list. --audio-format best remuxes (no
            // re-encode) into the correct container for whatever codec was
            // downloaded, so embedding succeeds.
            if request.audioOnly {
                args.append("-x")
                args.append("--audio-format")
                args.append("best")
            }
            args.append("--sub-langs")
            args.append(request.subtitleLanguages)
            args.append("--embed-subs")
        }

        if let rateLimit = request.rateLimit, !rateLimit.isEmpty {
            args.append("--limit-rate")
            args.append(rateLimit)
        }

        // No `--sponsorblock-remove` here on purpose: it needs ffprobe, which
        // this app doesn't bundle, so it failed every download it was enabled
        // for — yt-dlp exits non-zero during post-processing, which marks the
        // row failed and deletes the temp dir, throwing away a file that had
        // already downloaded successfully. Bundling ffprobe would fix it at
        // the cost of ~77 MB (roughly doubling the DMG) for a feature that
        // only does anything on videos someone has already marked up in the
        // SponsorBlock database — overwhelmingly long-form English content,
        // and essentially never music videos.
        //
        // Each chapter becomes its own file. The `chapter:` output template
        // must be set explicitly: yt-dlp's built-in one carries no directory,
        // and `-o` only sets the `default` key — so without this the chapter
        // files are written relative to the *process's working directory*
        // rather than next to the video (verified against 2026.08.19: they
        // landed in the shell's cwd, which for the app is wherever Finder
        // launched it from).
        if request.splitChapters {
            args.append("--split-chapters")
            args.append("-o")
            args.append("chapter:" + tempDir
                .appendingPathComponent("%(title)s - %(section_number)03d %(section_title)s.%(ext)s").path)
        }

        YtdlpClient.appendCookiesArg(&args, browser: request.cookiesBrowser, file: request.cookiesFile)

        if let finishing {
            args.append("--load-info-json")
            args.append(finishing.infoJSON.path)
            return args
        }

        // `--` ends option parsing: without it, a "URL" starting with a dash
        // is parsed as a yt-dlp option instead (confirmed: passing
        // "--version" here made yt-dlp print its version rather than fail on
        // an invalid URL). Reachable from Home's drag-and-drop, which fetches
        // whatever was dropped with no confirmation step.
        args.append("--")
        args.append(request.url)
        return args
    }
}
