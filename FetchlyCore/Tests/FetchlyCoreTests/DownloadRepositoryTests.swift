import GRDB
import Testing
@testable import FetchlyCore

struct DownloadRepositoryTests {
    private func makeRepo() throws -> DownloadRepository {
        let db = try AppDatabase(inMemory: try DatabaseQueue())
        return DownloadRepository(dbQueue: db.dbQueue)
    }

    @Test func insertsAndListsMostRecentFirst() throws {
        let repo = try makeRepo()
        let firstId = try repo.insert(url: "u1", title: "first", formatSelector: "best", outputDir: "/tmp")
        let secondId = try repo.insert(url: "u2", title: "second", formatSelector: "best", outputDir: "/tmp")

        let all = try repo.list()
        #expect(all.map(\.id) == [secondId, firstId])
        #expect(all.allSatisfy { $0.status == .downloading })
    }

    @Test func setStatusAndOutputPath() throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "u", title: "t", formatSelector: "best", outputDir: "/tmp")

        try repo.setStatus(id: id, status: .completed)
        try repo.setOutputPath(id: id, outputPath: "/tmp/t.mp4")

        #expect(try repo.status(id: id) == .completed)
        #expect(try repo.outputPath(id: id) == "/tmp/t.mp4")
    }

    @Test func setStatusWithErrorMessage() throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "u", title: "t", formatSelector: "best", outputDir: "/tmp")

        try repo.setStatus(id: id, status: .error, errorMessage: "network unreachable")

        let record = try repo.list().first(where: { $0.id == id })
        #expect(record?.status == .error)
        #expect(record?.errorMessage == "network unreachable")
    }

    @Test func deleteRemovesTheRecord() throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "u", title: "t", formatSelector: "best", outputDir: "/tmp")
        try repo.delete(id: id)
        #expect(try repo.list().isEmpty)
    }

    private func request(_ title: String) -> StartDownloadRequest {
        StartDownloadRequest(
            url: "https://example.com/\(title)", title: title, formatSelector: "bv*+ba", outputDir: "/out",
            outputFormat: "mkv", embedMetadata: true, cookiesFile: "/cookies.txt", splitChapters: true
        )
    }

    @Test func aQueuedRowKeepsItsWholeRequest() throws {
        let repo = try makeRepo()
        let id = try repo.insertQueued(request: request("v"), kind: .media, engine: "ytdlp")

        #expect(try repo.request(id: id) == request("v"))
        #expect(try repo.status(id: id) == .queued)
        #expect(try repo.queuedCandidates() == [.init(id: id, kind: .media, position: 1)])
    }

    @Test func aRequeuedRowWaitsBehindTheQueue() throws {
        let repo = try makeRepo()
        let failed = try repo.insertQueued(request: request("a"), kind: .http, engine: "http")
        try repo.setStatus(id: failed, status: .error, errorMessage: "HTTP 500")
        let waiting = try repo.insertQueued(request: request("b"), kind: .http, engine: "http")

        try repo.requeue(id: failed)

        #expect(try repo.queuedCandidates().map(\.id) == [waiting, failed])
        #expect(try repo.list().first { $0.id == failed }?.errorMessage == nil)
    }

    @Test func rowsWithoutARequestAreNeverCandidates() throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "u", title: "t", formatSelector: "best", outputDir: "/tmp")
        try repo.setStatus(id: id, status: .queued)
        #expect(try repo.queuedCandidates().isEmpty)
        #expect(try repo.request(id: id) == nil)
    }

    /// After a quit or crash: what was running can continue, what was waiting
    /// still waits, and only rows from before the queue was kept in the
    /// database are lost to "interrupted".
    @Test func reconcileKeepsWhatCanContinue() throws {
        let repo = try makeRepo()
        let downloading = try repo.insertQueued(request: request("a"), kind: .media, engine: "ytdlp")
        let finishing = try repo.insertQueued(request: request("b"), kind: .media, engine: "ytdlp")
        let queued = try repo.insertQueued(request: request("c"), kind: .media, engine: "ytdlp")
        let paused = try repo.insertQueued(request: request("d"), kind: .media, engine: "ytdlp")
        let legacy = try repo.insert(url: "u", title: "old", formatSelector: "best", outputDir: "/tmp")
        let done = try repo.insertQueued(request: request("e"), kind: .media, engine: "ytdlp")
        try repo.setStatus(id: downloading, status: .downloading)
        try repo.setStatus(id: finishing, status: .finishing)
        try repo.setStatus(id: paused, status: .paused)
        try repo.setStatus(id: done, status: .completed)

        try repo.reconcileInterrupted()

        #expect(try repo.status(id: downloading) == .paused)
        #expect(try repo.status(id: finishing) == .paused)
        #expect(try repo.status(id: queued) == .queued)
        #expect(try repo.status(id: paused) == .paused)
        #expect(try repo.status(id: done) == .completed)
        #expect(try repo.status(id: legacy) == .error)
        #expect(try repo.list().first { $0.id == legacy }?.errorMessage == DownloadRepository.interruptedErrorMessage)
        #expect(try repo.activeIds() == [downloading, finishing, queued, paused])
    }

    @Test func completingStampsTheTime() throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "u", title: "t", formatSelector: "best", outputDir: "/tmp")
        #expect(try repo.list().first?.completedAt == nil)
        try repo.setStatus(id: id, status: .completed)
        let completedAt = try #require(try repo.list().first?.completedAt)
        #expect(abs(completedAt.timeIntervalSinceNow) < 60)
    }

    /// A later version may write a status this one doesn't know; the library
    /// must still load, with that row read as an error.
    @Test func anUnknownStatusReadsAsAnError() throws {
        let db = try AppDatabase(inMemory: try DatabaseQueue())
        let repo = DownloadRepository(dbQueue: db.dbQueue)
        let id = try repo.insert(url: "u", title: "t", formatSelector: "best", outputDir: "/tmp")
        try db.dbQueue.write { try $0.execute(sql: "UPDATE downloads SET status = 'seeding' WHERE id = ?", arguments: [id]) }

        #expect(try repo.list().first?.status == .error)
        #expect(try repo.status(id: id) == .error)
    }
}
