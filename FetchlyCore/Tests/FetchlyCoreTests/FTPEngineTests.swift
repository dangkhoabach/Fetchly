import CryptoKit
import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// FTP links through the HTTP engine against `TestFTPServer` on the
/// loopback interface, with the system libcurl.
@Suite(.serialized)
struct FTPEngineTests {
    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-ftp-\(UUID().uuidString)", isDirectory: true)

    private static func settings(credentials: (any HTTPCredentialProvider)? = nil) -> HTTPTransfer.Settings {
        var settings = HTTPTransfer.Settings()
        settings.stallTimeout = 2
        settings.checkpointInterval = 0.1
        settings.tickInterval = 0.05
        settings.retry = RetryPolicy(maxAttempts: 4, base: 0.05, cap: 0.2)
        settings.credentials = credentials
        return settings
    }

    private struct Harness {
        let repo: DownloadRepository
        let engine: HTTPEngine
        let id: Int64
        let job: DownloadJob
    }

    private func harness(
        _ link: String, credentials: (any HTTPCredentialProvider)? = nil, repo: DownloadRepository? = nil,
        id existing: Int64? = nil, checksum: String? = nil
    ) throws -> Harness {
        let repo = try repo ?? DownloadRepository(dbQueue: AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let request = StartDownloadRequest(
            url: link, title: "file", formatSelector: "", outputDir: outputDir.path, outputFormat: "", checksum: checksum
        )
        let id = try existing ?? repo.insertQueued(request: request, kind: .http, engine: "http")
        let engine = HTTPEngine(store: repo, settings: Self.settings(credentials: credentials))
        return Harness(repo: repo, engine: engine, id: id, job: DownloadJob(id: id, request: request, workDir: outputDir))
    }

    private func outcome(of harness: Harness, timeout: Duration = .seconds(20)) async -> EngineEvent? {
        await withTaskGroup(of: EngineEvent?.self) { group in
            group.addTask {
                for await event in harness.engine.events {
                    if case .progress = event { continue }
                    return event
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

    private func completedPath(_ event: EngineEvent?) -> String? {
        if case .completed(_, let path) = event { return path }
        Issue.record("expected completion, got \(String(describing: event))")
        return nil
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func leftovers() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: outputDir.path)) ?? [])
            .filter { $0.hasSuffix(PartFile.fileExtension) }
    }

    private func until(_ what: String, timeout: Duration = .seconds(10), _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func downloadsAnonymouslyAndNamesTheFileAfterTheLink() async throws {
        let body = TestHTTPServer.content(size: 3 << 20)
        let server = try TestFTPServer(files: ["/pub/My File.bin": body])
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness("ftp://127.0.0.1:\(server.port)/pub/My%20File.bin")

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))

        #expect(URL(fileURLWithPath: path).lastPathComponent == "My File.bin")
        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(body))
        #expect(leftovers().isEmpty)
        #expect(try h.repo.loadHTTPState(id: h.id, part: 0) == nil)
        #expect(getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        // The size check and the download share one sign-in.
        #expect(server.recorded.filter { $0.hasPrefix("USER") } == ["USER anonymous"])
    }

    @Test func aCutConnectionContinuesFromWhereItStopped() async throws {
        let body = TestHTTPServer.content(size: 2 << 20)
        let server = try TestFTPServer(files: ["/a.bin": body], behavior: .init(cutAfter: [700_000]))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness("ftp://127.0.0.1:\(server.port)/a.bin")

        try await h.engine.start(h.job)
        let path = try #require(completedPath(await outcome(of: h)))

        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(body))
        #expect(server.recorded.filter { $0.hasPrefix("RETR") }.count == 2)
        #expect(server.recorded.contains("REST 700000"))
    }

    @Test func aPausedDownloadContinuesInANewEngine() async throws {
        let body = TestHTTPServer.content(size: 1 << 20)
        let server = try TestFTPServer(files: ["/slow.bin": body], behavior: .init(bytesPerSecond: 512 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let link = "ftp://127.0.0.1:\(server.port)/slow.bin"
        let first = try harness(link)

        try await first.engine.start(first.job)
        try await until("some bytes arrived") {
            (await first.engine.snapshot(id: first.id)?.downloadedBytes ?? 0) > 200_000
        }
        #expect(await first.engine.snapshot(id: first.id)?.canResume == true)
        await first.engine.pause(id: first.id)
        #expect(await outcome(of: first) == .paused(id: first.id))
        let saved = try #require(try first.repo.loadHTTPState(id: first.id, part: 0))
        #expect(saved.total == Int64(body.count))
        #expect(leftovers().count == 1)

        server.update { $0.bytesPerSecond = nil }
        let second = try harness(link, repo: first.repo, id: first.id)
        try await second.engine.start(second.job)
        let path = try #require(completedPath(await outcome(of: second)))

        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(body))
        let rest = try #require(server.recorded.last { $0.hasPrefix("REST ") && $0 != "REST 0" })
        #expect(Int(rest.dropFirst(5)) ?? 0 >= 200_000)
    }

    @Test func aFileChangedOnTheServerStartsOver() async throws {
        let body = TestHTTPServer.content(size: 1 << 20)
        let server = try TestFTPServer(files: ["/f.bin": body], behavior: .init(bytesPerSecond: 512 << 10))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let link = "ftp://127.0.0.1:\(server.port)/f.bin"
        let first = try harness(link)
        try await first.engine.start(first.job)
        try await until("some bytes arrived") {
            (await first.engine.snapshot(id: first.id)?.downloadedBytes ?? 0) > 100_000
        }
        await first.engine.pause(id: first.id)
        _ = await outcome(of: first)

        server.update {
            $0.bytesPerSecond = nil
            $0.modified = "20261210100000"
        }
        let retrievals = server.recorded.filter { $0.hasPrefix("RETR") }.count
        let second = try harness(link, repo: first.repo, id: first.id)
        try await second.engine.start(second.job)
        let path = try #require(completedPath(await outcome(of: second)))

        #expect(sha(try Data(contentsOf: URL(fileURLWithPath: path))) == sha(body))
        #expect(URL(fileURLWithPath: path).lastPathComponent == "f.bin")
        #expect(leftovers().isEmpty)
        // The second download started from the first byte.
        let afterChange = server.recorded.split { $0.hasPrefix("RETR") }.dropFirst(retrievals).first ?? []
        #expect(!afterChange.contains { $0.hasPrefix("REST ") && $0 != "REST 0" })
    }

    @Test func signInComesFromTheLinkThenFromTheProvider() async throws {
        let body = TestHTTPServer.content(size: 100_000)
        let server = try TestFTPServer(files: ["/private.bin": body], behavior: .init(login: ("ana", "p@ss word")))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }

        // In the link, kept out of "Where from".
        let linked = try harness("ftp://ana:p%40ss%20word@127.0.0.1:\(server.port)/private.bin")
        try await linked.engine.start(linked.job)
        let path = try #require(completedPath(await outcome(of: linked)))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == body)
        var origins = Data(count: max(0, getxattr(path, "com.apple.metadata:kMDItemWhereFroms", nil, 0, 0, 0)))
        _ = origins.withUnsafeMutableBytes { getxattr(path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, $0.count, 0, 0) }
        let list = try PropertyListSerialization.propertyList(from: origins, format: nil) as? [String]
        #expect(list?.first == "ftp://127.0.0.1:\(server.port)/private.bin")

        // Nobody to ask: it fails asking for a sign-in.
        let bare = try harness("ftp://127.0.0.1:\(server.port)/private.bin")
        try await bare.engine.start(bare.job)
        #expect(await outcome(of: bare) == .failed(id: bare.id, message: "The server asks for a user name and password."))

        // The provider's first answer is refused, its second works.
        let provider = AnsweringProvider(answers: [("ana", "wrong"), ("ana", "p@ss word")])
        let asked = try harness("ftp://127.0.0.1:\(server.port)/private.bin", credentials: provider)
        try await asked.engine.start(asked.job)
        _ = try #require(completedPath(await outcome(of: asked)))
        #expect(await provider.challenges.map(\.failures) == [0, 1])
        #expect(await provider.challenges.first?.port == Int(server.port))
    }

    @Test func aMissingFileFailsAtOnce() async throws {
        let server = try TestFTPServer(files: [:])
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness("ftp://127.0.0.1:\(server.port)/gone.bin")
        try await h.engine.start(h.job)
        #expect(await outcome(of: h) == .failed(id: h.id, message: "The file is not on the server."))
        #expect(leftovers().isEmpty)
    }

    @Test func aWrongChecksumIsNotKept() async throws {
        let server = try TestFTPServer(files: ["/c.bin": TestHTTPServer.content(size: 50_000)])
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness("ftp://127.0.0.1:\(server.port)/c.bin", checksum: "sha256:" + String(repeating: "0", count: 64))
        try await h.engine.start(h.job)
        guard case .failed(_, let message) = await outcome(of: h) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("SHA256"))
        #expect(leftovers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: outputDir.appendingPathComponent("c.bin").path))
    }

    @Test func ftpLinksAreFilesWithTheirSize() async throws {
        let server = try TestFTPServer(files: ["/dir/report.pdf": Data(count: 12_345)])
        defer { server.stop() }
        let kind = await LinkResolver.resolve("ftp://127.0.0.1:\(server.port)/dir/report.pdf", userAgent: "Fetchly/test")
        #expect(kind == .file(FileLinkInfo(
            url: "ftp://127.0.0.1:\(server.port)/dir/report.pdf", fileName: "report.pdf", size: 12_345, contentType: nil,
            canResume: true
        )))
        #expect(LinkResolver.kindWithoutAsking("ftp://example.com/a.torrent") == nil)
        #expect(IncomingLinks.webLink(" ftps://example.com/a.iso ") == "ftps://example.com/a.iso")
    }
}

private actor AnsweringProvider: HTTPCredentialProvider {
    private var answers: [(user: String, password: String)]
    private(set) var challenges: [HTTPAuthChallenge] = []

    init(answers: [(user: String, password: String)]) {
        self.answers = answers
    }

    func credential(for challenge: HTTPAuthChallenge) async -> (user: String, password: String)? {
        challenges.append(challenge)
        return answers.isEmpty ? nil : answers.removeFirst()
    }
}
