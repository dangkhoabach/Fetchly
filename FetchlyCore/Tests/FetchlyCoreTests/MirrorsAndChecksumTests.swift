import CryptoKit
import Foundation
import GRDB
import Testing
@testable import FetchlyCore

/// Metalinks, mirrors that take over from a failing address, and hashes
/// the server publishes for a file.
@Suite(.serialized)
struct MirrorsAndChecksumTests {
    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetchly-mirrors-\(UUID().uuidString)", isDirectory: true)

    private static func settings() -> HTTPTransfer.Settings {
        var settings = HTTPTransfer.Settings()
        settings.connections = 1
        settings.stallTimeout = 1
        settings.checkpointInterval = 0.1
        settings.tickInterval = 0.05
        settings.retry = RetryPolicy(maxAttempts: 3, base: 0.05, cap: 0.1)
        return settings
    }

    private struct Harness {
        let repo: DownloadRepository
        let engine: HTTPEngine
        let id: Int64
        let job: DownloadJob
    }

    private func harness(_ url: String, mirrors: [String]? = nil, checksum: String? = nil) throws -> Harness {
        let repo = try DownloadRepository(dbQueue: AppDatabase(inMemory: DatabaseQueue()).dbQueue)
        let request = StartDownloadRequest(
            url: url, title: "file", formatSelector: "", outputDir: outputDir.path, outputFormat: "",
            fileName: "data.bin", checksum: checksum, mirrors: mirrors
        )
        let id = try repo.insertQueued(request: request, kind: .http, engine: "http")
        let engine = HTTPEngine(store: repo, settings: Self.settings())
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

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func log(_ harness: Harness) throws -> [ActivityEntry] {
        try harness.repo.log(id: harness.id)
    }

    // MARK: - Hashes

    @Test func digestHeadersGiveTheStrongestHash() {
        let sha256 = Data(repeating: 1, count: 32).base64EncodedString()
        let sha512 = Data(repeating: 2, count: 64).base64EncodedString()
        #expect(Checksum.fromDigestHeader("sha-256=:\(sha256):, sha-512=:\(sha512):")?.algorithm == .sha512)
        #expect(Checksum.fromDigestHeader("sha-256=:\(sha256):")?.expected == String(repeating: "01", count: 32))
        #expect(Checksum.fromDigestHeader("SHA-256=\(sha256)")?.algorithm == .sha256)
        #expect(Checksum.fromDigestHeader("sha-256=:AAAA:") == nil, "too short for SHA-256")
        #expect(Checksum.fromDigestHeader("unixsum=30637") == nil)
        #expect(Checksum("sha512:" + String(repeating: "a", count: 128))?.algorithm == .sha512)
    }

    @Test func checksumFilesNameTheFile() {
        let hex = String(repeating: "ab", count: 32)
        #expect(ChecksumSidecar.parse(hex, fileName: "a.iso", linkName: "a.iso")?.expected == hex)
        #expect(ChecksumSidecar.parse("\(hex)  a.iso\n", fileName: "a.iso", linkName: "a.iso")?.expected == hex)
        #expect(ChecksumSidecar.parse("\(hex) *dir/a.iso", fileName: "a.iso", linkName: "a.iso") != nil)
        #expect(ChecksumSidecar.parse("\(hex)  b.iso", fileName: "a.iso", linkName: "a.iso") == nil)
        let list = "\(String(repeating: "cd", count: 32))  b.iso\n\(hex)  a.iso\n"
        #expect(ChecksumSidecar.parse(list, fileName: "renamed.iso", linkName: "a.iso")?.expected == hex)
        #expect(ChecksumSidecar.parse("<html>not found</html>", fileName: "a.iso", linkName: "a.iso") == nil)
    }

    @Test func theServersDigestChecksTheFile() async throws {
        let body = TestHTTPServer.content(size: 300_000)
        let digest = Data(SHA256.hash(data: body)).base64EncodedString()
        let server = try TestHTTPServer(body: body, behavior: .init(extraHeaders: ["Repr-Digest": "sha-256=:\(digest):"]))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let good = try harness(server.url.absoluteString)
        try await good.engine.start(good.job)
        guard case .completed = await outcome(of: good) else {
            Issue.record("expected completion")
            return
        }
        #expect(try good.repo.request(id: good.id)?.checksum == "sha256:" + Self.sha256(body))
        #expect(try log(good).contains { $0.kind == .checksumFound && $0.detail == "SHA256 from server reply" })
        #expect(!server.requests.contains { $0.path.hasSuffix(".sha256") }, "no need to look further")

        server.update { $0.extraHeaders = ["Repr-Digest": "sha-256=:\(Data(count: 32).base64EncodedString()):"] }
        let bad = try harness(server.url.absoluteString)
        try await bad.engine.start(bad.job)
        guard case .failed(_, let message) = await outcome(of: bad) else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("SHA256"))
    }

    @Test func aChecksumFileBesideTheLinkChecksTheFile() async throws {
        let body = TestHTTPServer.content(size: 200_000)
        let server = try TestHTTPServer(body: body, behavior: .init(texts: ["/file.sha256": "\(Self.sha256(body))  file\n"]))
        defer { server.stop(); try? FileManager.default.removeItem(at: outputDir) }
        let h = try harness(server.url.absoluteString)
        try await h.engine.start(h.job)
        guard case .completed = await outcome(of: h) else {
            Issue.record("expected completion")
            return
        }
        #expect(try log(h).contains { $0.kind == .checksumFound && $0.detail == "SHA256 from file.sha256" })

        // A link with a query has no neighbour to ask.
        let signed = try harness(server.url.absoluteString + "?token=x")
        try await signed.engine.start(signed.job)
        _ = await outcome(of: signed)
        #expect(server.requests.filter { $0.path.hasSuffix(".sha256") }.count == 1)
    }

    // MARK: - Mirrors

    @Test func aMirrorTakesOverWithTheBytesSoFar() async throws {
        let body = TestHTTPServer.content(size: 1 << 20)
        // The probe, then 400 KB, then nothing but cut replies. Sent at a pace, so a slow machine has read
        // most of it when the connection is cut.
        let failing = try TestHTTPServer(
            body: body,
            behavior: .init(
                bytesPerSecond: 2 << 20, cutAfter: [1, 400_000] + Array(repeating: 0, count: 30), texts: ["/file.sha256": "none"]
            )
        )
        let mirror = try TestHTTPServer(body: body, behavior: .init(etag: "\"other\""))
        defer {
            failing.stop()
            mirror.stop()
            try? FileManager.default.removeItem(at: outputDir)
        }
        let h = try harness(failing.url.absoluteString, mirrors: [mirror.url.absoluteString])
        try await h.engine.start(h.job)
        guard case .completed(_, let path) = await outcome(of: h) else {
            Issue.record("expected completion")
            return
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == body)
        // The mirror goes on from the bytes the engine holds, not from zero. That is at most the 400 KB
        // the failing server sent: a cut connection can lose what was still on the way.
        let starts = mirror.requests.compactMap { $0.headers["range"] }.filter { $0 != "bytes=0-0" }
            .map { Int($0.dropFirst(6).split(separator: "-").first ?? "") ?? 0 }
        #expect(!starts.isEmpty)
        #expect(starts.allSatisfy { $0 > 0 && $0 <= 400_000 })
        #expect(mirror.requests.allSatisfy { $0.headers["if-range"] == nil })
        #expect(try log(h).contains { $0.kind == .mirrorSwitched && $0.detail?.hasPrefix("127.0.0.1") == true })
        let request = try #require(try h.repo.request(id: h.id))
        #expect(request.url == mirror.url.absoluteString)
        #expect(request.mirrors == [failing.url.absoluteString])
    }

    @Test func everyMirrorFailingFailsTheDownload() async throws {
        let gone = try TestHTTPServer(body: Data(count: 10), behavior: .init(failFirst: (count: 100, status: 404)))
        defer { gone.stop() }
        let h = try harness(gone.url.absoluteString, mirrors: [gone.url.absoluteString + "?mirror"])
        try await h.engine.start(h.job)
        guard case .failed = await outcome(of: h) else {
            Issue.record("expected a failure")
            return
        }
        #expect(try log(h).filter { $0.kind == .mirrorSwitched }.count == 1)
    }

    // MARK: - Metalink

    @Test func metalinkFilesListTheirMirrorsAndHashes() throws {
        let hex = String(repeating: "ab", count: 32)
        let files = try Metalink.parse(Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <metalink xmlns="urn:ietf:params:xml:ns:metalink">
              <file name="../dir/example.iso">
                <size>1048576</size>
                <hash type="md5">\(String(repeating: "c", count: 32))</hash>
                <hash type="sha-256">\(hex)</hash>
                <pieces length="262144" type="sha-1"><hash>\(String(repeating: "d", count: 40))</hash></pieces>
                <url priority="2">https://two.example.com/example.iso</url>
                <url priority="1">http://one.example.com/example.iso</url>
                <url>ftp://three.example.com/example.iso</url>
                <url>rsync://four.example.com/example.iso</url>
                <metaurl mediatype="torrent">https://example.com/example.torrent</metaurl>
              </file>
              <file name="only-torrent.bin"><metaurl mediatype="torrent">https://example.com/t.torrent</metaurl></file>
              <file name="notes.txt"><url>https://example.com/notes.txt</url></file>
            </metalink>
            """.utf8))
        #expect(files == [
            Metalink.File(
                name: "example.iso", size: 1_048_576, checksum: Checksum("sha256:" + hex),
                urls: ["http://one.example.com/example.iso", "https://two.example.com/example.iso", "ftp://three.example.com/example.iso"]
            ),
            Metalink.File(name: "notes.txt", size: nil, checksum: nil, urls: ["https://example.com/notes.txt"]),
        ])
    }

    @Test func olderMetalinksArePreferenceOrdered() throws {
        let files = try Metalink.parse(Data("""
            <?xml version="1.0"?>
            <metalink version="3.0" xmlns="http://www.metalinker.org/"><files>
              <file name="a.zip"><verification><hash type="sha1">\(String(repeating: "e", count: 40))</hash></verification>
                <resources>
                  <url type="http" preference="10">http://slow.example.com/a.zip</url>
                  <url type="bittorrent" preference="100">http://example.com/a.torrent</url>
                  <url type="ftp" preference="90">ftp://fast.example.com/a.zip</url>
                </resources></file>
            </files></metalink>
            """.utf8))
        #expect(files.first?.urls == ["ftp://fast.example.com/a.zip", "http://slow.example.com/a.zip"])
        #expect(files.first?.checksum?.algorithm == .sha1)
        #expect(throws: Metalink.MetalinkError.notMetalink) { try Metalink.parse(Data("<rss/>".utf8)) }
    }

    @Test func aMetalinkLinkResolvesToItsFiles() async throws {
        let xml = """
            <?xml version="1.0"?><metalink xmlns="urn:ietf:params:xml:ns:metalink">
            <file name="one.bin"><size>10</size><url>https://a.example.com/one.bin</url><url>https://b.example.com/one.bin</url></file>
            <file name="two.bin"><url>https://a.example.com/two.bin</url></file></metalink>
            """
        let server = try TestHTTPServer(body: Data(xml.utf8), behavior: .init(contentType: "application/metalink4+xml"))
        defer { server.stop() }
        guard case .file(let link) = await LinkResolver.resolve(server.url.absoluteString, userAgent: "Fetchly/test") else {
            Issue.record("expected a file")
            return
        }
        #expect(link.url == "https://a.example.com/one.bin")
        #expect(link.fileName == "one.bin")
        #expect(link.mirrors == ["https://b.example.com/one.bin"])
        #expect(link.otherFiles.map(\.fileName) == ["two.bin"])
        #expect(Metalink.isMetalink(path: "/x/file.META4", contentType: nil))
    }
}
