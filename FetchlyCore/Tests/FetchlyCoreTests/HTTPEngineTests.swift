import CryptoKit
import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// The HTTP engine against `TestHTTPServer` on the loopback interface: every
/// scenario must end with exactly the server's bytes, or a clear outcome.
@Suite(.serialized)
struct HTTPEngineTests {
    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-http-\(UUID().uuidString)", isDirectory: true)

    private static func settings() -> HTTPTransfer.Settings {
        var settings = HTTPTransfer.Settings()
        settings.connections = 4
        settings.userAgent = "Fetchly/test (Macintosh; macOS)"
        settings.stallTimeout = 1
        settings.checkpointInterval = 0.2
        settings.tickInterval = 0.05
        settings.minimumSplit = 256 * 1024
        settings.retry = RetryPolicy(maxAttempts: 6, base: 0.05, cap: 0.5)
        return settings
    }

    private struct Harness {
        let repo: DownloadRepository
        let engine: HTTPEngine
        let id: Int64
        let job: DownloadJob
    }

    private func harness(
        url: URL, settings: HTTPTransfer.Settings = settings(), fileName: String? = nil,
        repo: DownloadRepository? = nil, id existing: Int64? = nil, perHost: Int = 8, checksum: String? = nil
    ) throws -> Harness {
        let repo = try repo ?? DownloadRepository(dbQueue: AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let request = StartDownloadRequest(
            url: url.absoluteString, title: "file", formatSelector: "", outputDir: outputDir.path, outputFormat: "",
            fileName: fileName, referrer: "https://example.com/page", checksum: checksum
        )
        let id = try existing ?? repo.insertQueued(request: request, kind: .http, engine: "http")
        let engine = HTTPEngine(store: repo, settings: settings, perHostConnections: perHost)
        return Harness(repo: repo, engine: engine, id: id, job: DownloadJob(id: id, request: request, workDir: outputDir))
    }

    /// The first terminal event for `id`, or nil after `timeout`.
    private func outcome(of harness: Harness, timeout: Duration = .seconds(20)) async -> EngineEvent? {
        await withTaskGroup(of: EngineEvent?.self) { group in
            group.addTask {
                for await event in harness.engine.events {
                    switch event {
                    case .progress: continue
                    default: return event
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func completedPath(_ event: EngineEvent?) -> String? {
        if case .completed(_, let path) = event { return path }
        Issue.record("expected completion, got \(String(describing: event))")
        return nil
    }

    private func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: outputDir.path)) ?? [])
            .filter { $0.hasSuffix(PartFile.fileExtension) }
    }

    @Test func downloadsWithSeveralConnectionsAndMarksTheFile() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 8 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))

        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        #expect(URL(fileURLWithPath: path).lastPathComponent == "file")
        #expect(leftovers().isEmpty)
        #expect(server.maxConcurrentSeen > 1, "more than one connection at a time")
        #expect(server.requests.allSatisfy { $0.headers["user-agent"] == "Fetchly/test (Macintosh; macOS)" })
        #expect(try h.repo.loadHTTPState(id: h.id, part: 0) == nil, "checkpoints are cleared once finished")
        #expect(getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        #expect(getxattr(path, "com.apple.metadata:kMDItemWhereFroms", nil, 0, 0, 0) > 0)
    }

    @Test func namesTheFileAfterContentDispositionAndFollowsRedirects() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 300_000),
            behavior: .init(contentDisposition: "attachment; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf")
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.redirectURL)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(URL(fileURLWithPath: path).lastPathComponent == "résumé.pdf")
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    @Test func aNameSentAsPlainUTF8IsReadAsUTF8() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 300_000),
            behavior: .init(contentDisposition: "attachment; filename=\"Tiếng Việt.zip\"")
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(URL(fileURLWithPath: path).lastPathComponent == "Tiếng Việt.zip")
    }

    @Test func aDownloadThatStartsWhileTheHostIsBusyStillGetsAConnection() async throws {
        let slow = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(bytesPerSecond: 256 << 10))
        let plain = try TestHTTPServer(body: TestHTTPServer.content(size: 300_000), behavior: .init(supportsRanges: false))
        defer { slow.stop(); plain.stop(); try? FileManager.default.removeItem(at: outputDir) }
        var settings = Self.settings()
        settings.connections = 2
        // Both servers are on 127.0.0.1, so they share its two slots.
        let first = try harness(url: slow.url, settings: settings, fileName: "slow.bin", perHost: 2)
        let request = StartDownloadRequest(
            url: plain.url.absoluteString, title: "file", formatSelector: "", outputDir: outputDir.path, outputFormat: "",
            fileName: "plain.bin"
        )
        let secondId = try first.repo.insertQueued(request: request, kind: .http, engine: "http")

        try await first.engine.start(first.job)
        await eventually { await first.engine.snapshot(id: first.id)?.connections == 2 }
        #expect(await first.engine.snapshot(id: first.id)?.connections == 2, "the first download holds both slots")
        try await first.engine.start(DownloadJob(id: secondId, request: request, workDir: outputDir))

        let ended = await withTaskGroup(of: EngineEvent?.self) { group in
            group.addTask {
                for await event in first.engine.events {
                    switch event {
                    case .progress: continue
                    default: return event
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(6))
                return nil
            }
            let event = await group.next() ?? nil
            group.cancelAll()
            return event
        }
        guard case .completed(let id, let path) = ended else {
            Issue.record("expected the second download to finish, got \(String(describing: ended))")
            return
        }
        #expect(id == secondId, "the late download doesn't wait for the long one")
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(plain.body))
        await first.engine.cancel(id: first.id, deleteData: true)
    }

    @Test(arguments: [false, true])
    func aServerWithoutRangesGetsOneConnection(automatic: Bool) async throws {
        // Slow enough for automatic mode to try growing several times.
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 2 << 20), behavior: .init(supportsRanges: false, bytesPerSecond: 1_500_000)
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        var settings = Self.settings()
        settings.automatic = automatic
        settings.growthInterval = 0.2
        let h = try harness(url: server.url, settings: settings, fileName: "plain.bin")

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        // The probe's socket may still be closing when the real request
        // opens, so count requests, not sockets. The look for a .sha256
        // file beside it is not a transfer.
        let transfers = server.requests.filter { $0.headers["range"] != "bytes=0-0" && !$0.path.hasSuffix(".sha256") }
        #expect(transfers.count == 1)
        #expect(transfers.first?.headers["range"] == nil)
    }

    @Test func aFileOfUnknownSizeStillCompletes() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 700_000), behavior: .init(supportsRanges: false, hideLength: true)
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    @Test func anEmptyFileCompletes() async throws {
        let server = try TestHTTPServer(body: Data())
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url, fileName: "empty.txt")

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)).isEmpty)
    }

    @Test func cutConnectionsAreRetriedAndTheBytesStayRight() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 4 << 20), behavior: .init(cutAfter: [1, 70_000, 123_457, 5, 400_000])
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    @Test func aStalledConnectionIsDroppedAndItsSegmentFinished() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 3 << 20), behavior: .init(stallAfter: [1, 100_000])
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    /// A host that allows two connections answers the third with 429 and a
    /// short text body. That body must never land in the file, and the host
    /// is remembered as a two-connection host.
    @Test func aThrottlingHostGetsFewerConnections() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 6 << 20),
            behavior: .init(bytesPerSecond: 6 << 20, maxConcurrent: 2, retryAfterSeconds: 0)
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        let cap = try #require(try h.repo.hostCaps()["127.0.0.1"])
        #expect(cap <= 3)
    }

    @Test func temporaryErrorsAreRetried() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 1 << 20), behavior: .init(retryAfterSeconds: 0, failRanged: (3, 503))
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)
        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    @Test func aMissingFileFailsWithTheStatus() async throws {
        let server = try TestHTTPServer(body: Data("x".utf8), behavior: .init(failFirst: (100, 404)))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        guard case .failed(_, let message) = await outcome(of: h) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("404"))
        #expect(leftovers().isEmpty)
    }

    /// Pause, then a new engine (the app opened again) continues from the
    /// checkpoint with `If-Range`, without fetching from byte zero again.
    @Test func pausedDownloadsContinueInALaterSession() async throws {
        let size = 6 << 20
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: size), behavior: .init(bytesPerSecond: 400 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let first = try harness(url: server.url)

        try await first.engine.start(first.job)
        try await Task.sleep(for: .milliseconds(700))
        await first.engine.pause(id: first.id)
        #expect(await outcome(of: first) == .paused(id: first.id))
        let saved = try #require(try first.repo.loadHTTPState(id: first.id, part: 0))
        let written = SegmentPlanner.written(saved.segments)
        #expect(written > 0 && written < Int64(size))
        #expect(leftovers().count == 1)

        server.update { $0.bytesPerSecond = nil }
        let before = server.requests.count
        let second = try harness(url: server.url, repo: first.repo, id: first.id)
        try await second.engine.start(second.job)
        let path = try #require(completedPath(await outcome(of: second)))

        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        let later = server.requests.dropFirst(before)
        #expect(later.allSatisfy { $0.headers["if-range"] == "\"v1\"" })
        #expect(later.allSatisfy { $0.headers["range"] != "bytes=0-0" }, "no new probe")
        // Nothing already on disk is asked for again.
        let starts = later.compactMap { $0.headers["range"] }.compactMap { Int64($0.dropFirst(6).split(separator: "-").first ?? "") }
        #expect(!starts.isEmpty)
        for start in starts {
            #expect(!saved.segments.contains { $0.start <= start && start < $0.next }, "byte \(start) was already written")
        }
    }

    /// The file changed while the download was paused: the server answers
    /// `If-Range` with the whole file, and the download starts over rather
    /// than mixing two files.
    @Test func aFileChangedWhilePausedStartsOver() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(bytesPerSecond: 256 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let first = try harness(url: server.url)
        try await first.engine.start(first.job)
        try await Task.sleep(for: .milliseconds(600))
        await first.engine.pause(id: first.id)
        #expect(await outcome(of: first) == .paused(id: first.id))

        server.update {
            $0.etag = "\"v2\""
            $0.lastModified = "Thu, 10 Dec 2026 10:00:00 GMT"
            $0.bytesPerSecond = nil
        }
        let second = try harness(url: server.url, repo: first.repo, id: first.id)
        try await second.engine.start(second.job)
        let path = try #require(completedPath(await outcome(of: second)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        #expect(server.requests.contains { $0.headers["range"] == "bytes=0-0" && $0.headers["if-range"] == nil },
                "probed again after the change")
        #expect(leftovers().isEmpty)
    }

    /// Some servers, download.blender.org behind its CDN among them, now and
    /// then answer a range request with the whole file and the same ETag.
    /// The file hasn't changed: the download goes on without starting over.
    @Test func aWholeFileWithTheSameETagIsRetriedNotRestarted() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(ignoreRangeFirst: 2))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)
        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        #expect(server.requests.filter { $0.headers["range"] == "bytes=0-0" }.count == 1, "never probed again")
        #expect(leftovers().isEmpty)
    }

    @Test func cancelRemovesThePartFile() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20), behavior: .init(bytesPerSecond: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)
        try await h.engine.start(h.job)
        try await Task.sleep(for: .milliseconds(400))
        await h.engine.cancel(id: h.id, deleteData: true)

        #expect(await outcome(of: h) == .canceled(id: h.id))
        #expect(leftovers().isEmpty)
        #expect(try h.repo.loadHTTPState(id: h.id, part: 0) == nil)
    }

    @Test(arguments: [true, false]) func theSpeedLimitHolds(ranges: Bool) async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 3 << 20), behavior: .init(supportsRanges: ranges))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)
        await h.engine.setSpeedLimit(2 << 20)

        let started = ContinuousClock.now
        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        let elapsed = ContinuousClock.now - started
        #expect(elapsed > .milliseconds(1300), "3 MiB at 2 MiB/s is 1.5 s")
        #expect(elapsed < .seconds(4))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    /// A limit set during a download holds from then on, without the bursts
    /// of what the sockets of earlier, longer requests had buffered.
    @Test func aLimitSetDuringADownloadHoldsWithoutBursts() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 32 << 20), behavior: .init(bytesPerSecond: 6 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)
        try await h.engine.start(h.job)
        try await Task.sleep(for: .milliseconds(800))
        await h.engine.setSpeedLimit(1 << 20)
        try await Task.sleep(for: .milliseconds(500))

        var samples: [Int64] = []
        for _ in 0..<13 {
            samples.append(await h.engine.snapshot(id: h.id)?.downloadedBytes ?? 0)
            try await Task.sleep(for: .milliseconds(250))
        }
        await h.engine.cancel(id: h.id, deleteData: true)
        let steps = zip(samples, samples.dropFirst()).map { $1 - $0 }
        // At most one piece cut to the limit per connection lands at once:
        // four of 256 KiB. Before, the held sockets poured several MiB.
        #expect(steps.max() ?? 0 <= 3 << 19, "no burst of what the sockets buffered: \(steps)")
        #expect(samples.last! - samples.first! < 9 << 19, "about 3 MiB in three seconds: \(steps)")
        #expect(samples.last! - samples.first! > 1 << 20, "and it keeps going: \(steps)")
    }

    @Test func aServerRuleAddsItsHeadersAndLimitsTheSpeed() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 3 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let repo = try DownloadRepository(dbQueue: AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        try OrganizationRepository(dbQueue: repo.dbQueue).save(
            HostRule(host: "127.0.0.1", rateLimit: 2 << 20, headers: ["X-Token": "abc"])
        )
        let h = try harness(url: server.url, repo: repo)

        let started = ContinuousClock.now
        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        let elapsed = ContinuousClock.now - started
        #expect(elapsed > .milliseconds(1300), "3 MiB at the server's 2 MiB/s is 1.5 s")
        #expect(elapsed < .seconds(4))
        #expect(server.requests.allSatisfy { $0.headers["x-token"] == "abc" })
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
    }

    /// A connection held back by the limit still notices a pause.
    @Test func aDownloadHeldByTheLimitPausesQuickly() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)
        await h.engine.setSpeedLimit(64 << 10)
        try await h.engine.start(h.job)
        try await Task.sleep(for: .milliseconds(400))

        let asked = ContinuousClock.now
        await h.engine.pause(id: h.id)
        #expect(await outcome(of: h) == .paused(id: h.id))
        #expect(ContinuousClock.now - asked < .seconds(1))
    }

    @Test func twoDownloadsWithTheSameNameGetTheirOwnFiles() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 500_000))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let a = try harness(url: server.url, fileName: "same.bin")
        let b = try harness(url: server.url, fileName: "same.bin", repo: a.repo)

        try await a.engine.start(a.job)
        try await b.engine.start(b.job)
        async let first = outcome(of: a)
        async let second = outcome(of: b)
        let paths = [completedPath(await first), completedPath(await second)].compactMap { $0 }
        #expect(Set(paths.map { URL(fileURLWithPath: $0).lastPathComponent }) == ["same.bin", "same (1).bin"])
    }

    // MARK: - Checksum

    @Test func aMatchingChecksumKeepsTheFile() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url, checksum: "SHA-256: " + sha(server.body).uppercased())

        try await h.engine.start(h.job)
        #expect(completedPath(await outcome(of: h)) != nil)
    }

    @Test func aWrongChecksumFailsAndKeepsNothing() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url, checksum: String(repeating: "0", count: 32))

        try await h.engine.start(h.job)
        guard case .failed(_, let message) = await outcome(of: h) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("MD5"))
        #expect(leftovers().isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: outputDir.path)) ?? []).isEmpty)
        #expect(try h.repo.loadHTTPState(id: h.id, part: 0) == nil, "Retry starts over")
    }

    // MARK: - Sign-in

    private struct FixedCredentials: HTTPCredentialProvider {
        let answer: (user: String, password: String)?
        let asked = Counter()
        func credential(for challenge: HTTPAuthChallenge) async -> (user: String, password: String)? {
            asked.add(challenge)
            return answer
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var challenges: [HTTPAuthChallenge] = []
        func add(_ challenge: HTTPAuthChallenge) { lock.withLock { challenges.append(challenge) } }
        var all: [HTTPAuthChallenge] { lock.withLock { challenges } }
    }

    @Test func aServerThatAsksGetsTheSavedSignIn() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 2 << 20), behavior: .init(basicAuth: ("ann", "s3cret")))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let credentials = FixedCredentials(answer: ("ann", "s3cret"))
        var settings = Self.settings()
        settings.credentials = credentials
        let h = try harness(url: server.url, settings: settings)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        #expect(credentials.asked.all.first == HTTPAuthChallenge(host: "127.0.0.1", port: server.url.port!, realm: "files", failures: 0))
    }

    @Test func aSignInWrittenInTheLinkIsUsed() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 300_000), behavior: .init(basicAuth: ("ann", "p@ss word")))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let url = URL(string: "http://ann:p%40ss%20word@127.0.0.1:\(server.url.port!)/file")!
        let h = try harness(url: url)

        try await h.engine.start(h.job)
        #expect(completedPath(await outcome(of: h)) != nil)
    }

    @Test func withoutASignInTheDownloadSaysSo() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 300_000), behavior: .init(basicAuth: ("ann", "s3cret")))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let credentials = FixedCredentials(answer: nil)
        var settings = Self.settings()
        settings.credentials = credentials
        let h = try harness(url: server.url, settings: settings)

        try await h.engine.start(h.job)
        guard case .failed(_, let message) = await outcome(of: h) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message == HTTPTransferError.needsSignIn.localizedDescription)
        #expect(credentials.asked.all.count == 1)
    }

    // MARK: - Network changes

    /// A changed network or a wake reopens every connection from where it
    /// was: the file comes out whole and no attempt is used up.
    @Test func reconnectingContinuesWhereEachConnectionWas() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 6 << 20), behavior: .init(bytesPerSecond: 1 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        var settings = Self.settings()
        settings.retry = RetryPolicy(maxAttempts: 1, base: 0.05, cap: 0.05)
        let h = try harness(url: server.url, settings: settings)

        try await h.engine.start(h.job)
        try await Task.sleep(for: .milliseconds(500))
        let snapshot = try #require(await h.engine.snapshot(id: h.id))
        #expect(snapshot.canResume == true)
        let before = server.requests.count
        await h.engine.networkChanged()
        try await Task.sleep(for: .milliseconds(300))
        await h.engine.networkChanged()
        server.update { $0.bytesPerSecond = nil }

        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(server.body))
        let after = server.requests.dropFirst(before)
        #expect(after.count >= snapshot.connections, "each connection asked again")
        #expect(after.allSatisfy { $0.headers["range"] != "bytes=0-0" }, "no new probe")
    }

    /// The speed limit holds the request open after its last byte, long
    /// enough to be told to open again with nothing left to ask for.
    @Test func reconnectingAfterTheLastByteAsksForNothingMore() async throws {
        let body = TestHTTPServer.content(size: 64 << 10)
        let server = try TestHTTPServer(body: body)
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)
        await h.engine.setSpeedLimit(8 << 10)

        try await h.engine.start(h.job)
        await eventually(timeout: .seconds(15)) { await h.engine.snapshot(id: h.id)?.downloadedBytes == 64 << 10 }
        await h.engine.networkChanged()
        await h.engine.setSpeedLimit(nil)

        let path = try #require(completedPath(await outcome(of: h)))
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(body))
        #expect(server.requests.compactMap { $0.headers["range"] } == ["bytes=0-0", "bytes=0-65535"])
    }

    @Test func aFileWithoutRangesSaysItCannotContinue() async throws {
        let server = try TestHTTPServer(
            body: TestHTTPServer.content(size: 2 << 20), behavior: .init(supportsRanges: false, bytesPerSecond: 1 << 20)
        )
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: server.url)

        try await h.engine.start(h.job)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await h.engine.snapshot(id: h.id)?.canResume == false)
        server.update { $0.bytesPerSecond = nil }
        #expect(completedPath(await outcome(of: h)) != nil)
    }

    /// A server that limits each connection: automatic mode doubles up to
    /// the ceiling instead of creeping one connection at a time.
    @Test func automaticModeDoublesWhileItHelps() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 24 << 20), behavior: .init(bytesPerSecond: 2 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        var settings = Self.settings()
        settings.connections = 8
        settings.automatic = true
        settings.growthInterval = 0.4
        let h = try harness(url: server.url, settings: settings)

        try await h.engine.start(h.job)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await h.engine.snapshot(id: h.id)?.connections == 2)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(await h.engine.snapshot(id: h.id)?.connections == 8)
        server.update { $0.bytesPerSecond = nil }
        #expect(completedPath(await outcome(of: h)) != nil)
    }

    /// Under a speed limit the speed can't grow, so neither do the
    /// connections; lifting the limit lets them grow again.
    @Test func automaticModeWaitsWhileASpeedLimitHolds() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 24 << 20), behavior: .init(bytesPerSecond: 2 << 20))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        var settings = Self.settings()
        settings.connections = 8
        settings.automatic = true
        settings.growthInterval = 0.4
        let h = try harness(url: server.url, settings: settings)
        await h.engine.setSpeedLimit(1 << 20)

        try await h.engine.start(h.job)
        try await Task.sleep(for: .milliseconds(1800))
        #expect(await h.engine.snapshot(id: h.id)?.connections == 2)

        await h.engine.setSpeedLimit(nil)
        // All eight are open for about a second, sooner or later depending on
        // how busy the machine is.
        var most = 0
        await eventually(timeout: .seconds(20)) {
            most = max(most, await h.engine.snapshot(id: h.id)?.connections ?? 0)
            return most == 8
        }
        #expect(most == 8)
        server.update { $0.bytesPerSecond = nil }
        #expect(completedPath(await outcome(of: h)) != nil)
    }

    /// A Mega link with the server standing in for Mega: its API at "/cs",
    /// the encrypted file at "/file", sent without validators as Mega does.
    private func megaHarness(
        _ fixture: MegaFixture, bytesPerSecond: Int? = nil
    ) throws -> (server: TestHTTPServer, settings: HTTPTransfer.Settings) {
        let server = try TestHTTPServer(
            body: fixture.encrypted, behavior: .init(etag: nil, lastModified: nil, bytesPerSecond: bytesPerSecond)
        )
        server.update { $0.texts["/cs"] = fixture.fileReply(address: server.url) }
        var settings = Self.settings()
        settings.megaAPI = URL(string: "http://127.0.0.1:\(server.port)/cs")!
        return (server, settings)
    }

    @Test func aMegaFileIsDecryptedAsItArrives() async throws {
        let fixture = MegaFixture(plain: TestHTTPServer.content(size: 3 << 20), name: "holiday.mp4")
        let (server, settings) = try megaHarness(fixture)
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(url: fixture.link, settings: settings)

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))

        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(fixture.plain))
        #expect(URL(fileURLWithPath: path).lastPathComponent == "holiday.mp4", "named by Mega, not by the address")
        #expect(leftovers().isEmpty)
        #expect(server.maxConcurrentSeen > 1, "more than one connection at a time")
    }

    @Test func aPausedMegaFileAsksForItsAddressAgain() async throws {
        let fixture = MegaFixture(plain: TestHTTPServer.content(size: 4 << 20), name: "holiday.mp4")
        let (server, settings) = try megaHarness(fixture, bytesPerSecond: 400 << 10)
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let first = try harness(url: fixture.link, settings: settings)

        try await first.engine.start(first.job)
        try await Task.sleep(for: .milliseconds(700))
        await first.engine.pause(id: first.id)
        #expect(await outcome(of: first) == .paused(id: first.id))
        let saved = try #require(try first.repo.loadHTTPState(id: first.id, part: 0))
        #expect(SegmentPlanner.written(saved.segments) > 0)

        server.update { $0.bytesPerSecond = nil }
        let second = try harness(url: fixture.link, settings: settings, repo: first.repo, id: first.id)
        try await second.engine.start(second.job)
        let path = try #require(completedPath(await outcome(of: second)))

        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(fixture.plain))
        #expect(server.requests.filter { $0.path.hasPrefix("/cs") }.count == 2, "once for each start")
    }

    @Test func aPageWhereTheSharedFileWasIsNotSavedAsTheFile() async throws {
        let fixture = MegaFixture(plain: Data("<html>Too many downloads</html>".utf8), name: "holiday.mp4")
        let (server, settings) = try megaHarness(fixture)
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        server.update { $0.contentType = "text/html; charset=utf-8" }
        let h = try harness(url: fixture.link, settings: settings)

        try await h.engine.start(h.job)
        #expect(await outcome(of: h) == .failed(id: h.id, message: ShareLinkError.pageInsteadOfFile.localizedDescription))
        #expect(leftovers().isEmpty)
    }

    @Test func aPageInTheMiddleOfASharedFileFailsWithTheReason() async throws {
        let fixture = MegaFixture(plain: TestHTTPServer.content(size: 1 << 20), name: "holiday.mp4")
        let (server, settings) = try megaHarness(fixture)
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        server.update { $0.pageForData = "<html>Too many downloads</html>" }
        let h = try harness(url: fixture.link, settings: settings)

        try await h.engine.start(h.job)
        #expect(await outcome(of: h) == .failed(id: h.id, message: ShareLinkError.pageInsteadOfFile.localizedDescription))
        #expect(server.requests.filter { $0.headers["range"] == "bytes=0-0" }.count == 1, "not started over")
    }

    @Test func aMegaFileThatIsGoneFailsWithTheReason() async throws {
        let fixture = MegaFixture(plain: Data(), name: "a")
        let (server, settings) = try megaHarness(fixture)
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        server.update { $0.texts["/cs"] = "[-9]" }
        let h = try harness(url: fixture.link, settings: settings)

        try await h.engine.start(h.job)
        #expect(await outcome(of: h) == .failed(id: h.id, message: "Mega no longer has this file or folder."))
    }
}
