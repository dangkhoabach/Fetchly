import FetchlyCore
import Foundation
import Observation

/// Reads the block list chosen in Settings › Torrents and hands it to the
/// torrent engine, at launch and whenever the choice changes.
@Observable
@MainActor
final class TorrentIPFilterLoader {
    static let shared = TorrentIPFilterLoader()

    enum Status: Equatable {
        case off
        /// On, without a file yet.
        case needsFile
        case loading
        case loaded(ranges: Int, skipped: Int)
        case failed(String)
    }

    private(set) var status = Status.off

    /// The list in the settings now, or none.
    func load() async {
        let path = AppSettings.torrentPreferences().ipFilterPath
        guard let path, !path.isEmpty else {
            status = path == nil ? .off : .needsFile
            await AppServices.downloadManager.setTorrentIPFilter(.none)
            return
        }
        status = .loading
        let result = await Task.detached(priority: .utility) { () -> Result<IPFilterList.Result, Error> in
            Result {
                // Names in some lists aren't UTF-8; only the addresses matter.
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                return IPFilterList.parse(String(decoding: data, as: UTF8.self))
            }
        }.value
        // Settings changed while the file was read: that load wins.
        guard AppSettings.torrentPreferences().ipFilterPath == path else { return }
        switch result {
        case .success(let list):
            status = .loaded(ranges: list.filter.rangeCount, skipped: list.skipped)
            await AppServices.downloadManager.setTorrentIPFilter(list.filter)
        case .failure(let error):
            status = .failed(error.localizedDescription)
            await AppServices.downloadManager.setTorrentIPFilter(.none)
        }
    }
}
