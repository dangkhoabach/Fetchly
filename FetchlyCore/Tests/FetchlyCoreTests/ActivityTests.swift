import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// Each download's log, the speed history behind the charts, the daily
/// statistics and what a snapshot tells the inspector.
@Suite(.serialized)
struct ActivityTests {
    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-activity-\(UUID().uuidString)", isDirectory: true)
    private let partials = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-activity-partials-\(UUID().uuidString)", isDirectory: true)

    private func manager(_ repo: DownloadRepository) -> DownloadManager {
        DownloadManager(
            ytdlpURL: URL(fileURLWithPath: "/usr/bin/false"), ffmpegURL: nil, downloadRepo: repo,
            partialsDirectory: partials, userAgent: "Fetchly/test", httpConnections: 4
        )
    }

    private func request(_ url: URL, name: String) -> StartDownloadRequest {
        StartDownloadRequest(
            url: url.absoluteString, title: name, formatSelector: "", outputDir: outputDir.path, outputFormat: "",
            fileName: name
        )
    }

    private func waitFor(_ repo: DownloadRepository, _ id: Int64, _ status: DownloadStatus) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try repo.status(id: id) != status {
            guard ContinuousClock.now < deadline else {
                Issue.record("still \(String(describing: try repo.status(id: id))), expected \(status)")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test func aPausedDownloadStillTellsHowFarItGot() async throws {
        let size = 3 << 20
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: size), behavior: .init(bytesPerSecond: 2 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url, name: "paused.bin"), kind: .http)
        await eventually { await manager.snapshot(downloadId: id)?.downloadedBytes ?? 0 > 0 }
        await manager.pause(downloadId: id)
        try await waitFor(repo, id, .paused)

        let snapshot = try #require(try repo.pausedSnapshot(id: id))
        #expect(snapshot.totalBytes == Int64(size))
        #expect(snapshot.connections == 0)
        #expect(!snapshot.segments.isEmpty)
        #expect(snapshot.downloadedBytes == snapshot.segments.map(\.written).reduce(0, +))
        #expect(snapshot.downloadedBytes ?? 0 > 0)
        #expect(try repo.pausedSnapshot(id: id + 1) == nil)
    }

    @Test func theLogFollowsWhatHappened() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 3 << 20), behavior: .init(bytesPerSecond: 2 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url, name: "log.bin"), kind: .http)
        try await Task.sleep(for: .milliseconds(300))
        await manager.pause(downloadId: id)
        try await waitFor(repo, id, .paused)
        await manager.resume(downloadId: id)
        try await Task.sleep(for: .milliseconds(300))
        await manager.setHold(.schedule, true)
        try await waitFor(repo, id, .queued)
        server.update { $0.bytesPerSecond = nil }
        await manager.setHold(.schedule, false)
        try await waitFor(repo, id, .completed)

        let kinds = try repo.log(id: id).map(\.kind)
        #expect(kinds == [.queued, .started, .paused, .started, .held, .started, .completed])
    }

    @Test func aFailureIsLoggedWithItsReason() async throws {
        var behavior = TestHTTPServer.Behavior()
        behavior.failFirst = (count: 100, status: 404)
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1024), behavior: behavior)
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try? await manager.start(request(server.url, name: "missing.bin"), kind: .http)
        let rowId = try #require(try repo.list().first?.id)
        try await waitFor(repo, id ?? rowId, .error)
        let last = try #require(try repo.log(id: rowId).last)
        #expect(last.kind == .failed)
        #expect(last.detail?.isEmpty == false)
    }

    @Test func theDayCountsEveryByteAndTheSpeedIsSampled() async throws {
        let size = 4 << 20
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: size), behavior: .init(bytesPerSecond: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url, name: "stats.bin"), kind: .http)
        await eventually(timeout: .seconds(20)) { await manager.speedHistory(downloadId: id).count >= 2 }
        let history = await manager.speedHistory(downloadId: id)
        #expect(history.count >= 2)
        #expect(await manager.totalSpeedHistory().count >= 2)
        let snapshot = try #require(await manager.snapshot(downloadId: id))
        // A busy machine serves less than 1 MiB/s, so the samples are held
        // against the bytes that came in, not against that speed.
        let sampled = history.reduce(0, +)
        let received = Double(snapshot.downloadedBytes ?? 0)
        #expect(history.allSatisfy { $0 > 0 } && sampled <= received && sampled > received / 2, "\(history) of \(received)")
        #expect(!snapshot.segments.isEmpty)
        #expect(snapshot.segments.map(\.written).reduce(0, +) == snapshot.downloadedBytes)
        #expect(!snapshot.connectionDetails.isEmpty)

        server.update { $0.bytesPerSecond = nil }
        try await waitFor(repo, id, .completed)
        await manager.shutdown()
        let today = try #require(try repo.dailyStats(from: DailyStat.key(for: Date())).first)
        #expect(today.bytes == Int64(size))
        #expect(today.seconds >= 2)
        #expect(await manager.speedHistory(downloadId: id).isEmpty)
    }

    @Test func dailyStatsAddUpPerDay() throws {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        try repo.addDailyStat(day: "2026-12-10", bytes: 100, seconds: 2)
        try repo.addDailyStat(day: "2026-12-11", bytes: 50, seconds: 1)
        try repo.addDailyStat(day: "2026-12-11", bytes: 25, seconds: 1)
        try repo.addDailyStat(day: "2026-12-12", bytes: 0, seconds: 0)
        #expect(try repo.dailyStats(from: "2026-12-11") == [DailyStat(day: "2026-12-11", bytes: 75, seconds: 2)])
        #expect(try repo.dailyStats(from: "2026-01-01").count == 2)
        #expect(DailyStat(day: "x", bytes: 75, seconds: 2).averageSpeed == 37.5)
    }

    @Test func deletingARowDeletesItsLog() throws {
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let id = try repo.insert(url: "https://example.com/a", title: "a", formatSelector: "", outputDir: "/tmp")
        try repo.appendLog(id: id, .queued)
        #expect(try repo.log(id: id).count == 1)
        try repo.delete(id: id)
        #expect(try repo.log(id: id).isEmpty)
    }
}
