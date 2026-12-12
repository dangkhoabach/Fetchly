import FetchlyCore
import Foundation
import Observation

/// The rows come from `DownloadListStore`, which follows the database; the
/// live figures of each running download (bytes, speed, connections) are
/// asked of `DownloadManager` four times a second while Queue is shown.
@Observable
@MainActor
final class QueueViewModel {
    private(set) var snapshots: [Int64: TransferSnapshot] = [:]
    /// Torrents downloading or seeding, with peers and upload speed.
    private(set) var torrents: [Int64: TorrentStatus] = [:]
    private var seedingIds: Set<Int64> = []

    /// Every row the queue still owns, in the order `ordered` gives.
    var downloads: [Download] { Self.ordered(DownloadListStore.shared.active) }
    /// Running, finishing and paused.
    var started: [Download] { downloads.filter { $0.status != .queued } }
    var waiting: [Download] { downloads.filter { $0.status == .queued } }
    /// Finished torrents still sharing, newest first.
    var seeding: [Download] {
        DownloadListStore.shared.all.filter { $0.id.map(seedingIds.contains) ?? false }
    }

    func start() {
        DownloadListStore.shared.start()
    }

    /// Runs while the view is on screen.
    func followSnapshots() async {
        while !Task.isCancelled {
            var fresh: [Int64: TransferSnapshot] = [:]
            var freshTorrents = await AppServices.downloadManager.seedingTorrents()
            let freshSeeding = Set(freshTorrents.keys)
            for download in DownloadListStore.shared.transferring {
                guard let id = download.id else { continue }
                fresh[id] = await AppServices.downloadManager.snapshot(downloadId: id)
                if download.kind == .torrent {
                    freshTorrents[id] = await AppServices.downloadManager.torrentStatus(downloadId: id)
                }
            }
            if fresh != snapshots { snapshots = fresh }
            if freshTorrents != torrents { torrents = freshTorrents }
            if freshSeeding != seedingIds { seedingIds = freshSeeding }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Running and paused ones come first, then the waiting ones, each group
    /// in queue order, so the list reads top-down as "started, then waiting".
    nonisolated static func ordered(_ active: [Download]) -> [Download] {
        active.sorted { lhs, rhs in
            if (lhs.status == .queued) != (rhs.status == .queued) {
                return rhs.status == .queued
            }
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.position != rhs.position { return lhs.position < rhs.position }
            return (lhs.id ?? 0) < (rhs.id ?? 0)
        }
    }

    /// The status comes from the database, so a download paused before the
    /// app last quit shows as paused too.
    /// Also what Downloads › Pause or Resume (⌘.) does to the selected row.
    static func togglePause(_ download: Download) async {
        guard let id = download.id else { return }
        if download.status == .paused {
            await AppServices.downloadManager.resume(downloadId: id)
        } else {
            await AppServices.downloadManager.pause(downloadId: id)
        }
    }

    func startNow(_ id: Int64) async {
        await AppServices.downloadManager.startNow(downloadId: id)
    }

    func cancel(_ id: Int64) async {
        await AppServices.downloadManager.cancel(downloadId: id)
    }

    func stopSeeding(_ id: Int64) async {
        await AppServices.downloadManager.stopSeeding(downloadId: id)
        seedingIds.remove(id)
    }

    func pauseAll() async {
        await AppServices.downloadManager.pauseAll()
    }

    func resumeAll() async {
        await AppServices.downloadManager.resumeAll()
    }

    /// Drag and drop among the waiting downloads.
    func moveWaiting(from source: IndexSet, to destination: Int) {
        var ids = waiting.compactMap(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        try? AppServices.downloadRepo.setOrder(ids)
    }
}
