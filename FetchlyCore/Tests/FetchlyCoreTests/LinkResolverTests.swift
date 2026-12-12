import Foundation
import Testing
@testable import FetchlyCore

/// How a pasted link is told apart: by its form first, then by what the
/// server on the loopback interface answers.
@Suite(.serialized)
struct LinkResolverTests {
    private func resolve(_ server: TestHTTPServer, timeout: Duration = .seconds(5)) async -> LinkKind {
        await LinkResolver.resolve(server.url.absoluteString, userAgent: "Fetchly/test", timeout: timeout)
    }

    @Test func theLinkAloneTellsTorrentsAndKnownVideoSites() {
        #expect(LinkResolver.kindWithoutAsking("magnet:?xt=urn:btih:abc") == .torrent)
        #expect(LinkResolver.kindWithoutAsking("https://example.com/files/linux.iso.torrent?x=1") == .torrent)
        #expect(LinkResolver.kindWithoutAsking("https://www.youtube.com/watch?v=1") == .media)
        #expect(LinkResolver.kindWithoutAsking("https://youtu.be/1") == .media)
        #expect(LinkResolver.kindWithoutAsking("https://example.com/file.zip") == nil)
        #expect(LinkResolver.kindWithoutAsking("https://notyoutube.com/watch") == nil)
    }

    @Test func aFileIsDescribedFromTheReply() async throws {
        var behavior = TestHTTPServer.Behavior()
        behavior.contentType = "application/zip"
        behavior.contentDisposition = #"attachment; filename="report 2026.zip""#
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4096), behavior: behavior)
        defer { server.stop() }

        guard case .file(let info) = await resolve(server) else {
            Issue.record("expected a file")
            return
        }
        #expect(info.fileName == "report 2026.zip")
        #expect(info.size == 4096)
        #expect(info.contentType == "application/zip")
        #expect(info.canResume)
        #expect(info.url == server.url.absoluteString)
    }

    @Test func theAskSendsTheServerRuleHeaders() async throws {
        var behavior = TestHTTPServer.Behavior()
        behavior.contentType = "application/zip"
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4096), behavior: behavior)
        defer { server.stop() }

        let rules = [HostRule(host: "127.0.0.1", headers: ["X-Token": "abc"]), HostRule(host: "example.com", headers: ["X-Token": "no"])]
        let kind = await LinkResolver.resolve(server.url.absoluteString, userAgent: "Fetchly/test", hostRules: rules, timeout: .seconds(5))
        guard case .file = kind else {
            Issue.record("expected a file")
            return
        }
        #expect(!server.requests.isEmpty)
        #expect(server.requests.allSatisfy { $0.headers["x-token"] == "abc" })
    }

    @Test func aServerWithoutRangesCantContinue() async throws {
        let server = try TestHTTPServer(body: TestHTTPServer.content(size: 4096), behavior: .init(supportsRanges: false))
        defer { server.stop() }

        guard case .file(let info) = await resolve(server) else {
            Issue.record("expected a file")
            return
        }
        #expect(!info.canResume)
        #expect(info.size == 4096)
    }

    @Test func pagesAndStreamPlaylistsGoToYtdlp() async throws {
        for type in ["text/html; charset=utf-8", "application/vnd.apple.mpegurl", "application/dash+xml"] {
            var behavior = TestHTTPServer.Behavior()
            behavior.contentType = type
            let server = try TestHTTPServer(body: Data("<html></html>".utf8), behavior: behavior)
            #expect(await resolve(server) == .media, "\(type)")
            server.stop()
        }
    }

    @Test func aTorrentFileIsATorrentWhateverItsAddress() async throws {
        var behavior = TestHTTPServer.Behavior()
        behavior.contentType = "application/x-bittorrent"
        let server = try TestHTTPServer(body: Data("d4:infod4:name4:demoee".utf8), behavior: behavior)
        defer { server.stop() }
        #expect(await resolve(server) == .torrent)
        #expect(LinkResolver.kindWithoutAsking("file:///Users/demo/Downloads/Demo.torrent") == .torrent)
    }

    @Test func aPageSentAsAnAttachmentIsAFile() async throws {
        var behavior = TestHTTPServer.Behavior()
        behavior.contentType = "text/html"
        behavior.contentDisposition = "attachment; filename=page.html"
        let server = try TestHTTPServer(body: Data("<html></html>".utf8), behavior: behavior)
        defer { server.stop() }

        guard case .file(let info) = await resolve(server) else {
            Issue.record("expected a file")
            return
        }
        #expect(info.fileName == "page.html")
    }

    @Test func anErrorOrSilenceLeavesTheLinkToYtdlp() async throws {
        let failing = try TestHTTPServer(body: Data("x".utf8), behavior: .init(failFirst: (count: 5, status: 404)))
        defer { failing.stop() }
        #expect(await resolve(failing) == .media)

        let silent = try TestHTTPServer(body: TestHTTPServer.content(size: 4096), behavior: .init(silent: true))
        defer { silent.stop() }
        let started = ContinuousClock.now
        #expect(await resolve(silent, timeout: .milliseconds(500)) == .media)
        #expect(ContinuousClock.now - started < .seconds(3))
    }
}
