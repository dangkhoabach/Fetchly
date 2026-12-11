import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// The queue and paused downloads survive the app quitting. A "session" is
/// one `DownloadManager`; a second manager on the same database is the app
/// opened again. Stand-in executables replace yt-dlp, so no network is used.
struct DownloadManagerPersistenceTests {
    private let partials = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-partials-\(UUID().uuidString)", isDirectory: true)

    /// A fake "yt-dlp" that appends one line to `runsFile` each time it is
    /// started, then stays busy.
    private func fakeExecutable(runsFile: URL? = nil, script: String = "sleep 30") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fake-ytdlp-\(UUID().uuidString)")
        let record = runsFile.map { "echo run >> '\($0.path)'\n" } ?? ""
        // Resolving fails before it is recorded, so the job goes to yt-dlp
        // itself and each recorded run is one yt-dlp download.
        try "#!/bin/sh\n\(refuseResolving)\n\(record)\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func request(_ title: String) -> StartDownloadRequest {
        StartDownloadRequest(
            url: "https://example.com/\(title)", title: title, formatSelector: "best",
            outputDir: FileManager.default.temporaryDirectory.path, outputFormat: "mp4"
        )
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

    private func runs(_ file: URL) -> Int {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    /// Quitting with five downloads waiting, then opening the app again:
    /// the five still wait, start by themselves, and the one that was
    /// running reads as paused.
    @Test func waitingDownloadsSurviveAQuitAndStartByThemselves() async throws {
        let queue = try AppDatabase(inMemory: try DatabaseQueue()).dbQueue
        let repo = DownloadRepository(dbQueue: queue)
        let ytdlp = try fakeExecutable()
        defer { try? FileManager.default.removeItem(at: partials) }

        let first = DownloadManager(ytdlpURL: ytdlp, ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1, partialsDirectory: partials)
        let running = try await first.start(request("running"))
        var waiting: [Int64] = []
        for index in 1...5 { waiting.append(try await first.start(request("waiting \(index)"))) }
        await first.shutdown()

        #expect(try repo.status(id: running) == .paused)
        #expect(try waiting.allSatisfy { try repo.status(id: $0) == .queued })

        let reopened = DownloadManager(ytdlpURL: ytdlp, ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 2, partialsDirectory: partials)
        await reopened.restore()

        #expect(try repo.status(id: running) == .paused, "a paused download waits for Resume")
        #expect(try repo.status(id: waiting[0]) == .downloading)
        #expect(try repo.status(id: waiting[1]) == .downloading)
        #expect(try waiting[2...].allSatisfy { try repo.status(id: $0) == .queued })
        await reopened.shutdown()
    }

    /// A crash leaves the row `downloading` with no process behind it; the
    /// next session reads it as paused rather than lost.
    @Test func aDownloadCutOffByACrashCanContinue() async throws {
        let queue = try AppDatabase(inMemory: try DatabaseQueue()).dbQueue
        let repo = DownloadRepository(dbQueue: queue)
        let id = try repo.insertQueued(request: request("cut off"), kind: .media, engine: "ytdlp")
        try repo.setStatus(id: id, status: .downloading)

        _ = DownloadManager(ytdlpURL: try fakeExecutable(), ffmpegURL: nil, downloadRepo: repo, partialsDirectory: partials)

        #expect(try repo.status(id: id) == .paused)
    }

    /// Pause ends the process but keeps the work folder; Resume runs the
    /// download again in that same folder, where yt-dlp finds its partial
    /// files. Cancel then removes the folder.
    @Test func pauseKeepsTheWorkFolderAndResumeRunsAgainInIt() async throws {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: try DatabaseQueue()).dbQueue)
        let runsFile = FileManager.default.temporaryDirectory.appendingPathComponent("runs-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: partials)
            try? FileManager.default.removeItem(at: runsFile)
        }
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(runsFile: runsFile), ffmpegURL: nil, downloadRepo: repo, partialsDirectory: partials
        )

        let id = try await manager.start(request("big file"))
        let workDir = await manager.workDir(for: id)
        let partial = workDir.appendingPathComponent("big file.mp4.part")
        try await waitUntil { runs(runsFile) == 1 }
        // What yt-dlp would have written by now.
        try Data("half".utf8).write(to: partial)

        #expect(await manager.pause(downloadId: id))
        try await waitUntil { try repo.status(id: id) == .paused }
        #expect(FileManager.default.fileExists(atPath: partial.path))
        #expect(await manager.snapshot(downloadId: id) == nil)

        #expect(await manager.resume(downloadId: id))
        #expect(try repo.status(id: id) == .downloading)
        try await waitUntil { runs(runsFile) == 2 }
        #expect(FileManager.default.fileExists(atPath: partial.path))

        await manager.cancel(downloadId: id)
        try await waitUntil { try repo.status(id: id) == .canceled }
        #expect(!FileManager.default.fileExists(atPath: workDir.path))
    }

    /// Pausing frees the slot for the next one in the queue; resuming puts
    /// the paused one back in its old place, ahead of later rows.
    @Test func aPausedDownloadGivesUpItsSlotAndKeepsItsPlace() async throws {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: try DatabaseQueue()).dbQueue)
        defer { try? FileManager.default.removeItem(at: partials) }
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1, partialsDirectory: partials
        )
        let first = try await manager.start(request("first"))
        let second = try await manager.start(request("second"))
        let third = try await manager.start(request("third"))

        await manager.pause(downloadId: first)
        try await waitUntil { try repo.status(id: second) == .downloading }
        #expect(try repo.status(id: first) == .paused)

        await manager.resume(downloadId: first)
        #expect(try repo.status(id: first) == .queued)
        await manager.cancel(downloadId: second)
        try await waitUntil { try repo.status(id: first) == .downloading }
        #expect(try repo.status(id: third) == .queued)
        await manager.shutdown()
    }

    @Test func aQueuedDownloadCanBeHeldAndReleased() async throws {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: try DatabaseQueue()).dbQueue)
        let manager = DownloadManager(
            ytdlpURL: try fakeExecutable(), ffmpegURL: nil, downloadRepo: repo, maxConcurrent: 1, partialsDirectory: partials
        )
        _ = try await manager.start(request("running"))
        let waiting = try await manager.start(request("waiting"))

        #expect(await manager.pause(downloadId: waiting))
        #expect(try repo.status(id: waiting) == .paused)
        #expect(await manager.resume(downloadId: waiting))
        #expect(try repo.status(id: waiting) == .queued)
        #expect(await manager.resume(downloadId: waiting) == false, "only a paused row resumes")
        await manager.shutdown()
    }

    /// Work folders of finished, failed or deleted rows are cleared at
    /// launch; those of rows that will continue are kept.
    @Test func restoreClearsOnlyWorkFoldersNoRowNeeds() async throws {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: try DatabaseQueue()).dbQueue)
        defer { try? FileManager.default.removeItem(at: partials) }
        let paused = try repo.insertQueued(request: request("paused"), kind: .media, engine: "ytdlp")
        try repo.setStatus(id: paused, status: .paused)
        let failed = try repo.insertQueued(request: request("failed"), kind: .media, engine: "ytdlp")
        try repo.setStatus(id: failed, status: .error)
        for name in [String(paused), String(failed), "999", "stray"] {
            try FileManager.default.createDirectory(
                at: partials.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true
            )
        }

        let manager = DownloadManager(ytdlpURL: try fakeExecutable(), ffmpegURL: nil, downloadRepo: repo, partialsDirectory: partials)
        await manager.restore()

        let left = try FileManager.default.contentsOfDirectory(atPath: partials.path)
        #expect(left == [String(paused)])
    }
}
