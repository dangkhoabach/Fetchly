import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// The concurrency limit, exercised with stand-in executables so these need
/// neither the real yt-dlp binary nor a network.
struct DownloadManagerQueueTests {
    /// A fake "yt-dlp" that ignores the arguments it's handed. `sleep` keeps a
    /// slot occupied; `exit 0` frees it immediately.
    private func fakeExecutable(script: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-ytdlp-\(UUID().uuidString)")
        // Resolving fails, so the job goes to yt-dlp itself, as these tests expect.
        try "#!/bin/sh\n\(refuseResolving)\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func makeRepo() throws -> DownloadRepository {
        DownloadRepository(dbQueue: try AppDatabase(inMemory: try DatabaseQueue()).dbQueue)
    }

    private func request(_ title: String) -> StartDownloadRequest {
        StartDownloadRequest(
            url: "https://example.com/\(title)", title: title, formatSelector: "best",
            outputDir: FileManager.default.temporaryDirectory.path, outputFormat: "mp4"
        )
    }

    @Test func holdsDownloadsBeyondTheLimitAsQueued() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "sleep 30"), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 2
        )

        let first = try await manager.start(request("one"))
        let second = try await manager.start(request("two"))
        let third = try await manager.start(request("three"))

        #expect(try repo.status(id: first) == .downloading)
        #expect(try repo.status(id: second) == .downloading)
        #expect(try repo.status(id: third) == .queued, "the third must wait for a slot")

        await manager.cancel(downloadId: third)
        await manager.shutdown()
    }

    /// The row is inserted before the process is spawned, so a spawn that
    /// fails outright (the binary isn't there) used to leave it `.downloading`
    /// with nothing behind it — a permanent Queue entry until the next
    /// launch's reconcile relabelled it as "interrupted".
    @Test func aLaunchThatFailsMarksTheRowAsErrorInsteadOfLeavingItDownloading() async throws {
        let repo = try makeRepo()
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-ytdlp-\(UUID().uuidString)")
        let manager = DownloadManager(ytdlpURL: missing, ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 2)

        await #expect(throws: (any Error).self) {
            try await manager.start(request("doomed"))
        }

        let rows = try repo.list()
        #expect(rows.count == 1)
        #expect(rows.first?.status == .error)
        #expect(rows.first?.errorMessage?.isEmpty == false)
    }

    /// yt-dlp tells how fast it is, not how many bytes it wrote, so the total
    /// left it out and showed 0 B/s under a download that was running.
    @Test func theTotalSpeedCountsWhatYtdlpDownloads() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "echo 'DKB| 40.0%|2.00MB/s|00:30'; sleep 4; echo 'DKB|100.0%|2.00MB/s|00:00'; exec sleep 30"),
            ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1
        )
        let id = try await manager.start(request("streamed"))

        func reaches(_ speed: Double) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                if await manager.totalSpeedHistory().last == speed { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        #expect(try await reaches(2_000_000))
        #expect(await manager.speedHistory(downloadId: id).last == 2_000_000)
        #expect(try await reaches(0), "the last speed stays behind while yt-dlp merges")

        await manager.shutdown()
        #expect(try repo.dailyStats(from: DailyStat.key(for: Date())).first?.bytes ?? 0 == 0, "a speed isn't counted as bytes")
    }

    @Test func cancellingAQueuedDownloadNeverStartsIt() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "sleep 30"), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1
        )

        let running = try await manager.start(request("running"))
        let queued = try await manager.start(request("waiting"))
        #expect(try repo.status(id: queued) == .queued)

        await manager.cancel(downloadId: queued)
        #expect(try repo.status(id: queued) == .canceled)

        // Freeing the slot must not resurrect it.
        await manager.cancel(downloadId: running)
        try await Task.sleep(for: .milliseconds(600))
        #expect(try repo.status(id: queued) == .canceled)
    }

    /// Every queued download has to eventually run: each finished one frees
    /// its slot and admits the next, until nothing is left waiting.
    @Test func drainsTheQueueAsSlotsFreeUp() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "exit 0"), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1
        )

        for title in ["one", "two", "three"] {
            _ = try await manager.start(request(title))
        }

        var terminalEvents = 0
        for await event in manager.events {
            if case .progress = event { continue }
            terminalEvents += 1
            if terminalEvents == 3 { break }
        }

        let rows = try repo.list()
        #expect(rows.count == 3)
        #expect(
            rows.allSatisfy { $0.status != .queued && $0.status != .downloading },
            "nothing may be left waiting once every download has finished"
        )
    }

    @Test func raisingTheLimitAdmitsWaitingDownloadsImmediately() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "sleep 30"), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1
        )

        _ = try await manager.start(request("running"))
        let waiting = try await manager.start(request("waiting"))
        #expect(try repo.status(id: waiting) == .queued)

        await manager.setMaxConcurrent(2)
        #expect(try repo.status(id: waiting) == .downloading)

        await manager.shutdown()
    }
    @Test func startNowRunsPastTheLimit() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "sleep 30"), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1
        )
        let running = try await manager.start(request("running"))
        let waiting = try await manager.start(request("waiting"))
        #expect(try repo.status(id: waiting) == .queued)

        #expect(await manager.startNow(downloadId: waiting))
        #expect(try repo.status(id: waiting) == .downloading)
        #expect(try repo.status(id: running) == .downloading, "the one already running goes on")
        #expect(await !manager.startNow(downloadId: waiting), "already running")
        await manager.shutdown()
    }

    @Test func pauseAllHoldsEverythingAndResumeAllBringsItBack() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "sleep 30"), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1
        )
        let running = try await manager.start(request("running"))
        let waiting = try await manager.start(request("waiting"))

        await manager.pauseAll()
        try await waitUntil { try repo.status(id: running) == .paused }
        #expect(try repo.status(id: waiting) == .paused)

        await manager.resumeAll()
        #expect(try repo.status(id: running) == .downloading, "the first in the queue takes the slot")
        #expect(try repo.status(id: waiting) == .queued)
        await manager.shutdown()
    }

    @Test func quittingCanLeaveRunningDownloadsToContinueAtTheNextLaunch() async throws {
        let repo = try makeRepo()
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(script: "sleep 30"), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1
        )
        let running = try await manager.start(request("running"))
        let held = try await manager.start(request("held"))
        await manager.pause(downloadId: held)

        await manager.shutdown(resumeAtNextLaunch: true)

        #expect(try repo.status(id: running) == .queued)
        #expect(try repo.status(id: held) == .paused)
    }

    private func waitUntil(_ condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while try !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
