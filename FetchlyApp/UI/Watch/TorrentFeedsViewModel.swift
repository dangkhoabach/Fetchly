import FetchlyCore
import Foundation
import Observation

/// Torrent feeds in the Watch tab. Adding a feed remembers the entries it
/// has now, so only later ones download.
@Observable
@MainActor
final class TorrentFeedsViewModel {
    private(set) var feeds: [TorrentFeed] = []
    var url = ""
    var adding = false
    /// Feeds being checked by hand.
    private(set) var checking: Set<Int64> = []
    var errorMessage: String?

    func refresh() {
        feeds = (try? AppServices.torrentFeedRepo.list()) ?? feeds
    }

    func add() async {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        guard let scheme = URL(string: trimmed)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            errorMessage = t("error.invalidUrl")
            return
        }
        adding = true
        defer { adding = false }
        do {
            let data = try await FeedFetcher(userAgent: AppServices.userAgent).fetch(url: trimmed)
            let feed = try FeedParser.parse(data)
            let folder = AppSettings.torrentPreferences().folder ?? AppSettings.ensureOutputDir()
            try AppServices.torrentFeedRepo.insert(
                url: trimmed, title: feed.title.isEmpty ? trimmed : feed.title, outputDir: folder,
                knownItems: feed.items.map(\.id)
            )
            url = ""
            errorMessage = nil
            refresh()
        } catch {
            errorMessage = "\(t("feeds.addError")): \(error.localizedDescription)"
        }
    }

    func toggle(_ id: Int64, enabled: Bool) {
        do {
            try AppServices.torrentFeedRepo.setEnabled(id: id, enabled: enabled)
        } catch {
            errorMessage = "\(t("watch.toggleError")): \(error.localizedDescription)"
        }
        refresh()
    }

    func save(_ feed: TorrentFeed) {
        do {
            try AppServices.torrentFeedRepo.update(feed)
        } catch {
            errorMessage = "\(t("feeds.saveError")): \(error.localizedDescription)"
        }
        refresh()
    }

    func checkNow(_ id: Int64) async {
        checking.insert(id)
        await AppServices.torrentFeedWatcher.checkNow(id: id)
        checking.remove(id)
        refresh()
    }

    func remove(_ id: Int64) {
        do {
            try AppServices.torrentFeedRepo.remove(id: id)
        } catch {
            errorMessage = "\(t("watch.removeError")): \(error.localizedDescription)"
        }
        refresh()
    }
}
