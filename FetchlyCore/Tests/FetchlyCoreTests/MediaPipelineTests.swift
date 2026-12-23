import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// Media downloads end to end with a stand-in "yt-dlp" and `TestHTTPServer`:
/// the stand-in resolves to formats on the local server, and when asked to
/// finish it joins the format files the HTTP engine wrote. Any other run is
/// yt-dlp downloading the job itself.
@Suite(.serialized)
struct MediaPipelineTests {
    private let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-media-\(UUID().uuidString)", isDirectory: true)
    private var workDir: URL { base.appendingPathComponent("work", isDirectory: true) }
    private var outputDir: URL { base.appendingPathComponent("out", isDirectory: true) }
    private var log: URL { base.appendingPathComponent("runs.log") }
    private var listing: URL { base.appendingPathComponent("listing.txt") }

    /// Joins the two formats into the merged file, like a merge would.
    private static let join = #"cat "$W/Clip.f1.mp4" "$W/Clip.f2.m4a" > "$W/Clip.mp4" && echo "$W/Clip.mp4""#
    /// yt-dlp downloading the job itself; notes what the work folder held.
    private var direct: String {
        #"ls "$W" > '\#(listing.path)'; printf direct > "$W/Clip.mp4" && echo "$W/Clip.mp4""#
    }

    private static func settings() -> HTTPTransfer.Settings {
        var settings = HTTPTransfer.Settings()
        settings.connections = 2
        settings.userAgent = "Fetchly/test (Macintosh; macOS)"
        settings.stallTimeout = 1
        settings.checkpointInterval = 0.2
        settings.tickInterval = 0.05
        settings.minimumSplit = 256 * 1024
        settings.retry = RetryPolicy(maxAttempts: 3, base: 0.05, cap: 0.2)
        return settings
    }

    /// The events of one pipeline, kept as they come.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [EngineEvent] = []

        func append(_ event: EngineEvent) { lock.withLock { events.append(event) } }
        var all: [EngineEvent] { lock.withLock { events } }
    }

    private struct Harness {
        let repo: DownloadRepository
        let pipeline: MediaPipeline
        let recorder: Recorder
        let job: DownloadJob
    }

    private func harness(
        ytdlp: URL, repo existing: DownloadRepository? = nil, id existingId: Int64? = nil, cookiesBrowser: String? = nil
    ) throws -> Harness {
        let repo = try existing ?? DownloadRepository(dbQueue: AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let request = StartDownloadRequest(
            url: "https://video.example.com/watch?v=1", title: "Clip", formatSelector: "bv*+ba",
            outputDir: outputDir.path, outputFormat: "mp4", cookiesBrowser: cookiesBrowser
        )
        let id = try existingId ?? repo.insertQueued(request: request, kind: .media, engine: "media")
        let http = HTTPEngine(store: repo, settings: Self.settings())
        let pipeline = MediaPipeline(ytdlpURL: ytdlp, ffmpegURL: nil, http: http)
        let recorder = Recorder()
        Task { for await event in pipeline.events { recorder.append(event) } }
        return Harness(repo: repo, pipeline: pipeline, recorder: recorder, job: DownloadJob(id: id, request: request, workDir: workDir))
    }

    /// Resolved info for a video and an audio format on `server`.
    private func info(_ server: TestHTTPServer, video: String = "/v", audio: String = "/a", protocol proto: String = "http") throws -> URL {
        func format(_ id: String, _ ext: String, _ path: String) -> [String: Any] {
            [
                "format_id": id, "ext": ext, "protocol": proto, "url": "http://127.0.0.1:\(server.port)\(path)",
                "http_headers": ["User-Agent": "Mozilla/5.0"], "filesize": server.body.count,
            ]
        }
        let info: [String: Any] = [
            "format_id": "1+2", "ext": "mp4", "protocol": "\(proto)+\(proto)", "title": "Clip",
            "requested_formats": [format("1", "mp4", video), format("2", "m4a", audio)],
            "requested_downloads": [["filename": workDir.appendingPathComponent("Clip.mp4").path, "ext": "mp4"]],
        ]
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent("info-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: info).write(to: url)
        return url
    }

    /// The stand-in. `resolves` are the infos printed by the first, second…
    /// `-J` run (the last one repeats); none makes resolving fail.
    private func fakeYtdlp(resolves: [URL], finish: String = join) throws -> URL {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var resolve = #"echo "ERROR: unable to resolve" >&2; exit 1"#
        if !resolves.isEmpty {
            let picks = resolves.enumerated().map { index, url in
                index == resolves.count - 1 ? "cat '\(url.path)'" : #"if [ "$n" -eq \#(index + 1) ]; then cat '\#(url.path)'; exit 0; fi"#
            }
            resolve = #"n=$(grep -c -- ' -J ' '\#(log.path)'); "# + picks.joined(separator: "; ") + "; exit 0"
        }
        let script = """
        #!/bin/sh
        W='\(workDir.path)'
        echo "$*" >> '\(log.path)'
        case " $* " in
        *" -J "*) \(resolve);;
        *" --load-info-json "*) \(finish);;
        *) \(direct);;
        esac
        """
        let url = base.appendingPathComponent("yt-dlp")
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private enum Run: Equatable { case resolve, finish, direct }

    private func runs() -> [Run] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map { line in
            line.contains(" -J ") ? .resolve : line.contains("--load-info-json") ? .finish : .direct
        }
    }

    private func runLines() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// The first event that matches, waiting up to `timeout`.
    @discardableResult
    private func wait(
        for harness: Harness, timeout: Duration = .seconds(20), _ match: (EngineEvent) -> Bool
    ) async throws -> EngineEvent {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let event = harness.recorder.all.first(where: match) { return event }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("timed out; events: \(harness.recorder.all.filter { if case .progress = $0 { false } else { true } })")
        throw CancellationError()
    }

    /// Waits until the parts have written more than `bytes`; the snapshot
    /// at that moment.
    @discardableResult
    private func waitForBytes(_ harness: Harness, moreThan bytes: Int64) async throws -> TransferSnapshot {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if let snapshot = await harness.pipeline.snapshot(id: harness.job.id),
               let written = snapshot.downloadedBytes, written > bytes {
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("no more than \(bytes) bytes written in time")
        throw CancellationError()
    }

    private func terminal(_ event: EngineEvent) -> Bool {
        switch event {
        case .progress, .finishing: false
        default: true
        }
    }

    private func output(_ event: EngineEvent) throws -> Data {
        guard case .completed(_, let path) = event else {
            Issue.record("expected completion, got \(event)")
            throw CancellationError()
        }
        #expect(path == outputDir.appendingPathComponent("Clip.mp4").path)
        return try Data(contentsOf: URL(fileURLWithPath: path))
    }

    private func cleanUp() {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - The HTTP way

    @Test func formatsComeOverHTTPAndYtdlpOnlyFinishes() async throws {
        defer { cleanUp() }
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 3 * 1024 * 1024))
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server)]))
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let event = try await wait(for: h, terminal)

        #expect(try output(event) == server.body + server.body)
        #expect(runs() == [.resolve, .finish])
        let finish = try #require(runLines().last)
        #expect(finish.contains("-f 1+2 "), "finishing asks for exactly the resolved formats")
        #expect(h.recorder.all.contains { if case .finishing = $0 { true } else { false } })
        #expect(Set(server.requests.map(\.path)) == ["/v", "/a"])
        #expect(server.requests.allSatisfy { $0.headers["user-agent"] == "Mozilla/5.0" }, "the format's own headers are sent")
        #expect(!FileManager.default.fileExists(atPath: workDir.path), "the work folder goes once the file is out")
        #expect(try h.repo.partPaths(id: h.job.id).isEmpty)
    }

    @Test func progressCoversEveryFormat() async throws {
        defer { cleanUp() }
        var behavior = TestHTTPServer.Behavior()
        behavior.bytesPerSecond = 1024 * 1024
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1024 * 1024), behavior: behavior)
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server)]))
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let snapshot = try await waitForBytes(h, moreThan: 0)
        #expect(snapshot.totalBytes == Int64(2 * server.body.count), "the total is both formats together")
        #expect(snapshot.connections > 0)
        // The event is on its way to the recorder when the bytes show.
        try await wait(for: h) { if case .progress = $0 { true } else { false } }
        try await wait(for: h, terminal)
    }

    // MARK: - Falling back to yt-dlp

    @Test func aStreamGoesToYtdlpItself() async throws {
        defer { cleanUp() }
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1024))
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server, protocol: "m3u8_native")]))
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let event = try await wait(for: h, terminal)

        #expect(try output(event) == Data("direct".utf8))
        #expect(runs() == [.resolve, .direct])
        #expect(server.requests.isEmpty)
        #expect(try String(contentsOf: listing, encoding: .utf8) == "\(MediaPipeline.ytdlpMarker)\n", "yt-dlp starts in a clean folder")
    }

    @Test func aFailedResolveFallsBack() async throws {
        defer { cleanUp() }
        let h = try harness(ytdlp: fakeYtdlp(resolves: []))
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let event = try await wait(for: h, terminal)

        #expect(try output(event) == Data("direct".utf8))
        #expect(runs() == [.resolve, .direct])
    }

    @Test func aFailedFinishingFallsBackToAFullDownload() async throws {
        defer { cleanUp() }
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 512 * 1024))
        let failing = #"echo "ERROR: Postprocessing: merge failed" >&2; exit 1"#
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server)], finish: failing))
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let event = try await wait(for: h, terminal)

        #expect(try output(event) == Data("direct".utf8))
        #expect(runs() == [.resolve, .finish, .direct])
        #expect(try String(contentsOf: listing, encoding: .utf8) == "\(MediaPipeline.ytdlpMarker)\n", "the format files are gone")
    }

    @Test func withCookiesYtdlpDownloadsWithoutResolvingFirst() async throws {
        defer { cleanUp() }
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1024))
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server)]), cookiesBrowser: "safari")
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let event = try await wait(for: h, terminal)

        #expect(try output(event) == Data("direct".utf8))
        #expect(runs() == [.direct], "the browser's cookies are read once")
        #expect(server.requests.isEmpty)
    }

    // MARK: - Expired links

    @Test func anExpiredLinkIsRenewedAndTheDownloadGoesOn() async throws {
        defer { cleanUp() }
        var behavior = TestHTTPServer.Behavior()
        behavior.forbiddenPaths = ["/expired"]
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1024 * 1024), behavior: behavior)
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server, video: "/expired"), info(server)]))
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let event = try await wait(for: h, terminal)

        #expect(try output(event) == server.body + server.body)
        #expect(runs() == [.resolve, .resolve, .finish])
    }

    @Test func aLinkThatExpiresAgainFallsBack() async throws {
        defer { cleanUp() }
        var behavior = TestHTTPServer.Behavior()
        behavior.forbiddenPaths = ["/expired"]
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1024 * 1024), behavior: behavior)
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server, video: "/expired")]))
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try await h.pipeline.start(h.job)
        let event = try await wait(for: h, terminal)

        #expect(try output(event) == Data("direct".utf8))
        #expect(runs() == [.resolve, .resolve, .direct])
    }

    // MARK: - Pause, resume, cancel

    @Test func aPausedDownloadResumesInANewSessionWithoutResolvingAgain() async throws {
        defer { cleanUp() }
        var behavior = TestHTTPServer.Behavior()
        behavior.bytesPerSecond = 512 * 1024
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 2 * 1024 * 1024), behavior: behavior)
        let ytdlp = try fakeYtdlp(resolves: [info(server)])
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let first = try harness(ytdlp: ytdlp)
        try await first.pipeline.start(first.job)
        try await waitForBytes(first, moreThan: 256 * 1024)
        await first.pipeline.pause(id: first.job.id)
        try await wait(for: first, terminal)
        #expect(first.recorder.all.contains { if case .paused = $0 { true } else { false } })
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(MediaPipeline.planFile).path))
        #expect(try first.repo.partPaths(id: first.job.id).count == 2, "both formats keep their place")

        server.update { $0.bytesPerSecond = nil }
        let before = server.requests.count
        let second = try harness(ytdlp: ytdlp, repo: first.repo, id: first.job.id)
        try await second.pipeline.start(second.job)
        let event = try await wait(for: second, terminal)

        #expect(try output(event) == server.body + server.body)
        #expect(runs() == [.resolve, .finish], "the saved plan is used, not a new resolve")
        #expect(server.requests[before...].contains { $0.headers["if-range"] != nil }, "the formats go on from what they had")
    }

    @Test func cancelRemovesEverything() async throws {
        defer { cleanUp() }
        var behavior = TestHTTPServer.Behavior()
        behavior.bytesPerSecond = 256 * 1024
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 2 * 1024 * 1024), behavior: behavior)
        let h = try harness(ytdlp: fakeYtdlp(resolves: [info(server)]))

        try await h.pipeline.start(h.job)
        try await waitForBytes(h, moreThan: 0)
        await h.pipeline.cancel(id: h.job.id, deleteData: true)
        try await wait(for: h, terminal)

        #expect(h.recorder.all.contains { if case .canceled = $0 { true } else { false } })
        #expect(!FileManager.default.fileExists(atPath: workDir.path))
        #expect(try h.repo.partPaths(id: h.job.id).isEmpty)
        #expect(runs() == [.resolve])
    }

    @Test func aPauseWhileResolvingStopsCleanly() async throws {
        defer { cleanUp() }
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1024))
        let slow = try info(server)
        let ytdlp = try fakeYtdlp(resolves: [slow])
        // Resolving takes a while: the pause lands in the middle of it.
        var script = try String(contentsOf: ytdlp, encoding: .utf8)
        script = script.replacingOccurrences(of: "*\" -J \"*) ", with: "*\" -J \"*) sleep 5; ")
        try script.write(to: ytdlp, atomically: true, encoding: .utf8)
        let h = try harness(ytdlp: ytdlp)

        try await h.pipeline.start(h.job)
        try await Task.sleep(for: .milliseconds(200))
        let started = ContinuousClock.now
        await h.pipeline.pause(id: h.job.id)
        try await wait(for: h, timeout: .seconds(3), terminal)

        #expect(ContinuousClock.now - started < .seconds(2), "a pause doesn't wait for resolving to end")
        #expect(h.recorder.all.contains { if case .paused = $0 { true } else { false } })
        #expect(server.requests.isEmpty)
    }

    // MARK: - Arguments

    @Test func resolvingAsksForTheInfoWithTheDownloadsOwnOptions() {
        let request = StartDownloadRequest(
            url: "https://video.example.com/watch?v=1", title: "Clip", formatSelector: "bv*+ba",
            outputDir: "/out", outputFormat: "mp4"
        )
        let args = MediaPipeline.resolveArguments(request: request, workDir: URL(fileURLWithPath: "/work"), ffmpegURL: nil)
        let full = YtdlpEngine.buildArguments(request: request, tempDir: URL(fileURLWithPath: "/work"), ffmpegURL: nil)

        #expect(Array(args.suffix(3)) == ["-J", "--", "https://video.example.com/watch?v=1"])
        #expect(!args.contains("--print") && !args.contains("--progress-template") && !args.contains("--newline"))
        #expect(args.contains("-f") && args[args.firstIndex(of: "-f")! + 1] == "bv*+ba")
        #expect(args.contains("-o") && args[args.firstIndex(of: "-o")! + 1] == full[full.firstIndex(of: "-o")! + 1],
                "the same output template gives the same file names")
    }
}
