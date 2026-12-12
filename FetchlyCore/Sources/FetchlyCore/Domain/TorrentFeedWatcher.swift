import Foundation

public enum FeedEvent: Sendable, Equatable {
    case newTorrent(feedTitle: String, title: String, downloadId: Int64)
}

/// Fetches a feed's content.
public protocol FeedFetching: Sendable {
    func fetch(url: String) async throws -> Data
}

/// Starts a torrent from a feed; nil when it is already in the queue or was
/// downloaded.
public protocol FeedTorrentStarting: Sendable {
    func startFeedTorrent(_ link: String, title: String, outputDir: String) async throws -> Int64?
}

/// Fetches feeds over HTTP with the app's user agent.
public struct FeedFetcher: FeedFetching {
    let userAgent: String

    public init(userAgent: String) {
        self.userAgent = userAgent
    }

    public func fetch(url: String) async throws -> Data {
        guard let address = URL(string: url), ["http", "https"].contains(address.scheme?.lowercased() ?? "") else {
            throw FeedError.notAFeed
        }
        var request = URLRequest(url: address, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "The server answered \(http.statusCode)"])
        }
        return data
    }
}

/// Checks torrent feeds on their intervals and starts the new torrents whose
/// titles pass each feed's words. Every new entry is remembered, matching or
/// not, so a feed's words apply only to what comes after they change.
public actor TorrentFeedWatcher {
    private let fetcher: any FeedFetching
    private let feedRepo: TorrentFeedRepository
    private let starter: any FeedTorrentStarting
    private var loopTask: Task<Void, Never>?

    public nonisolated let events: AsyncStream<FeedEvent>
    private let eventsContinuation: AsyncStream<FeedEvent>.Continuation

    public init(fetcher: any FeedFetching, feedRepo: TorrentFeedRepository, starter: any FeedTorrentStarting) {
        self.fetcher = fetcher
        self.feedRepo = feedRepo
        self.starter = starter
        (events, eventsContinuation) = AsyncStream.makeStream()
    }

    /// Sleeps `pollInterval` after each pass, so a Mac waking from sleep
    /// checks once rather than catching up.
    public func start(pollInterval: Duration = .seconds(60)) {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.tick()
                try? await Task.sleep(for: pollInterval)
            }
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
    }

    /// Checks every feed whose interval has passed.
    public func tick() async {
        for feed in (try? feedRepo.due()) ?? [] {
            await check(feed)
        }
    }

    /// Checks one feed now, whatever its interval.
    public func checkNow(id: Int64) async {
        if let feed = try? feedRepo.feed(id: id) { await check(feed) }
    }

    private func check(_ feed: TorrentFeed) async {
        guard let feedId = feed.id else { return }
        let parsed: ParsedFeed
        do {
            parsed = try FeedParser.parse(try await fetcher.fetch(url: feed.url))
        } catch {
            try? feedRepo.touch(id: feedId, error: error.localizedDescription)
            return
        }

        var failure: String?
        // Oldest first, so the queue keeps the feed's order.
        for item in parsed.items.reversed() {
            // A read error counts as known rather than risk a second download.
            if (try? feedRepo.isItemKnown(feedId: feedId, itemId: item.id)) ?? true { continue }
            try? feedRepo.markItemKnown(feedId: feedId, itemId: item.id)
            guard let link = item.torrentLink, feed.accepts(item.title) else { continue }
            do {
                if let downloadId = try await starter.startFeedTorrent(link, title: item.title, outputDir: feed.outputDir) {
                    eventsContinuation.yield(.newTorrent(feedTitle: feed.title, title: item.title, downloadId: downloadId))
                }
            } catch {
                failure = "\(item.title): \(error.localizedDescription)"
            }
        }
        try? feedRepo.touch(id: feedId, error: failure)
    }
}
