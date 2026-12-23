import CryptoKit
import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// File downloads through the app's entry point: queued, paused across a
/// quit, continued, retried, cancelled.
@Suite(.serialized)
struct DownloadManagerHTTPTests {
    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-manager-http-\(UUID().uuidString)", isDirectory: true)
    private let partials = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-partials-\(UUID().uuidString)", isDirectory: true)

    private func manager(_ repo: DownloadRepository) -> DownloadManager {
        DownloadManager(
            ytdlpURL: URL(fileURLWithPath: "/usr/bin/false"), ffmpegURL: nil, downloadRepo: repo,
            partialsDirectory: partials, userAgent: "Fetchly/test (Macintosh; macOS)", httpConnections: 4
        )
    }

    private func request(_ url: URL, name: String = "data.bin") -> StartDownloadRequest {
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

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func aFileDownloadCompletesIntoTheLibrary() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 2 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url), kind: .http)
        try await waitFor(repo, id, .completed)

        let row = try #require(try repo.list().first)
        #expect(row.kind == .http)
        let path = try #require(row.outputPath)
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        #expect(row.completedAt != nil)
    }

    /// Paused, the app quits, opens again: Resume continues the same part
    /// file to the same bytes the server has.
    @Test func aPausedFileDownloadContinuesAfterTheAppOpensAgain() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 6 << 20), behavior: .init(bytesPerSecond: 400 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let queue = try AppDatabase(inMemory: DatabaseQueue()).dbQueue
        let repo = DownloadRepository(dbQueue: queue)

        let first = manager(repo)
        let id = try await first.start(request(server.url), kind: .http)
        await eventually(timeout: .seconds(20)) {
            SegmentPlanner.written(await first.snapshot(downloadId: id)?.segments ?? []) > 0
        }
        await first.shutdown()
        #expect(try repo.status(id: id) == .paused)
        let saved = try #require(try repo.loadHTTPState(id: id, part: 0))
        #expect(SegmentPlanner.written(saved.segments) > 0)

        server.update { $0.bytesPerSecond = nil }
        let reopened = manager(repo)
        await reopened.restore()
        #expect(try repo.status(id: id) == .paused, "Resume is the user's call")
        #expect(await reopened.resume(downloadId: id))
        try await waitFor(repo, id, .completed)

        let path = try #require(try repo.outputPath(id: id))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        #expect(server.requests.contains { $0.headers["if-range"] != nil })
    }

    @Test func aFailedFileDownloadCanBeRetriedOnTheSameRow() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 300_000), behavior: .init(failFirst: (1, 404)))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url), kind: .http)
        try await waitFor(repo, id, .error)
        #expect(try repo.list().first?.errorMessage?.contains("404") == true)

        #expect(await manager.retry(downloadId: id))
        try await waitFor(repo, id, .completed)
        #expect(try repo.list().count == 1)
    }

    @Test func aCancelledFileDownloadCanBeStartedAgain() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 2 << 20), behavior: .init(bytesPerSecond: 512 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url), kind: .http)
        try await Task.sleep(for: .milliseconds(300))
        await manager.cancel(downloadId: id)
        try await waitFor(repo, id, .canceled)

        server.update { $0.bytesPerSecond = nil }
        #expect(await manager.retry(downloadId: id))
        try await waitFor(repo, id, .completed)
        let path = try #require(try repo.outputPath(id: id))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        #expect(!(await manager.retry(downloadId: id)), "a finished row isn't retried")
    }

    @Test func cancellingAPausedFileDownloadRemovesItsPartFile() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(bytesPerSecond: 256 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = DownloadRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let manager = manager(repo)

        let id = try await manager.start(request(server.url), kind: .http)
        await eventually { await manager.snapshot(downloadId: id)?.downloadedBytes ?? 0 > 0 }
        await manager.pause(downloadId: id)
        try await waitFor(repo, id, .paused)
        let part = try #require(try repo.partPaths(id: id)[0])
        #expect(FileManager.default.fileExists(atPath: part))

        await manager.cancel(downloadId: id)
        #expect(try repo.status(id: id) == .canceled)
        #expect(!FileManager.default.fileExists(atPath: part))
        #expect(try repo.loadHTTPState(id: id, part: 0) == nil)
    }
}
