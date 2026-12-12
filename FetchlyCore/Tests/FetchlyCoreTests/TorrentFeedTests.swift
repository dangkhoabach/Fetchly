import Foundation
import GRDB
import Testing
@testable import FetchlyCore

private struct FixedFeed: FeedFetching {
    let content: String
    func fetch(url: String) async throws -> Data { Data(content.utf8) }
}

private struct FailingFeed: FeedFetching {
    func fetch(url: String) async throws -> Data { throw URLError(.notConnectedToInternet) }
}

private actor RecordingStarter: FeedTorrentStarting {
    private(set) var started: [(link: String, title: String, outputDir: String)] = []
    /// Links answered as already downloaded.
    var duplicates: Set<String> = []
    var failing: Set<String> = []

    func startFeedTorrent(_ link: String, title: String, outputDir: String) async throws -> Int64? {
        if failing.contains(link) { throw TorrentError.rejected("no peers") }
        if duplicates.contains(link) { return nil }
        started.append((link, title, outputDir))
        return Int64(started.count)
    }

    func setDuplicates(_ links: Set<String>) { duplicates = links }
    func setFailing(_ links: Set<String>) { failing = links }
}

private func rss(_ items: [(guid: String, title: String, magnet: String)]) -> String {
    let entries = items.map {
        """
        <item><title>\($0.title)</title><guid isPermaLink="false">\($0.guid)</guid>
        <torrent:magnetURI><![CDATA[\($0.magnet)]]></torrent:magnetURI></item>
        """
    }
    return """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:torrent="http://xmlns.ezrss.it/0.1/">
        <channel><title>Made-up releases</title><link>https://example.com/</link>
        \(entries.joined(separator: "\n"))
        </channel></rss>
        """
}

struct TorrentFeedTests {
    private func makeRepo() throws -> TorrentFeedRepository {
        TorrentFeedRepository(dbQueue: try AppDatabase(inMemory: DatabaseQueue()).dbQueue)
    }

    // MARK: - Reading feeds

    @Test func rssItemsPreferTheMagnetThenTheTorrentEnclosure() throws {
        let feed = try FeedParser.parse(Data("""
            <?xml version="1.0"?>
            <rss version="2.0" xmlns:torrent="http://xmlns.ezrss.it/0.1/"><channel>
            <title> Made-up &amp; Co </title>
            <item><title>First</title><guid>g1</guid><link>https://example.com/page/1</link>
              <enclosure url="https://example.com/1.torrent" type="application/x-bittorrent" length="1"/>
              <torrent:magnetURI>magnet:?xt=urn:btih:0000000000000000000000000000000000000001</torrent:magnetURI></item>
            <item><title><![CDATA[Second <b>]]></title><link>https://example.com/page/2</link>
              <enclosure url="https://example.com/files/2" type="application/x-bittorrent"/></item>
            <item><title>Third</title><guid>g3</guid><link>https://example.com/3.torrent?key=x</link></item>
            <item><title>Fourth</title><guid>g4</guid><description>no torrent</description></item>
            </channel></rss>
            """.utf8))
        #expect(feed.title == "Made-up & Co")
        #expect(feed.items == [
            FeedItem(id: "g1", title: "First", torrentLink: "magnet:?xt=urn:btih:0000000000000000000000000000000000000001"),
            FeedItem(id: "https://example.com/page/2", title: "Second <b>", torrentLink: "https://example.com/files/2"),
            FeedItem(id: "g3", title: "Third", torrentLink: "https://example.com/3.torrent?key=x"),
            FeedItem(id: "g4", title: "Fourth", torrentLink: nil),
        ])
    }

    @Test func atomEntriesUseTheirLinks() throws {
        let feed = try FeedParser.parse(Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Atom feed</title>
            <entry><title>One</title><id>urn:one</id>
              <link rel="alternate" href="https://example.com/one"/>
              <link rel="enclosure" type="application/x-bittorrent" href="https://example.com/one.torrent"/></entry>
            <entry><title>Two</title><id>urn:two</id><link href="magnet:?xt=urn:btih:0000000000000000000000000000000000000002"/></entry>
            </feed>
            """.utf8))
        #expect(feed.title == "Atom feed")
        #expect(feed.items.map(\.torrentLink) == [
            "https://example.com/one.torrent", "magnet:?xt=urn:btih:0000000000000000000000000000000000000002",
        ])
        #expect(feed.items.map(\.id) == ["urn:one", "urn:two"])
    }

    @Test func aPageThatIsNotAFeedIsRefused() {
        #expect(throws: FeedError.notAFeed) { try FeedParser.parse(Data("<html><body>hi</body></html>".utf8)) }
        #expect(throws: FeedError.notAFeed) { try FeedParser.parse(Data("not xml at all".utf8)) }
    }

    @Test func wordsFilterTitlesIgnoringCaseAndAccents() {
        var feed = TorrentFeed(url: "https://example.com/rss", title: "t", outputDir: "/tmp")
        #expect(feed.accepts("Anything at all"))
        feed.mustContain = "show  1080p"
        feed.mustNotContain = "cam"
        #expect(feed.accepts("The.Show.S01E02.1080P.WEB"))
        #expect(!feed.accepts("The.Show.S01E02.720p"))
        #expect(!feed.accepts("The Show 1080p CAM"))
        feed.mustContain = "phim"
        feed.mustNotContain = ""
        #expect(feed.accepts("Phím Mới"))
    }

    // MARK: - Checking feeds

    @Test func aCheckStartsOnlyNewMatchingItemsOldestFirst() async throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "https://example.com/rss", title: "Releases", outputDir: "/tmp/out", knownItems: ["old"])
        var feed = try #require(try repo.feed(id: id))
        feed.mustNotContain = "sample"
        try repo.update(feed)
        let content = rss([
            (guid: "c", title: "Newest", magnet: "magnet:?xt=urn:btih:c"),
            (guid: "b", title: "A sample", magnet: "magnet:?xt=urn:btih:b"),
            (guid: "a", title: "Newer", magnet: "magnet:?xt=urn:btih:a"),
            (guid: "old", title: "Old", magnet: "magnet:?xt=urn:btih:old"),
        ])
        let starter = RecordingStarter()
        let watcher = TorrentFeedWatcher(fetcher: FixedFeed(content: content), feedRepo: repo, starter: starter)
        var events = watcher.events.makeAsyncIterator()

        // A new feed counts as checked when added, so it waits its interval.
        await watcher.tick()
        #expect(await starter.started.isEmpty)
        await watcher.checkNow(id: id)
        let started = await starter.started
        #expect(started.map(\.title) == ["Newer", "Newest"])
        #expect(started.allSatisfy { $0.outputDir == "/tmp/out" })
        #expect(await events.next() == .newTorrent(feedTitle: "Releases", title: "Newer", downloadId: 1))
        // Skipped by its words, it is still remembered.
        #expect(try repo.isItemKnown(feedId: id, itemId: "b"))
        #expect(try repo.feed(id: id)?.lastError == nil)

        // Checking it again finds nothing new.
        await watcher.checkNow(id: id)
        #expect(await starter.started.count == 2)
    }

    @Test func duplicatesAndFailuresAreRemembered() async throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "https://example.com/rss", title: "Releases", outputDir: "/tmp", knownItems: [])
        let content = rss([
            (guid: "x", title: "Fails", magnet: "magnet:?xt=urn:btih:x"),
            (guid: "y", title: "Had it", magnet: "magnet:?xt=urn:btih:y"),
        ])
        let starter = RecordingStarter()
        await starter.setDuplicates(["magnet:?xt=urn:btih:y"])
        await starter.setFailing(["magnet:?xt=urn:btih:x"])
        let watcher = TorrentFeedWatcher(fetcher: FixedFeed(content: content), feedRepo: repo, starter: starter)

        await watcher.checkNow(id: id)
        #expect(await starter.started.isEmpty)
        #expect(try repo.feed(id: id)?.lastError?.hasPrefix("Fails: ") == true)
        #expect(try repo.isItemKnown(feedId: id, itemId: "x"))
        #expect(try repo.isItemKnown(feedId: id, itemId: "y"))
    }

    @Test func anUnreachableFeedKeepsItsItemsForLater() async throws {
        let repo = try makeRepo()
        let id = try repo.insert(url: "https://example.com/rss", title: "Releases", outputDir: "/tmp", knownItems: [])
        let watcher = TorrentFeedWatcher(fetcher: FailingFeed(), feedRepo: repo, starter: RecordingStarter())
        await watcher.checkNow(id: id)
        let feed = try #require(try repo.feed(id: id))
        #expect(feed.lastError != nil)
        #expect(feed.lastCheckedAt != nil)
    }

    @Test func onlyEnabledFeedsPastTheirIntervalAreDue() throws {
        let repo = try makeRepo()
        let checked = try repo.insert(url: "https://example.com/a", title: "a", outputDir: "/tmp", knownItems: [])
        let off = try repo.insert(url: "https://example.com/b", title: "b", outputDir: "/tmp", knownItems: [])
        try repo.setEnabled(id: off, enabled: false)
        #expect(try repo.due().isEmpty)
        try repo.dbQueue.write { db in
            try db.execute(sql: "UPDATE torrent_feeds SET last_checked_at = datetime('now', '-31 minutes')")
        }
        #expect(try repo.due().map(\.id) == [checked])
        try repo.remove(id: checked)
        #expect(try repo.list().map(\.id) == [off])
    }
}
